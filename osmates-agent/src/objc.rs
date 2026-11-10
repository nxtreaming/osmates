// The Objective-C runtime's C functions (objc/runtime.h, objc/message.h) for the few AppKit methods the session helper
// calls. objc_msgSend is cast to each method's own signature, as message.h asks, and objects are held as `Cf`, since
// CFRetain and CFRelease take any Objective-C object (CFBridgingRetain).

use std::ffi::{CStr, c_char};

use crate::cf::{Cf, Raw};

pub type Sel = Raw;

#[link(name = "objc", kind = "dylib")]
unsafe extern "C" {
    fn objc_getClass(name: *const c_char) -> Raw;
    fn sel_registerName(name: *const c_char) -> Sel;
    fn objc_msgSend();
}

// A class the process has loaded, or None.
pub fn class(name: &CStr) -> Option<Raw> {
    // SAFETY: a NUL-terminated name.
    let class = unsafe { objc_getClass(name.as_ptr()) };
    (!class.is_null()).then_some(class)
}

fn selector(name: &CStr) -> Sel {
    // SAFETY: a NUL-terminated name; the runtime registers it once and keeps it.
    unsafe { sel_registerName(name.as_ptr()) }
}

// SAFETY: `F` is `unsafe extern "C" fn(receiver, Sel, arguments...) -> result` as the method is declared.
unsafe fn message<F: Copy>() -> F {
    let send = objc_msgSend as unsafe extern "C" fn();
    // SAFETY: the caller names the method's own signature, which objc_msgSend takes when cast to it.
    unsafe { std::mem::transmute_copy(&send) }
}

// SAFETY, for each send below: `receiver` is a valid object or class whose method `name` has the signature the
// function's name and types say, and each object argument is valid.

// A method that returns an object the caller does not own, retained here; nil is None.
pub unsafe fn object(receiver: Raw, name: &CStr) -> Option<Cf> {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel) -> Raw = message();
        Cf::retained(send(receiver, selector(name)))
    }
}

// A method of one object argument that returns an object the caller does not own, retained here.
pub unsafe fn object_with(receiver: Raw, name: &CStr, argument: Raw) -> Option<Cf> {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, Raw) -> Raw = message();
        Cf::retained(send(receiver, selector(name), argument))
    }
}

// `new`, `alloc` and `copy` methods, whose object the caller owns.
pub unsafe fn owned(receiver: Raw, name: &CStr) -> Option<Cf> {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel) -> Raw = message();
        Cf::owned(send(receiver, selector(name)))
    }
}

// An NSInteger result.
pub unsafe fn integer(receiver: Raw, name: &CStr) -> isize {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel) -> isize = message();
        send(receiver, selector(name))
    }
}

// An NSInteger result of one NSUInteger argument, such as an options mask.
pub unsafe fn integer_with(receiver: Raw, name: &CStr, argument: usize) -> isize {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, usize) -> isize = message();
        send(receiver, selector(name), argument)
    }
}

// A BOOL result of one object argument. BOOL is one byte, `bool` on Arm and `signed char` on Intel.
pub unsafe fn flag_with(receiver: Raw, name: &CStr, argument: Raw) -> bool {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, Raw) -> u8 = message();
        send(receiver, selector(name), argument) != 0
    }
}

// A BOOL result of two object arguments.
pub unsafe fn flag_with_two(receiver: Raw, name: &CStr, first: Raw, second: Raw) -> bool {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, Raw, Raw) -> u8 = message();
        send(receiver, selector(name), first, second) != 0
    }
}

// A method that takes and returns nothing.
pub unsafe fn perform(receiver: Raw, name: &CStr) {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel) = message();
        send(receiver, selector(name))
    }
}

// Runs `work` inside an NSAutoreleasePool, which a thread without a run loop drains only so. Foundation must be loaded.
pub fn autoreleasing<T>(work: impl FnOnce() -> T) -> T {
    let pool = class(c"NSAutoreleasePool").map(|pool| {
        // SAFETY: +[NSAutoreleasePool new] returns a pool the caller owns, which -drain releases.
        let send: unsafe extern "C" fn(Raw, Sel) -> Raw = unsafe { message() };
        // SAFETY: as above.
        unsafe { send(pool, selector(c"new")) }
    });
    let result = work();
    if let Some(pool) = pool.filter(|pool| !pool.is_null()) {
        // SAFETY: the pool made above, on this thread, drained once.
        unsafe { perform(pool, c"drain") };
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cf;
    use crate::library::Library;

    #[test]
    fn sends_messages_to_bridged_objects() {
        Library::open(c"/System/Library/Frameworks/Foundation.framework/Foundation").unwrap();
        assert!(class(c"NSAutoreleasePool").is_some());
        assert!(class(c"NSNoSuchClassForOSMates").is_none());
        let text = cf::string("Xin chào");
        // SAFETY: -[NSString length] returns an NSUInteger; -[NSString copy] an owned string; -[NSString
        // isEqualToString:] a BOOL; -[NSString description] the string itself.
        unsafe {
            assert_eq!(integer(text.raw(), c"length"), 8);
            let copy = owned(text.raw(), c"copy").unwrap();
            assert!(flag_with(text.raw(), c"isEqualToString:", copy.raw()));
            assert!(!flag_with(
                text.raw(),
                c"isEqualToString:",
                cf::string("x").raw()
            ));
            let described = autoreleasing(|| object(text.raw(), c"description")).unwrap();
            assert_eq!(described.text().as_deref(), Some("Xin chào"));
        }
    }
}
