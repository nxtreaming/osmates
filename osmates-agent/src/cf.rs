// CoreFoundation, which the agent links as a daemon-safe framework: owned references released on drop, and typed reads
// of the values that AX, CoreGraphics, Security and SystemConfiguration give.

use std::ffi::c_void;
use std::ptr::NonNull;

use crate::accessibility::walk::{VALUE_CHARS, decode_units};

pub type Raw = *const c_void;

#[repr(C)]
pub struct Opaque {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Range {
    location: isize,
    length: isize,
}

const UTF8: u32 = 0x0800_0100;
const FLOAT64: isize = 6;
const SINT32: isize = 3;
const POSIX_PATH: isize = 0;
// One character more than the walk keeps of any text, even when each is a surrogate pair, so the walk sees the cut.
const MAX_UNITS: usize = 2 * (VALUE_CHARS + 1);

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRetain(object: Raw) -> Raw;
    fn CFRelease(object: Raw);
    fn CFGetTypeID(object: Raw) -> usize;
    fn CFEqual(one: Raw, other: Raw) -> u8;
    fn CFStringGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFBooleanGetTypeID() -> usize;
    fn CFArrayGetTypeID() -> usize;
    fn CFDictionaryGetTypeID() -> usize;
    fn CFURLGetTypeID() -> usize;
    fn CFStringCreateWithBytes(
        allocator: Raw,
        bytes: *const u8,
        length: isize,
        encoding: u32,
        external: u8,
    ) -> Raw;
    fn CFStringGetLength(string: Raw) -> isize;
    fn CFStringGetCharacters(string: Raw, range: Range, buffer: *mut u16);
    fn CFNumberCreate(allocator: Raw, kind: isize, value: *const c_void) -> Raw;
    fn CFNumberGetValue(number: Raw, kind: isize, value: *mut c_void) -> u8;
    fn CFBooleanGetValue(boolean: Raw) -> u8;
    fn CFArrayCreate(
        allocator: Raw,
        values: *const Raw,
        count: isize,
        callbacks: *const Opaque,
    ) -> Raw;
    fn CFArrayGetCount(array: Raw) -> isize;
    fn CFArrayGetValueAtIndex(array: Raw, index: isize) -> Raw;
    fn CFDictionaryCreate(
        allocator: Raw,
        keys: *const Raw,
        values: *const Raw,
        count: isize,
        key_callbacks: *const Opaque,
        value_callbacks: *const Opaque,
    ) -> Raw;
    fn CFDictionaryGetValue(dictionary: Raw, key: Raw) -> Raw;
    fn CFURLCopyFileSystemPath(url: Raw, style: isize) -> Raw;
    fn CFDataCreate(allocator: Raw, bytes: *const u8, length: isize) -> Raw;
    fn CFDataGetTypeID() -> usize;
    fn CFDataGetLength(data: Raw) -> isize;
    fn CFDataGetBytePtr(data: Raw) -> *const u8;
    fn CFURLCreateWithFileSystemPath(allocator: Raw, path: Raw, style: isize, folder: u8) -> Raw;
    fn CFURLCreateWithString(allocator: Raw, string: Raw, base: Raw) -> Raw;
    fn CFURLCreateFilePathURL(allocator: Raw, url: Raw, error: *mut Raw) -> Raw;
    fn CFURLGetString(url: Raw) -> Raw;
    static kCFTypeArrayCallBacks: Opaque;
    static kCFTypeDictionaryKeyCallBacks: Opaque;
    static kCFTypeDictionaryValueCallBacks: Opaque;
    static kCFBooleanTrue: Raw;
    static kCFBooleanFalse: Raw;
}

// A CFTypeRef this code owns one reference to.
pub struct Cf(NonNull<c_void>);

impl Cf {
    // SAFETY: `raw` is null or a reference the caller owns, from a Create or Copy function.
    pub unsafe fn owned(raw: Raw) -> Option<Cf> {
        NonNull::new(raw.cast_mut()).map(Cf)
    }

    // SAFETY: `raw` is null or a valid reference the caller does not own, which this retains.
    pub unsafe fn retained(raw: Raw) -> Option<Cf> {
        let object = NonNull::new(raw.cast_mut())?;
        // SAFETY: the caller says it is valid.
        unsafe { CFRetain(raw) };
        Some(Cf(object))
    }

    pub fn raw(&self) -> Raw {
        self.0.as_ptr()
    }

    fn is(&self, kind: unsafe extern "C" fn() -> usize) -> bool {
        // SAFETY: the reference is valid; the type functions take nothing.
        unsafe { CFGetTypeID(self.raw()) == kind() }
    }

    pub fn type_id(&self) -> usize {
        // SAFETY: the reference is valid.
        unsafe { CFGetTypeID(self.raw()) }
    }

    pub fn text(&self) -> Option<String> {
        if !self.is(CFStringGetTypeID) {
            return None;
        }
        // SAFETY: a CFString; the buffer holds the units asked for.
        unsafe {
            let length = (CFStringGetLength(self.raw()).max(0) as usize).min(MAX_UNITS);
            let mut units = vec![0u16; length];
            CFStringGetCharacters(
                self.raw(),
                Range {
                    location: 0,
                    length: length as isize,
                },
                units.as_mut_ptr(),
            );
            Some(decode_units(&units, MAX_UNITS))
        }
    }

    pub fn number(&self) -> Option<f64> {
        if !self.is(CFNumberGetTypeID) {
            return None;
        }
        let mut value = 0f64;
        // SAFETY: a CFNumber, read into a double.
        unsafe { CFNumberGetValue(self.raw(), FLOAT64, (&raw mut value).cast()) };
        Some(value)
    }

    pub fn integer(&self) -> Option<i32> {
        if !self.is(CFNumberGetTypeID) {
            return None;
        }
        let mut value = 0i32;
        // SAFETY: a CFNumber, read into an int.
        unsafe { CFNumberGetValue(self.raw(), SINT32, (&raw mut value).cast()) };
        Some(value)
    }

    pub fn flag(&self) -> Option<bool> {
        if !self.is(CFBooleanGetTypeID) {
            return None;
        }
        // SAFETY: a CFBoolean.
        Some(unsafe { CFBooleanGetValue(self.raw()) } != 0)
    }

    // The items of an array, each retained.
    pub fn items(&self) -> Option<Vec<Cf>> {
        if !self.is(CFArrayGetTypeID) {
            return None;
        }
        // SAFETY: a CFArray; each item is valid while the array is, and retained here.
        unsafe {
            let count = CFArrayGetCount(self.raw()).max(0);
            Some(
                (0..count)
                    .filter_map(|index| Cf::retained(CFArrayGetValueAtIndex(self.raw(), index)))
                    .collect(),
            )
        }
    }

    pub fn get(&self, key: Raw) -> Option<Cf> {
        if !self.is(CFDictionaryGetTypeID) {
            return None;
        }
        // SAFETY: a CFDictionary; the value is valid while it is, and retained here.
        unsafe { Cf::retained(CFDictionaryGetValue(self.raw(), key)) }
    }

    pub fn path(&self) -> Option<String> {
        if !self.is(CFURLGetTypeID) {
            return None;
        }
        // SAFETY: a CFURL; the path is a new string.
        unsafe { Cf::owned(CFURLCopyFileSystemPath(self.raw(), POSIX_PATH)) }?.text()
    }

    pub fn bytes(&self) -> Option<Vec<u8>> {
        if !self.is(CFDataGetTypeID) {
            return None;
        }
        // SAFETY: a CFData, whose bytes stay while it does.
        unsafe {
            let length = CFDataGetLength(self.raw()).max(0) as usize;
            let start = CFDataGetBytePtr(self.raw());
            if start.is_null() || length == 0 {
                return Some(Vec::new());
            }
            Some(std::slice::from_raw_parts(start, length).to_vec())
        }
    }

    // The path a file URL string names, a file reference URL's too.
    pub fn file_path(&self) -> Option<String> {
        if !self.is(CFStringGetTypeID) {
            return None;
        }
        // SAFETY: a CFString; each URL comes back owned.
        let url = unsafe {
            Cf::owned(CFURLCreateWithString(
                std::ptr::null(),
                self.raw(),
                std::ptr::null(),
            ))
        }?;
        // SAFETY: a CFURL; the error is not asked for.
        let path_url = unsafe {
            Cf::owned(CFURLCreateFilePathURL(
                std::ptr::null(),
                url.raw(),
                std::ptr::null_mut(),
            ))
        }?;
        path_url.path()
    }
}

// A file URL, which is an NSURL to AppKit.
pub fn file_location(path: &str, folder: bool) -> Option<Cf> {
    let path = string(path);
    // SAFETY: a CFString path; the URL comes back owned.
    unsafe {
        Cf::owned(CFURLCreateWithFileSystemPath(
            std::ptr::null(),
            path.raw(),
            POSIX_PATH,
            u8::from(folder),
        ))
    }
}

// A file URL's string, as `public.file-url` holds it.
pub fn file_url(path: &str, folder: bool) -> Option<Cf> {
    let url = file_location(path, folder)?;
    // SAFETY: a CFURL, whose string is retained here.
    unsafe { Cf::retained(CFURLGetString(url.raw())) }
}

impl Clone for Cf {
    fn clone(&self) -> Cf {
        // SAFETY: the reference is valid; the clone owns the new one.
        unsafe { CFRetain(self.raw()) };
        Cf(self.0)
    }
}

impl Drop for Cf {
    fn drop(&mut self) {
        // SAFETY: this owns one reference.
        unsafe { CFRelease(self.raw()) };
    }
}

impl PartialEq for Cf {
    fn eq(&self, other: &Cf) -> bool {
        // SAFETY: both are valid.
        unsafe { CFEqual(self.raw(), other.raw()) != 0 }
    }
}

pub fn string(text: &str) -> Cf {
    // SAFETY: the bytes are UTF-8 of the given length; a string always comes back for them.
    unsafe {
        Cf::owned(CFStringCreateWithBytes(
            std::ptr::null(),
            text.as_ptr(),
            text.len() as isize,
            UTF8,
            0,
        ))
    }
    .expect("CoreFoundation makes a string of UTF-8")
}

pub fn number(value: f64) -> Cf {
    // SAFETY: a double, copied into the number.
    unsafe {
        Cf::owned(CFNumberCreate(
            std::ptr::null(),
            FLOAT64,
            (&raw const value).cast(),
        ))
    }
    .expect("CoreFoundation makes a number")
}

pub fn boolean(value: bool) -> Raw {
    // SAFETY: the two booleans are constants of the framework.
    unsafe {
        if value {
            kCFBooleanTrue
        } else {
            kCFBooleanFalse
        }
    }
}

pub fn array(items: &[Raw]) -> Cf {
    // SAFETY: each item is a valid CFTypeRef, which the array retains.
    unsafe {
        Cf::owned(CFArrayCreate(
            std::ptr::null(),
            items.as_ptr(),
            items.len() as isize,
            &raw const kCFTypeArrayCallBacks,
        ))
    }
    .expect("CoreFoundation makes an array")
}

pub fn dictionary(entries: &[(Raw, Raw)]) -> Cf {
    let keys: Vec<Raw> = entries.iter().map(|(key, _)| *key).collect();
    let values: Vec<Raw> = entries.iter().map(|(_, value)| *value).collect();
    // SAFETY: keys and values are valid CFTypeRefs, which the dictionary retains.
    unsafe {
        Cf::owned(CFDictionaryCreate(
            std::ptr::null(),
            keys.as_ptr(),
            values.as_ptr(),
            entries.len() as isize,
            &raw const kCFTypeDictionaryKeyCallBacks,
            &raw const kCFTypeDictionaryValueCallBacks,
        ))
    }
    .expect("CoreFoundation makes a dictionary")
}

pub fn data(bytes: &[u8]) -> Cf {
    // SAFETY: the bytes are copied.
    unsafe {
        Cf::owned(CFDataCreate(
            std::ptr::null(),
            bytes.as_ptr(),
            bytes.len() as isize,
        ))
    }
    .expect("CoreFoundation makes data")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_values_it_makes() {
        assert_eq!(string("Xin chào").text().as_deref(), Some("Xin chào"));
        assert_eq!(number(2.5).number(), Some(2.5));
        assert_eq!(number(42.0).integer(), Some(42));
        assert_eq!(string("42").number(), None);
        // SAFETY: a constant of the framework, retained here.
        let yes = unsafe { Cf::retained(boolean(true)) }.unwrap();
        assert_eq!((yes.flag(), yes.text()), (Some(true), None));

        let items = array(&[string("a").raw(), number(1.0).raw()]);
        let read = items.items().unwrap();
        assert_eq!(read.len(), 2);
        assert_eq!(read[0].text().as_deref(), Some("a"));
        assert_eq!(read[1].number(), Some(1.0));
        assert!(string("a").items().is_none());

        let key = string("key");
        let entries = dictionary(&[(key.raw(), string("value").raw())]);
        assert_eq!(
            entries.get(key.raw()).and_then(|value| value.text()),
            Some("value".into())
        );
        assert!(entries.get(string("other").raw()).is_none());
        assert!(items.get(key.raw()).is_none());
        assert!(string("value") == entries.get(key.raw()).unwrap());
    }

    #[test]
    fn a_long_text_stops_one_character_past_what_the_walk_keeps() {
        assert_eq!(string(&"a".repeat(5000)).text().unwrap().len(), MAX_UNITS);
        // One unit, then pairs: the read ends inside a pair, whose first half is dropped.
        let astral = format!("a{}", "😀".repeat(2000));
        let read = string(&astral).text().unwrap();
        assert_eq!(read.chars().count(), VALUE_CHARS + 1);
        assert!(read.ends_with('😀'));
    }

    #[test]
    fn a_file_url_reads_as_its_path() {
        let path = string("/Applications/Safari.app");
        // SAFETY: a CFString path; the URL comes back owned.
        let url = unsafe {
            Cf::owned(CFURLCreateWithFileSystemPath(
                std::ptr::null(),
                path.raw(),
                POSIX_PATH,
                1,
            ))
        }
        .unwrap();
        assert_eq!(url.path().as_deref(), Some("/Applications/Safari.app"));
        assert_eq!(path.path(), None);
    }

    // A URL keeps a path in its file system form, which decomposes accents; APFS finds the file by either.
    #[test]
    fn a_file_url_string_names_its_path() {
        for (path, folder, read) in [
            (
                "/Users/dat/Ghi chú 😀.txt",
                false,
                "/Users/dat/Ghi chu\u{301} 😀.txt",
            ),
            ("/tmp/a b", true, "/tmp/a b"),
        ] {
            let url = file_url(path, folder).unwrap();
            assert!(url.text().unwrap().starts_with("file:///"));
            assert_eq!(url.file_path().as_deref(), Some(read));
        }
        assert_eq!(string("not a url").file_path(), None);
    }

    #[test]
    fn reads_data() {
        assert_eq!(data(b"bytes").bytes().unwrap(), b"bytes");
        assert_eq!(data(b"").bytes().unwrap(), b"");
        assert_eq!(string("a").bytes(), None);
    }
}
