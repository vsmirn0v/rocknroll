#[cfg(target_os = "linux")]
use std::ffi::{CStr, CString};
#[cfg(target_os = "linux")]
use std::ptr::NonNull;

/// Runtime `dlopen` handle keeping optional Linux system libraries out of ELF `DT_NEEDED`.
#[cfg(target_os = "linux")]
pub struct DynLib {
    handle: NonNull<libc::c_void>,
}

#[cfg(target_os = "linux")]
unsafe impl Send for DynLib {}
#[cfg(target_os = "linux")]
unsafe impl Sync for DynLib {}

#[cfg(target_os = "linux")]
impl DynLib {
    pub fn open_any(candidates: &[&str]) -> Option<Self> {
        for name in candidates {
            let Ok(c_name) = CString::new(*name) else {
                continue;
            };
            let ptr = unsafe { libc::dlopen(c_name.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
            if let Some(handle) = NonNull::new(ptr) {
                return Some(Self { handle });
            }
        }
        None
    }

    /// Looks up a symbol pointer by exact C name.
    ///
    /// # Safety
    /// Caller must cast the returned pointer only to the exact C function signature.
    pub unsafe fn symbol(&self, name: &str) -> Option<*mut libc::c_void> {
        let c_name = CString::new(name).ok()?;
        let sym = libc::dlsym(self.handle.as_ptr(), c_name.as_ptr());
        if sym.is_null() {
            None
        } else {
            Some(sym)
        }
    }

    pub fn last_error() -> String {
        let ptr = unsafe { libc::dlerror() };
        if ptr.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned()
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for DynLib {
    fn drop(&mut self) {
        unsafe {
            libc::dlclose(self.handle.as_ptr());
        }
    }
}
