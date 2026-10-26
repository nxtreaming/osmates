use std::ffi::{CStr, CString};
use std::io;

#[derive(Debug, Clone, PartialEq)]
pub struct Account {
    pub name: String,
    pub uid: libc::uid_t,
    pub gid: libc::gid_t,
    pub home: String,
    pub shell: String,
}

impl Account {
    pub fn named(name: &str) -> io::Result<Option<Account>> {
        let name = CString::new(name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        lookup(|entry, buffer, result| unsafe {
            // SAFETY: pointers are valid for the call; `lookup` copies the strings out of `buffer`.
            libc::getpwnam_r(
                name.as_ptr(),
                entry,
                buffer.as_mut_ptr(),
                buffer.len(),
                result,
            )
        })
    }

    pub fn with_uid(uid: libc::uid_t) -> io::Result<Option<Account>> {
        lookup(|entry, buffer, result| unsafe {
            // SAFETY: as in `named`.
            libc::getpwuid_r(uid, entry, buffer.as_mut_ptr(), buffer.len(), result)
        })
    }

    pub fn current() -> io::Result<Account> {
        // SAFETY: `geteuid` cannot fail.
        let uid = unsafe { libc::geteuid() };
        Account::with_uid(uid)?.ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::NotFound,
                format!("user {uid} has no account"),
            )
        })
    }

    pub fn groups(&self) -> io::Result<Vec<libc::gid_t>> {
        let name = CString::new(self.name.as_str())
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        let mut capacity: libc::c_int = 32;
        loop {
            let mut groups = vec![0 as libc::gid_t; capacity as usize];
            let mut count = capacity;
            // SAFETY: `groups` holds `count` elements.
            let result = unsafe { group_list(&name, self.gid, groups.as_mut_ptr(), &mut count) };
            if result >= 0 {
                groups.truncate(count as usize);
                return Ok(groups);
            }
            if count <= capacity {
                capacity *= 2;
            } else {
                capacity = count;
            }
            if capacity > 65_536 {
                return Err(io::Error::other("the account is in too many groups"));
            }
        }
    }
}

#[cfg(target_os = "linux")]
unsafe fn group_list(
    name: &CStr,
    gid: libc::gid_t,
    groups: *mut libc::gid_t,
    count: &mut libc::c_int,
) -> libc::c_int {
    // SAFETY: the caller passes a buffer of `count` elements.
    unsafe { libc::getgrouplist(name.as_ptr(), gid, groups, count) }
}

// Darwin's getgrouplist takes signed group ids; only the tests run there.
#[cfg(not(target_os = "linux"))]
unsafe fn group_list(
    name: &CStr,
    gid: libc::gid_t,
    groups: *mut libc::gid_t,
    count: &mut libc::c_int,
) -> libc::c_int {
    // SAFETY: the buffer holds `count` elements, and `gid_t` and `c_int` have the same size.
    unsafe { libc::getgrouplist(name.as_ptr(), gid as libc::c_int, groups.cast(), count) }
}

fn lookup(
    function: impl Fn(*mut libc::passwd, &mut Vec<libc::c_char>, *mut *mut libc::passwd) -> libc::c_int,
) -> io::Result<Option<Account>> {
    let mut buffer = vec![0 as libc::c_char; 1024];
    loop {
        // SAFETY: `passwd` is plain data, which the function fills in.
        let mut entry: libc::passwd = unsafe { std::mem::zeroed() };
        let mut result: *mut libc::passwd = std::ptr::null_mut();
        let status = function(&mut entry, &mut buffer, &mut result);
        if status == libc::ERANGE && buffer.len() < 1 << 20 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status));
        }
        if result.is_null() {
            return Ok(None);
        }
        // SAFETY: on success the entry's strings point into `buffer`, which is still alive.
        let text = |pointer: *const libc::c_char| unsafe {
            if pointer.is_null() {
                String::new()
            } else {
                CStr::from_ptr(pointer).to_string_lossy().into_owned()
            }
        };
        return Ok(Some(Account {
            name: text(entry.pw_name),
            uid: entry.pw_uid,
            gid: entry.pw_gid,
            home: text(entry.pw_dir),
            shell: text(entry.pw_shell),
        }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_current_account_by_name_and_uid() {
        let current = Account::current().unwrap();
        assert_eq!(
            Account::named(&current.name).unwrap(),
            Some(current.clone())
        );
        assert_eq!(
            Account::with_uid(current.uid).unwrap(),
            Some(current.clone())
        );
        assert!(current.groups().unwrap().contains(&current.gid));
    }

    #[test]
    fn an_unknown_name_has_no_account() {
        assert_eq!(Account::named("osmates-no-such-user").unwrap(), None);
        assert!(Account::named("nul\0name").is_err());
        assert_eq!(Account::with_uid(3_999_999_999).unwrap(), None);
    }
}
