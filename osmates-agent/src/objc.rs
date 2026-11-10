// The Objective-C runtime's C functions (objc/runtime.h, objc/message.h) for the few AppKit methods the session helper
// calls. objc_msgSend is cast to each method's own signature, as message.h asks, and objects are held as `Cf`, since
// CFRetain and CFRelease take any Objective-C object (CFBridgingRetain).

use std::ffi::{CStr, c_char, c_void};

use crate::cf::{Cf, Raw};

pub type Sel = Raw;

#[link(name = "objc", kind = "dylib")]
unsafe extern "C" {
    fn objc_getClass(name: *const c_char) -> Raw;
    fn sel_registerName(name: *const c_char) -> Sel;
    fn objc_msgSend();
    fn objc_allocateClassPair(superclass: Raw, name: *const c_char, extra_bytes: usize) -> Raw;
    fn objc_registerClassPair(class: Raw);
    fn objc_getProtocol(name: *const c_char) -> Raw;
    fn class_addMethod(
        class: Raw,
        name: Sel,
        implementation: *const c_void,
        types: *const c_char,
    ) -> u8;
    fn class_addProtocol(class: Raw, protocol: Raw) -> u8;
}

// A class the process has loaded, or None.
pub fn class(name: &CStr) -> Option<Raw> {
    // SAFETY: a NUL-terminated name.
    let class = unsafe { objc_getClass(name.as_ptr()) };
    (!class.is_null()).then_some(class)
}

pub fn selector(name: &CStr) -> Sel {
    // SAFETY: a NUL-terminated name; the runtime registers it once and keeps it.
    unsafe { sel_registerName(name.as_ptr()) }
}

// SAFETY: `F` is `unsafe extern "C" fn(receiver, Sel, arguments...) -> result` as the method is declared.
pub unsafe fn message<F: Copy>() -> F {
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

pub unsafe fn perform_with(receiver: Raw, name: &CStr, argument: Raw) {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, Raw) = message();
        send(receiver, selector(name), argument)
    }
}

pub unsafe fn set_flag(receiver: Raw, name: &CStr, value: bool) {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, u8) = message();
        send(receiver, selector(name), u8::from(value))
    }
}

pub unsafe fn set_integer(receiver: Raw, name: &CStr, value: isize) {
    // SAFETY: see above.
    unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, isize) = message();
        send(receiver, selector(name), value)
    }
}

// A subclass made at run time, registered before any instance of it is made.
pub struct NewClass(Raw);

impl NewClass {
    // None when `superclass` is not loaded, or a class already has the name.
    pub fn begin(superclass: &CStr, name: &CStr) -> Option<NewClass> {
        let superclass = class(superclass)?;
        // SAFETY: a loaded class and a NUL-terminated name.
        let made = unsafe { objc_allocateClassPair(superclass, name.as_ptr(), 0) };
        (!made.is_null()).then_some(NewClass(made))
    }

    // SAFETY: `implementation` is an `extern "C" fn(receiver, Sel, arguments...) -> result` whose types `types`
    // encodes, as the runtime's type encodings write them.
    pub unsafe fn method(
        &mut self,
        name: &CStr,
        implementation: *const c_void,
        types: &CStr,
    ) -> bool {
        // SAFETY: a class being made, a registered selector and a NUL-terminated encoding.
        unsafe { class_addMethod(self.0, selector(name), implementation, types.as_ptr()) != 0 }
    }

    // A protocol the runtime has no record of, as one no loaded code adopts, is left out.
    pub fn conform(&mut self, protocol: &CStr) {
        // SAFETY: a NUL-terminated name.
        let protocol = unsafe { objc_getProtocol(protocol.as_ptr()) };
        if !protocol.is_null() {
            // SAFETY: a class being made and a protocol of the runtime.
            unsafe { class_addProtocol(self.0, protocol) };
        }
    }

    pub fn register(self) -> Raw {
        // SAFETY: a class allocated above, registered once.
        unsafe { objc_registerClassPair(self.0) };
        self.0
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

    unsafe extern "C" fn twice(_: Raw, _: Sel, value: isize) -> isize {
        value * 2
    }

    // A subclass made at run time answers its own method, and a name is taken once.
    #[test]
    fn makes_a_class_at_run_time() {
        Library::open(c"/System/Library/Frameworks/Foundation.framework/Foundation").unwrap();
        let mut made = NewClass::begin(c"NSObject", c"OSMatesObjcTestDoubler").unwrap();
        // SAFETY: `twice` takes and returns an NSInteger, as "q@:q" says.
        assert!(unsafe { made.method(c"twice:", twice as *const c_void, c"q@:q") });
        made.conform(c"NSCopying");
        made.conform(c"OSMatesNoSuchProtocol");
        let class = made.register();
        assert!(NewClass::begin(c"NSObject", c"OSMatesObjcTestDoubler").is_none());
        assert!(NewClass::begin(c"OSMatesNoSuchClass", c"OSMatesObjcTestOther").is_none());
        // SAFETY: +new returns an owned instance, whose -twice: is the function above; -conformsToProtocol: takes a
        // protocol and returns a BOOL.
        unsafe {
            let object = owned(class, c"new").unwrap();
            let send: unsafe extern "C" fn(Raw, Sel, isize) -> isize = message();
            assert_eq!(send(object.raw(), selector(c"twice:"), 21), 42);
            let copying = objc_getProtocol(c"NSCopying".as_ptr());
            assert!(flag_with(object.raw(), c"conformsToProtocol:", copying));
        }
    }
}
