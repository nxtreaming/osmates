use std::ffi::c_void;
use std::fs;
use std::io::{self, Write};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::Path;
use std::ptr;

use windows_sys::Win32::Foundation::{
    ERROR_ALREADY_EXISTS, ERROR_SUCCESS, INVALID_HANDLE_VALUE, LocalFree,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo, SDDL_REVISION_1,
    SE_FILE_OBJECT, SetSecurityInfo,
};
use windows_sys::Win32::Security::Cryptography::{
    CERT_CONTEXT, CERT_FRIENDLY_NAME_PROP_ID, CERT_STORE_ADD_REPLACE_EXISTING,
    CERT_STORE_PROV_SYSTEM_W, CERT_SYSTEM_STORE_LOCAL_MACHINE, CRYPT_INTEGER_BLOB,
    CertAddEncodedCertificateToStore, CertCloseStore, CertDeleteCertificateFromStore,
    CertDuplicateCertificateContext, CertEnumCertificatesInStore, CertFreeCertificateContext,
    CertGetCertificateContextProperty, CertOpenStore, CertSetCertificateContextProperty,
    HCERTSTORE, X509_ASN_ENCODING,
};
use windows_sys::Win32::Security::{
    DACL_SECURITY_INFORMATION, GetSecurityDescriptorDacl, IsWellKnownSid,
    OWNER_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID,
    SECURITY_ATTRIBUTES, WinBuiltinAdministratorsSid, WinLocalSystemSid,
};
use windows_sys::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, CreateDirectoryW, CreateFileW, FILE_ATTRIBUTE_DIRECTORY,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_READ_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE, GetFileInformationByHandle,
    OPEN_EXISTING, READ_CONTROL, WRITE_DAC,
};

use super::{State, pem};
use crate::protocol::RpcError;

pub const NAME: &str = "OSMates authority";
pub const FOLDER: &str = r"C:\ProgramData\OSMates";
pub const FILE: &str = r"C:\ProgramData\OSMates\authority.pem";
const FILE_NAME: &str = "authority.pem";

// SYSTEM and Administrators in full and Users reading, protected from ProgramData's ACEs, which let Users make files.
const FOLDER_SDDL: &str = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)";

// The local machine's Root store, which every account's TLS trusts; the current user's is held to a protected list.
struct Store(HCERTSTORE);

impl Store {
    fn root() -> io::Result<Store> {
        let name: Vec<u16> = "Root".encode_utf16().chain([0]).collect();
        // SAFETY: a NUL-terminated name for the system store provider.
        let store = unsafe {
            CertOpenStore(
                CERT_STORE_PROV_SYSTEM_W,
                0,
                0,
                CERT_SYSTEM_STORE_LOCAL_MACHINE,
                name.as_ptr().cast(),
            )
        };
        if store.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Store(store))
    }

    // Each certificate whose friendly name is `name`, which OSMates set.
    fn remove_named(&self, name: &str) -> io::Result<usize> {
        let mut removed = 0;
        let mut previous: *const CERT_CONTEXT = ptr::null();
        loop {
            // SAFETY: the store is open; the call frees the previous context.
            let context = unsafe { CertEnumCertificatesInStore(self.0, previous) };
            if context.is_null() {
                return Ok(removed);
            }
            previous = context;
            if friendly_name(context).as_deref() == Some(name) {
                // SAFETY: deleting frees the context it takes, so it takes a copy and the walk keeps its own.
                if unsafe {
                    CertDeleteCertificateFromStore(CertDuplicateCertificateContext(context))
                } == 0
                {
                    let error = io::Error::last_os_error();
                    // SAFETY: the walk's context, ended early.
                    unsafe { CertFreeCertificateContext(context) };
                    return Err(error);
                }
                removed += 1;
            }
        }
    }

    fn add(&self, der: &[u8], name: &str) -> io::Result<()> {
        let mut context: *mut CERT_CONTEXT = ptr::null_mut();
        // SAFETY: the bytes are a certificate's DER of that length; the context comes back owned.
        let added = unsafe {
            CertAddEncodedCertificateToStore(
                self.0,
                X509_ASN_ENCODING,
                der.as_ptr(),
                der.len() as u32,
                CERT_STORE_ADD_REPLACE_EXISTING,
                &mut context,
            )
        };
        if added == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut text: Vec<u16> = name.encode_utf16().chain([0]).collect();
        let blob = CRYPT_INTEGER_BLOB {
            cbData: (text.len() * 2) as u32,
            pbData: text.as_mut_ptr().cast(),
        };
        // SAFETY: a valid context and a blob of the NUL-terminated name.
        let named = unsafe {
            CertSetCertificateContextProperty(
                context,
                CERT_FRIENDLY_NAME_PROP_ID,
                0,
                (&raw const blob).cast(),
            )
        };
        let error = io::Error::last_os_error();
        // SAFETY: the context the add returned.
        unsafe { CertFreeCertificateContext(context) };
        if named == 0 {
            return Err(error);
        }
        Ok(())
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        // SAFETY: the store is open.
        unsafe { CertCloseStore(self.0, 0) };
    }
}

fn friendly_name(context: *const CERT_CONTEXT) -> Option<String> {
    let mut size = 0u32;
    // SAFETY: a null buffer asks for the size.
    if unsafe {
        CertGetCertificateContextProperty(
            context,
            CERT_FRIENDLY_NAME_PROP_ID,
            ptr::null_mut(),
            &mut size,
        )
    } == 0
    {
        return None;
    }
    let mut units = vec![0u16; (size as usize).div_ceil(2)];
    // SAFETY: the buffer holds `size` bytes.
    if unsafe {
        CertGetCertificateContextProperty(
            context,
            CERT_FRIENDLY_NAME_PROP_ID,
            units.as_mut_ptr().cast::<c_void>(),
            &mut size,
        )
    } == 0
    {
        return None;
    }
    let length = units
        .iter()
        .position(|&unit| unit == 0)
        .unwrap_or(units.len());
    String::from_utf16(&units[..length]).ok()
}

pub fn install(der: &[u8], name: &str) -> Result<State, RpcError> {
    let failed = |error: io::Error| {
        RpcError::system(
            "cannot add the authority to the local machine's Root store",
            &error,
        )
    };
    let store = Store::root().map_err(failed)?;
    store.remove_named(name).map_err(failed)?;
    store.add(der, name).map_err(failed)?;
    write(Path::new(FOLDER), FILE_NAME, &pem(der))
        .map_err(|error| RpcError::system(&format!("cannot write {FILE}"), &error))?;
    Ok(State::Trusted)
}

pub fn remove(name: &str) -> Result<State, RpcError> {
    let store = Store::root()
        .map_err(|error| RpcError::system("cannot open the local machine's Root store", &error))?;
    store.remove_named(name).map_err(|error| {
        RpcError::system("cannot remove the authority from the Root store", &error)
    })?;
    let removed = match fs::symlink_metadata(FOLDER) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        _ => own_folder(Path::new(FOLDER)).and_then(|_held| remove_name(Path::new(FILE))),
    };
    removed.map_err(|error| RpcError::system(&format!("cannot remove {FILE}"), &error))?;
    Ok(State::Removed)
}

// A name already in the folder, which may be another's link, goes, and the file is made anew where only SYSTEM and
// Administrators make files.
fn write(folder: &Path, name: &str, text: &str) -> io::Result<()> {
    let _held = own_folder(folder)?;
    let path = folder.join(name);
    remove_name(&path)?;
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)?;
    file.write_all(text.as_bytes())
}

fn remove_name(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

// The folder, made with FOLDER_SDDL. One that exists is taken only as a directory that is no reparse point and that
// SYSTEM or Administrators own, since any user may make the folder or a junction there first, and it then gets
// FOLDER_SDDL's DACL. The handle, without FILE_SHARE_DELETE, keeps it from being moved while it is held.
fn own_folder(folder: &Path) -> io::Result<OwnedHandle> {
    let sddl: Vec<u16> = FOLDER_SDDL.encode_utf16().chain([0]).collect();
    let mut made: PSECURITY_DESCRIPTOR = ptr::null_mut();
    // SAFETY: a NUL-terminated SDDL string; the descriptor comes back owned.
    if unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut made,
            ptr::null_mut(),
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    let descriptor = Descriptor(made);
    let name: Vec<u16> = folder.as_os_str().encode_wide().chain([0]).collect();
    let attributes = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.0,
        bInheritHandle: 0,
    };
    // SAFETY: the name is NUL-terminated and the attributes and their descriptor outlive the call.
    if unsafe { CreateDirectoryW(name.as_ptr(), &attributes) } == 0 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(ERROR_ALREADY_EXISTS as i32) {
            return Err(error);
        }
    }
    // SAFETY: the name is NUL-terminated; a reparse point is opened itself, not followed.
    let raw = unsafe {
        CreateFileW(
            name.as_ptr(),
            READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            ptr::null_mut(),
        )
    };
    if raw == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreateFileW opened the handle.
    let handle = unsafe { OwnedHandle::from_raw_handle(raw) };
    let refused = |reason: &str| {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("{} {reason}", folder.display()),
        )
    };
    // SAFETY: a plain struct of integers, which the call fills.
    let mut information: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    // SAFETY: the handle is open.
    if unsafe { GetFileInformationByHandle(handle.as_raw_handle(), &mut information) } == 0 {
        return Err(io::Error::last_os_error());
    }
    if information.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0
        || information.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
    {
        return Err(refused("is not a folder of its own"));
    }
    let mut owner: PSID = ptr::null_mut();
    let mut read: PSECURITY_DESCRIPTOR = ptr::null_mut();
    // SAFETY: the handle has READ_CONTROL; the owner points into the descriptor, which comes back owned.
    let status = unsafe {
        GetSecurityInfo(
            handle.as_raw_handle(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION,
            &mut owner,
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            &mut read,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    let read = Descriptor(read);
    // SAFETY: the owner SID lives in `read`.
    let trusted = unsafe {
        IsWellKnownSid(owner, WinLocalSystemSid) != 0
            || IsWellKnownSid(owner, WinBuiltinAdministratorsSid) != 0
    };
    drop(read);
    if !trusted {
        return Err(refused("is owned by neither SYSTEM nor Administrators"));
    }
    let (mut present, mut defaulted) = (0, 0);
    let mut dacl = ptr::null_mut();
    // SAFETY: the descriptor the SDDL made, which holds the DACL.
    if unsafe { GetSecurityDescriptorDacl(descriptor.0, &mut present, &mut dacl, &mut defaulted) }
        == 0
    {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the handle has WRITE_DAC, and the DACL lives in `descriptor`.
    let status = unsafe {
        SetSecurityInfo(
            handle.as_raw_handle(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            dacl,
            ptr::null(),
        )
    };
    if status != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    Ok(handle)
}

// A descriptor the system allocated, freed with LocalFree.
struct Descriptor(PSECURITY_DESCRIPTOR);

impl Drop for Descriptor {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: the system allocated it and nothing else frees it.
            unsafe { LocalFree(self.0) };
        }
    }
}

// Run in a guest as LocalSystem (docs/development/guest-agent.md), under a test name so the real authority stays.
#[cfg(test)]
mod tests {
    use super::*;

    const AUTHORITY: &[u8] = include_bytes!("../../tests/fixtures/trust/authority.der");
    const OTHER: &[u8] = include_bytes!("../../tests/fixtures/trust/other.der");
    const TEST_NAME: &str = "OSMates test authority";

    // The DER of each certificate in Root with the friendly name, or of every one.
    fn named(name: Option<&str>) -> Vec<Vec<u8>> {
        let store = Store::root().unwrap();
        let mut found = Vec::new();
        let mut previous: *const CERT_CONTEXT = ptr::null();
        loop {
            // SAFETY: the store is open; the call frees the previous context.
            let context = unsafe { CertEnumCertificatesInStore(store.0, previous) };
            if context.is_null() {
                return found;
            }
            previous = context;
            if name.is_none() || friendly_name(context).as_deref() == name {
                // SAFETY: a valid context's encoded bytes.
                let bytes = unsafe {
                    std::slice::from_raw_parts(
                        (*context).pbCertEncoded,
                        (*context).cbCertEncoded as usize,
                    )
                };
                found.push(bytes.to_vec());
            }
        }
    }

    #[test]
    fn adds_the_authority_to_the_local_machine_root() {
        let store = Store::root().unwrap();
        store.remove_named(TEST_NAME).unwrap();
        store.add(AUTHORITY, TEST_NAME).unwrap();
        assert_eq!(named(Some(TEST_NAME)), [AUTHORITY.to_vec()]);
        store.remove_named(TEST_NAME).unwrap();
    }

    #[test]
    fn replaces_only_the_authority_osmates_set() {
        let store = Store::root().unwrap();
        let before = named(Some(NAME));
        store.remove_named(TEST_NAME).unwrap();
        store.add(AUTHORITY, TEST_NAME).unwrap();
        store.remove_named(TEST_NAME).unwrap();
        store.add(OTHER, TEST_NAME).unwrap();
        assert_eq!(named(Some(TEST_NAME)), [OTHER.to_vec()]);
        assert_eq!(named(Some(NAME)), before);
        store.remove_named(TEST_NAME).unwrap();
    }

    #[test]
    fn removing_leaves_other_roots() {
        let store = Store::root().unwrap();
        let others = named(None).len();
        store.add(AUTHORITY, TEST_NAME).unwrap();
        assert_eq!(store.remove_named(TEST_NAME).unwrap(), 1);
        assert!(named(Some(TEST_NAME)).is_empty());
        assert_eq!(named(None).len(), others);
    }

    #[test]
    fn writes_the_pem_for_tools() {
        let folder = std::env::temp_dir().join("osmates-trust-test");
        write(&folder, FILE_NAME, &pem(OTHER)).unwrap();
        write(&folder, FILE_NAME, &pem(AUTHORITY)).unwrap();
        assert_eq!(
            fs::read_to_string(folder.join(FILE_NAME)).unwrap(),
            pem(AUTHORITY)
        );
        let _ = fs::remove_dir_all(&folder);
    }

    #[test]
    fn refuses_a_folder_that_is_a_link() {
        let base = std::env::temp_dir().join("osmates-trust-link-test");
        let target = base.join("target");
        let link = base.join("link");
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&target).unwrap();
        std::os::windows::fs::symlink_dir(&target, &link).unwrap();
        assert!(write(&link, FILE_NAME, &pem(AUTHORITY)).is_err());
        assert!(!target.join(FILE_NAME).exists());
        let _ = fs::remove_dir(&link);
        let _ = fs::remove_dir_all(&base);
    }
}
