// A system framework the session helper loads with dlopen: AX, CoreGraphics, ImageIO and AppKit are no daemon-safe
// frameworks (TN2083), so the executable the LaunchDaemon runs links none of them.

use std::ffi::{CStr, c_void};

use crate::cf::Raw;

pub(crate) struct Library(*mut c_void, &'static CStr);

impl Library {
    pub(crate) fn open(path: &'static CStr) -> Result<Library, String> {
        // SAFETY: a NUL-terminated path; the library is never closed.
        let handle = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
        if handle.is_null() {
            return Err(format!("cannot load {}", path.to_string_lossy()));
        }
        Ok(Library(handle, path))
    }

    pub(crate) fn symbol(&self, name: &CStr) -> Result<*mut c_void, String> {
        // SAFETY: the handle is open and the name NUL-terminated.
        let symbol = unsafe { libc::dlsym(self.0, name.as_ptr()) };
        if symbol.is_null() {
            let framework = self.1.to_string_lossy();
            let framework = framework.rsplit('/').next().unwrap_or_default();
            return Err(format!("{framework} has no {}", name.to_string_lossy()));
        }
        Ok(symbol)
    }

    // SAFETY: `T` is the function pointer type of the symbol's C declaration.
    pub(crate) unsafe fn function<T: Copy>(&self, name: &CStr) -> Result<T, String> {
        let symbol = self.symbol(name)?;
        // SAFETY: a function's address, as the caller's type says.
        Ok(unsafe { std::mem::transmute_copy::<*mut c_void, T>(&symbol) })
    }

    // The value of a constant such as `extern CFStringRef kAXTrustedCheckOptionPrompt`.
    pub(crate) fn constant(&self, name: &CStr) -> Result<Raw, String> {
        let symbol = self.symbol(name)?;
        // SAFETY: the symbol is the address of a CFStringRef variable.
        Ok(unsafe { *(symbol as *const Raw) })
    }
}
