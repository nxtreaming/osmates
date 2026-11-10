// Win32_EncryptableVolume through the `windows` crate's WMI, on a thread of its own in the multithreaded apartment.
// The agent never calls CoInitializeSecurity, so each proxy gets packet privacy, which BitLocker's namespace asks for,
// through CoSetProxyBlanket.

use std::marker::PhantomData;
use std::thread;

use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
    CoSetProxyBlanket, CoUninitialize, EOAC_NONE, RPC_C_AUTHN_LEVEL_PKT_PRIVACY,
    RPC_C_IMP_LEVEL_IMPERSONATE, SAFEARRAY,
};
use windows::Win32::System::Rpc::{RPC_C_AUTHN_WINNT, RPC_C_AUTHZ_NONE};
use windows::Win32::System::Variant::{VARIANT, VT_ARRAY, VT_BSTR, VT_I4};
use windows::Win32::System::Wmi::{
    IEnumWbemClassObject, IWbemClassObject, IWbemLocator, IWbemServices, WBEM_E_INVALID_NAMESPACE,
    WBEM_FLAG_FORWARD_ONLY, WBEM_FLAG_RETURN_IMMEDIATELY, WBEM_FLAG_RETURN_WBEM_COMPLETE,
    WbemLocator,
};
use windows::core::{BSTR, HSTRING, IUnknown, PCWSTR, Param};

use super::Status;
use crate::protocol::RpcError;

const NAMESPACE: &str = r"ROOT\CIMV2\Security\MicrosoftVolumeEncryption";
const CLASS: &str = "Win32_EncryptableVolume";
const QUERY: &str = "SELECT * FROM Win32_EncryptableVolume WHERE VolumeType = 0";
// Microsoft's codes for these methods' ReturnValue.
const FVE_E_NOT_ACTIVATED: u32 = 0x8031_0008;
const ERROR_NOT_SUPPORTED: u32 = 0x8007_0032;
const ERROR_NOT_SUPPORTED_WIN32: u32 = 50;
// Key protector types the TPM unseals: TPM, TPM and PIN, TPM and startup key, TPM, PIN and startup key.
const TPM_PROTECTORS: [i32; 4] = [1, 4, 5, 6];
// A query's row arrives within this many milliseconds, or the call fails.
const ROW_WAIT_MS: i32 = 30_000;

// The thread's place in the MTA, which it leaves when this drops.
struct Apartment(PhantomData<*const ()>);

impl Apartment {
    fn enter() -> windows::core::Result<Apartment> {
        // SAFETY: no memory requirements; Drop pairs it with CoUninitialize on this thread.
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.ok()?;
        Ok(Apartment(PhantomData))
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        // SAFETY: enter() joined the MTA on this thread, which the type cannot leave.
        unsafe { CoUninitialize() };
    }
}

pub struct Volume {
    services: IWbemServices,
    class: IWbemClassObject,
    path: BSTR,
}

// `work` runs on a new thread with the system volume, or None without BitLocker's namespace or such a volume.
pub fn with_volume<T: Send>(
    work: impl FnOnce(Option<&Volume>) -> Result<T, RpcError> + Send,
) -> Result<T, RpcError> {
    thread::scope(|scope| {
        scope
            .spawn(|| {
                let _apartment =
                    Apartment::enter().map_err(|error| failed("CoInitializeEx", &error))?;
                let volume = Volume::open()?;
                work(volume.as_ref())
            })
            .join()
            .unwrap_or_else(|_| {
                Err(RpcError::new(
                    RpcError::INTERNAL_ERROR,
                    "the WMI thread panicked",
                ))
            })
    })
}

fn failed(call: &str, error: &windows::core::Error) -> RpcError {
    RpcError::new(
        RpcError::SYSTEM_ERROR,
        format!("{call} failed with 0x{:08X}", error.code().0 as u32),
    )
}

fn secure(proxy: impl Param<IUnknown>) -> Result<(), RpcError> {
    // SAFETY: the proxy is a live COM interface of this apartment.
    unsafe {
        CoSetProxyBlanket(
            proxy,
            RPC_C_AUTHN_WINNT,
            RPC_C_AUTHZ_NONE,
            PCWSTR::null(),
            RPC_C_AUTHN_LEVEL_PKT_PRIVACY,
            RPC_C_IMP_LEVEL_IMPERSONATE,
            None,
            EOAC_NONE,
        )
    }
    .map_err(|error| failed("CoSetProxyBlanket", &error))
}

impl Volume {
    fn open() -> Result<Option<Volume>, RpcError> {
        // SAFETY: COM is initialized on this thread; the locator lives in-process.
        let locator: IWbemLocator =
            unsafe { CoCreateInstance(&WbemLocator, None, CLSCTX_INPROC_SERVER) }
                .map_err(|error| failed("CoCreateInstance(WbemLocator)", &error))?;
        let empty = BSTR::new();
        // SAFETY: every argument is a valid BSTR or null; the result is owned.
        let services = match unsafe {
            locator.ConnectServer(
                &BSTR::from(NAMESPACE),
                &empty,
                &empty,
                &empty,
                0,
                &empty,
                None,
            )
        } {
            Ok(services) => services,
            Err(error) if error.code().0 == WBEM_E_INVALID_NAMESPACE.0 => return Ok(None),
            Err(error) => return Err(failed("ConnectServer", &error)),
        };
        secure(&services)?;
        // SAFETY: as above.
        let rows: IEnumWbemClassObject = unsafe {
            services.ExecQuery(
                &BSTR::from("WQL"),
                &BSTR::from(QUERY),
                WBEM_FLAG_FORWARD_ONLY | WBEM_FLAG_RETURN_IMMEDIATELY,
                None,
            )
        }
        .map_err(|error| failed("ExecQuery", &error))?;
        secure(&rows)?;
        let mut found = [None];
        let mut returned = 0;
        // SAFETY: `found` has room for one object, and `returned` says whether it was set.
        let code = unsafe { rows.Next(ROW_WAIT_MS, &mut found, &mut returned) };
        let [row] = found;
        let row = match row {
            Some(row) if returned == 1 => row,
            // WBEM_S_FALSE: no system volume.
            _ if code.0 == 1 => return Ok(None),
            _ => {
                return Err(RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    format!(
                        "Win32_EncryptableVolume's query answered 0x{:08X}",
                        code.0 as u32
                    ),
                ));
            }
        };
        let path = string(&property(&row, "__PATH")?).ok_or_else(|| {
            RpcError::new(RpcError::SYSTEM_ERROR, "the system volume has no __PATH")
        })?;
        let mut class = None;
        // SAFETY: `class` receives an owned object.
        unsafe {
            services.GetObject(
                &BSTR::from(CLASS),
                WBEM_FLAG_RETURN_WBEM_COMPLETE,
                None,
                Some(&mut class),
                None,
            )
        }
        .map_err(|error| failed("GetObject(Win32_EncryptableVolume)", &error))?;
        let class = class.ok_or_else(|| {
            RpcError::new(
                RpcError::SYSTEM_ERROR,
                "WMI gave no Win32_EncryptableVolume",
            )
        })?;
        Ok(Some(Volume {
            services,
            class,
            path: BSTR::from(path),
        }))
    }

    // The method's out parameters once ReturnValue is 0, or the code it returned.
    fn call(
        &self,
        method: &str,
        inputs: &[(&str, i32)],
    ) -> Result<Result<IWbemClassObject, u32>, RpcError> {
        let name = HSTRING::from(method);
        let parameters = if inputs.is_empty() {
            None
        } else {
            let mut signature = None;
            // SAFETY: `signature` receives an owned object; the out signature is not asked for.
            unsafe {
                self.class
                    .GetMethod(&name, 0, &mut signature, std::ptr::null_mut())
            }
            .map_err(|error| failed(&format!("GetMethod({method})"), &error))?;
            let signature = signature.ok_or_else(|| {
                RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    format!("{method} takes no parameters"),
                )
            })?;
            // SAFETY: as above.
            let instance = unsafe { signature.SpawnInstance(0) }
                .map_err(|error| failed(&format!("SpawnInstance({method})"), &error))?;
            for (input, value) in inputs {
                let value = VARIANT::from(*value);
                // SAFETY: the VARIANT outlives the call, which copies it.
                unsafe { instance.Put(&HSTRING::from(*input), 0, &value, 0) }
                    .map_err(|error| failed(&format!("Put({method}.{input})"), &error))?;
            }
            Some(instance)
        };
        let mut out = None;
        // SAFETY: `out` receives an owned object; the path and name are valid BSTRs.
        unsafe {
            self.services.ExecMethod(
                &self.path,
                &BSTR::from(method),
                WBEM_FLAG_RETURN_WBEM_COMPLETE,
                None,
                parameters.as_ref(),
                Some(&mut out),
                None,
            )
        }
        .map_err(|error| failed(&format!("Win32_EncryptableVolume.{method}"), &error))?;
        let out = out.ok_or_else(|| {
            RpcError::new(RpcError::SYSTEM_ERROR, format!("{method} gave no result"))
        })?;
        let code = unsigned(&property(&out, "ReturnValue")?).ok_or_else(|| {
            RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!("{method} gave no ReturnValue"),
            )
        })?;
        Ok(if code == 0 { Ok(out) } else { Err(code) })
    }

    fn number(&self, method: &str, output: &str) -> Result<u32, RpcError> {
        match self.call(method, &[])? {
            Ok(out) => unsigned(&property(&out, output)?).ok_or_else(|| {
                RpcError::new(RpcError::SYSTEM_ERROR, format!("{method} gave no {output}"))
            }),
            Err(code) => Err(returned(method, code)),
        }
    }

    pub fn status(&self) -> Result<Status, RpcError> {
        let conversion = self.number("GetConversionStatus", "ConversionStatus")?;
        let protection = self.number("GetProtectionStatus", "ProtectionStatus")?;
        let mut tpm_protector = false;
        for kind in TPM_PROTECTORS {
            match self.call("GetKeyProtectors", &[("KeyProtectorType", kind)])? {
                Ok(out) => {
                    if count(&property(&out, "VolumeKeyProtectorID")?) > 0 {
                        tpm_protector = true;
                        break;
                    }
                }
                Err(FVE_E_NOT_ACTIVATED) => break,
                Err(code) => return Err(returned("GetKeyProtectors", code)),
            }
        }
        let suspend_count = match self.call("GetSuspendCount", &[])? {
            Ok(out) => Some(unsigned(&property(&out, "SuspendCount")?).ok_or_else(|| {
                RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    "GetSuspendCount gave no SuspendCount",
                )
            })?),
            Err(ERROR_NOT_SUPPORTED | ERROR_NOT_SUPPORTED_WIN32) => None,
            Err(code) => return Err(returned("GetSuspendCount", code)),
        };
        Ok(Status {
            present: true,
            conversion: Some(conversion),
            protection: Some(protection),
            tpm_protector: Some(tpm_protector),
            suspend_count,
        })
    }

    pub fn disable_protectors(&self, reboots: u32) -> Result<(), RpcError> {
        let count = i32::try_from(reboots).unwrap_or(1);
        match self.call("DisableKeyProtectors", &[("DisableCount", count)])? {
            Ok(_) => Ok(()),
            Err(code) => Err(returned("DisableKeyProtectors", code)),
        }
    }

    // Also refreshes TPM protectors against the startup the platform has now (Microsoft's EnableKeyProtectors).
    pub fn enable_protectors(&self) -> Result<(), RpcError> {
        match self.call("EnableKeyProtectors", &[])? {
            Ok(_) | Err(FVE_E_NOT_ACTIVATED) => Ok(()),
            Err(code) => Err(returned("EnableKeyProtectors", code)),
        }
    }
}

fn returned(method: &str, code: u32) -> RpcError {
    RpcError::new(
        RpcError::SYSTEM_ERROR,
        format!("Win32_EncryptableVolume.{method} returned 0x{code:08X}"),
    )
}

fn property(object: &IWbemClassObject, name: &str) -> Result<VARIANT, RpcError> {
    let mut value = VARIANT::default();
    // SAFETY: `value` receives a copy the VARIANT's Drop clears.
    unsafe { object.Get(&HSTRING::from(name), 0, &mut value, None, None) }
        .map_err(|error| failed(&format!("Get({name})"), &error))?;
    Ok(value)
}

// SAFETY for the readers below: `vt` says which member of the VARIANT is set. WMI gives uint32 as VT_I4.
fn unsigned(value: &VARIANT) -> Option<u32> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_I4).then(|| inner.Anonymous.lVal as u32)
    }
}

fn string(value: &VARIANT) -> Option<String> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_BSTR).then(|| inner.Anonymous.bstrVal.to_string())
    }
}

// The elements of a one-dimensional string array; anything else, VT_NULL included, holds none.
fn count(value: &VARIANT) -> u32 {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        if inner.vt != VT_ARRAY | VT_BSTR {
            return 0;
        }
        let array: *const SAFEARRAY = inner.Anonymous.parray;
        if array.is_null() || (*array).cDims != 1 {
            return 0;
        }
        (*array).rgsabound[0].cElements
    }
}
