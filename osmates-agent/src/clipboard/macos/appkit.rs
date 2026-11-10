// NSPasteboard's general pasteboard through the Objective-C runtime's C functions, and ImageIO with CoreGraphics for
// its images. The frameworks load with dlopen on the helper's pasteboard thread. The methods used report failure by
// their result; an Objective-C exception would end the helper, which launchd starts again (ADR-0045 point 12).

use std::ffi::{CStr, c_void};
use std::path::PathBuf;
use std::sync::OnceLock;

use super::{Contents, Image, Pasteboard, Picture, Put, Text};
use crate::cf::{self, Cf, Raw};
use crate::clipboard::{MAX_TEXT, Origin, fits};
use crate::library::Library;
use crate::objc;
use crate::protocol::RpcError;

const APP_KIT: &CStr = c"/System/Library/Frameworks/AppKit.framework/AppKit";
const IMAGE_IO: &CStr = c"/System/Library/Frameworks/ImageIO.framework/ImageIO";
const CORE_GRAPHICS: &CStr = c"/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics";

const TEXT: &str = "public.utf8-plain-text";
const PNG: &str = "public.png";
const TIFF: &str = "public.tiff";
const FILE_URL: &str = "public.file-url";
// A password manager's mark (nspasteboard.org), which clipboard managers neither show nor keep.
const CONCEALED: &str = "org.nspasteboard.ConcealedType";
// The origin is in the type's name, so the types alone tell it, without reading data.
const FROM_HOST: &str = "com.osmates.clipboard.from-host";
const FROM_MAC: &str = "com.osmates.clipboard.from-mac";
// NSPasteboardContentsCurrentHostOnly: kept off the user's other devices.
const CURRENT_HOST_ONLY: usize = 1;
// kCGImageAlphaPremultipliedFirst with kCGBitmapByteOrder32Little: B, G, R, A in memory.
const BGRA_PREMULTIPLIED: u32 = 2 | (2 << 12);

#[repr(C)]
#[derive(Clone, Copy)]
struct CgRect {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

struct Images {
    source_with_data: unsafe extern "C" fn(Raw, Raw) -> Raw,
    source_properties: unsafe extern "C" fn(Raw, usize, Raw) -> Raw,
    source_image: unsafe extern "C" fn(Raw, usize, Raw) -> Raw,
    destination_with_data: unsafe extern "C" fn(Raw, Raw, usize, Raw) -> Raw,
    destination_add: unsafe extern "C" fn(Raw, Raw, Raw),
    destination_finalize: unsafe extern "C" fn(Raw) -> bool,
    pixel_width: Raw,
    pixel_height: Raw,
    color_space_with_name: unsafe extern "C" fn(Raw) -> Raw,
    srgb: Raw,
    bitmap_context: unsafe extern "C" fn(*mut c_void, usize, usize, usize, usize, Raw, u32) -> Raw,
    draw_image: unsafe extern "C" fn(Raw, CgRect, Raw),
    provider_with_data: unsafe extern "C" fn(Raw) -> Raw,
    create_image: unsafe extern "C" fn(
        usize,
        usize,
        usize,
        usize,
        usize,
        Raw,
        u32,
        Raw,
        *const f64,
        bool,
        i32,
    ) -> Raw,
}

// SAFETY: function pointers and CFString constants of frameworks that stay loaded for the process's life, never
// written.
unsafe impl Send for Images {}
// SAFETY: as above.
unsafe impl Sync for Images {}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFDataCreateMutable(allocator: Raw, capacity: isize) -> Raw;
}

fn load_images() -> Result<Images, String> {
    let io = Library::open(IMAGE_IO)?;
    let cg = Library::open(CORE_GRAPHICS)?;
    // SAFETY: each type below is the function's declaration in ImageIO's and CoreGraphics' headers.
    unsafe {
        Ok(Images {
            source_with_data: io.function(c"CGImageSourceCreateWithData")?,
            source_properties: io.function(c"CGImageSourceCopyPropertiesAtIndex")?,
            source_image: io.function(c"CGImageSourceCreateImageAtIndex")?,
            destination_with_data: io.function(c"CGImageDestinationCreateWithData")?,
            destination_add: io.function(c"CGImageDestinationAddImage")?,
            destination_finalize: io.function(c"CGImageDestinationFinalize")?,
            pixel_width: io.constant(c"kCGImagePropertyPixelWidth")?,
            pixel_height: io.constant(c"kCGImagePropertyPixelHeight")?,
            color_space_with_name: cg.function(c"CGColorSpaceCreateWithName")?,
            srgb: cg.constant(c"kCGColorSpaceSRGB")?,
            bitmap_context: cg.function(c"CGBitmapContextCreate")?,
            draw_image: cg.function(c"CGContextDrawImage")?,
            provider_with_data: cg.function(c"CGDataProviderCreateWithCFData")?,
            create_image: cg.function(c"CGImageCreate")?,
        })
    }
}

fn images() -> Result<&'static Images, RpcError> {
    static IMAGES: OnceLock<Result<Images, String>> = OnceLock::new();
    IMAGES
        .get_or_init(load_images)
        .as_ref()
        .map_err(|error| RpcError::new(RpcError::SYSTEM_ERROR, error.clone()))
}

#[derive(Clone, Copy)]
struct Classes {
    pasteboard: Raw,
    item: Raw,
}

// SAFETY: classes of a framework that stays loaded for the process's life.
unsafe impl Send for Classes {}
// SAFETY: as above.
unsafe impl Sync for Classes {}

fn classes() -> Result<Classes, RpcError> {
    static CLASSES: OnceLock<Result<Classes, String>> = OnceLock::new();
    CLASSES
        .get_or_init(|| {
            Library::open(APP_KIT)?;
            let class = |name: &CStr| {
                objc::class(name).ok_or_else(|| format!("AppKit has no {}", name.to_string_lossy()))
            };
            // AppKit loads Foundation, whose pool `guarded` needs.
            class(c"NSAutoreleasePool")?;
            Ok(Classes {
                pasteboard: class(c"NSPasteboard")?,
                item: class(c"NSPasteboardItem")?,
            })
        })
        .clone()
        .map_err(|error| RpcError::new(RpcError::SYSTEM_ERROR, error))
}

fn failed(message: impl Into<String>) -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, message)
}

// Inside an autorelease pool, which a thread without a run loop drains only so.
fn guarded<T>(work: impl FnOnce() -> Result<T, RpcError>) -> Result<T, RpcError> {
    objc::autoreleasing(work)
}

fn names(array: Option<Cf>) -> Vec<String> {
    array
        .and_then(|array| array.items())
        .unwrap_or_default()
        .iter()
        .filter_map(Cf::text)
        .collect()
}

// The general pasteboard, held for the thread's life. CFString, CFData and CFArray are toll-free bridged with
// NSString, NSData and NSArray, so each goes to AppKit as it is.
pub struct AppKit {
    general: Cf,
    item: Raw,
    images: &'static Images,
    // A pasteboard of the tests' own, which the general one's privacy rules do not cover, released at the end.
    #[cfg(test)]
    unique: bool,
}

impl AppKit {
    pub fn load() -> Result<AppKit, RpcError> {
        let classes = classes()?;
        guarded(|| {
            // SAFETY: +[NSPasteboard generalPasteboard] takes nothing and returns an NSPasteboard.
            let general = unsafe { objc::object(classes.pasteboard, c"generalPasteboard") };
            AppKit::with(general)
        })
    }

    fn with(pasteboard: Option<Cf>) -> Result<AppKit, RpcError> {
        Ok(AppKit {
            general: pasteboard.ok_or_else(|| failed("AppKit gave no pasteboard"))?,
            item: classes()?.item,
            images: images()?,
            #[cfg(test)]
            unique: false,
        })
    }

    #[cfg(test)]
    fn unique() -> Result<AppKit, RpcError> {
        let classes = classes()?;
        guarded(|| {
            // SAFETY: +[NSPasteboard pasteboardWithUniqueName] takes nothing and returns a new NSPasteboard.
            let unique = unsafe { objc::object(classes.pasteboard, c"pasteboardWithUniqueName") };
            let mut board = AppKit::with(unique)?;
            board.unique = true;
            Ok(board)
        })
    }

    fn data(&self, kind: &str) -> Option<Vec<u8>> {
        let kind = cf::string(kind);
        // SAFETY: -[NSPasteboard dataForType:] takes an NSString and returns an NSData or nil.
        let data = unsafe { objc::object_with(self.general.raw(), c"dataForType:", kind.raw()) };
        data.and_then(|data| data.bytes())
    }

    fn file_paths(&self) -> Vec<PathBuf> {
        let file_url = cf::string(FILE_URL);
        // SAFETY: -[NSPasteboard pasteboardItems] returns an NSArray of NSPasteboardItem or nil.
        let items = unsafe { objc::object(self.general.raw(), c"pasteboardItems") };
        items
            .and_then(|items| items.items())
            .unwrap_or_default()
            .iter()
            .filter_map(|item| {
                // SAFETY: an NSPasteboardItem, whose -stringForType: takes an NSString and returns one or nil.
                let url =
                    unsafe { objc::object_with(item.raw(), c"stringForType:", file_url.raw()) };
                url?.file_path().map(PathBuf::from)
            })
            .collect()
    }

    fn item(&self) -> Result<Cf, RpcError> {
        // SAFETY: +[NSPasteboardItem new] returns a new item the caller owns.
        let item = unsafe { objc::owned(self.item, c"new") };
        item.ok_or_else(|| failed("AppKit made no pasteboard item"))
    }
}

// The image's size first, so that one past the limits is never decoded.
fn picture(images: &Images, encoded: &[u8]) -> Option<Picture> {
    let data = cf::data(encoded);
    // SAFETY: each call takes the CF objects made just before it, and each result comes back owned.
    unsafe {
        let source = Cf::owned((images.source_with_data)(data.raw(), std::ptr::null()))?;
        let properties = Cf::owned((images.source_properties)(
            source.raw(),
            0,
            std::ptr::null(),
        ))?;
        let width = u32::try_from(properties.get(images.pixel_width)?.integer()?).ok()?;
        let height = u32::try_from(properties.get(images.pixel_height)?.integer()?).ok()?;
        if !fits(width, height) {
            return Some(Picture::TooLarge { width, height });
        }
        let image = Cf::owned((images.source_image)(source.raw(), 0, std::ptr::null()))?;
        let space = Cf::owned((images.color_space_with_name)(images.srgb))?;
        let row = width as usize * 4;
        let mut bgra = vec![0u8; row * height as usize];
        let context = Cf::owned((images.bitmap_context)(
            bgra.as_mut_ptr().cast(),
            width as usize,
            height as usize,
            8,
            row,
            space.raw(),
            BGRA_PREMULTIPLIED,
        ))?;
        let whole = CgRect {
            x: 0.0,
            y: 0.0,
            width: f64::from(width),
            height: f64::from(height),
        };
        (images.draw_image)(context.raw(), whole, image.raw());
        drop(context);
        Some(Picture::Pixels {
            width,
            height,
            bgra,
        })
    }
}

// A PNG of the host's pixels, for a set whose PNG the host left out.
fn png(images: &Images, image: Image<'_>) -> Result<Vec<u8>, RpcError> {
    let failed = || failed("ImageIO could not make a PNG of the image");
    let pixels = cf::data(image.bgra);
    let kind = cf::string(PNG);
    // SAFETY: each call takes the CF objects made just before it, and each result comes back owned.
    unsafe {
        let provider = Cf::owned((images.provider_with_data)(pixels.raw())).ok_or_else(failed)?;
        let space = Cf::owned((images.color_space_with_name)(images.srgb)).ok_or_else(failed)?;
        let picture = Cf::owned((images.create_image)(
            image.width as usize,
            image.height as usize,
            8,
            32,
            image.width as usize * 4,
            space.raw(),
            BGRA_PREMULTIPLIED,
            provider.raw(),
            std::ptr::null(),
            false,
            0,
        ))
        .ok_or_else(failed)?;
        let output = Cf::owned(CFDataCreateMutable(std::ptr::null(), 0)).ok_or_else(failed)?;
        let destination = Cf::owned((images.destination_with_data)(
            output.raw(),
            kind.raw(),
            1,
            std::ptr::null(),
        ))
        .ok_or_else(failed)?;
        (images.destination_add)(destination.raw(), picture.raw(), std::ptr::null());
        if !(images.destination_finalize)(destination.raw()) {
            return Err(failed());
        }
        output.bytes().ok_or_else(failed)
    }
}

fn set_data(item: &Cf, data: &[u8], kind: &str) -> Result<(), RpcError> {
    let (data, kind_string) = (cf::data(data), cf::string(kind));
    // SAFETY: -[NSPasteboardItem setData:forType:] takes an NSData and an NSString and returns a BOOL.
    let set = unsafe {
        objc::flag_with_two(
            item.raw(),
            c"setData:forType:",
            data.raw(),
            kind_string.raw(),
        )
    };
    set.then_some(())
        .ok_or_else(|| failed(format!("the pasteboard took no {kind}")))
}

fn set_string(item: &Cf, string: &Cf, kind: &str) -> Result<(), RpcError> {
    let kind_string = cf::string(kind);
    // SAFETY: -[NSPasteboardItem setString:forType:] takes two NSStrings and returns a BOOL.
    let set = unsafe {
        objc::flag_with_two(
            item.raw(),
            c"setString:forType:",
            string.raw(),
            kind_string.raw(),
        )
    };
    set.then_some(())
        .ok_or_else(|| failed(format!("the pasteboard took no {kind}")))
}

impl Pasteboard for AppKit {
    // Reading the count asks the person nothing.
    fn change_count(&mut self) -> Result<i64, RpcError> {
        guarded(|| {
            // SAFETY: -[NSPasteboard changeCount] returns an NSInteger.
            let count = unsafe { objc::integer(self.general.raw(), c"changeCount") };
            Ok(count as i64)
        })
    }

    // The types tell the origin and the mark without reading data; with files, the text and image are not read.
    fn contents(&mut self) -> Result<Contents, RpcError> {
        guarded(|| {
            // SAFETY: -[NSPasteboard types] returns an NSArray of NSString or nil.
            let types = names(unsafe { objc::object(self.general.raw(), c"types") });
            let has = |kind: &str| types.iter().any(|name| name == kind);
            let origin = if has(FROM_MAC) {
                Origin::Mac
            } else if has(FROM_HOST) {
                Origin::Host
            } else {
                Origin::Guest
            };
            let files = has(FILE_URL)
                .then(|| self.file_paths())
                .filter(|paths| !paths.is_empty());
            let (text, image) = if files.is_some() {
                (None, None)
            } else {
                let text = has(TEXT).then(|| self.data(TEXT)).flatten().map(|bytes| {
                    if bytes.len() as u64 > MAX_TEXT {
                        Text::TooLarge(bytes.len() as u64)
                    } else {
                        Text::Bytes(bytes)
                    }
                });
                let encoded = [PNG, TIFF]
                    .into_iter()
                    .find(|kind| has(kind))
                    .and_then(|kind| self.data(kind));
                (
                    text,
                    encoded.and_then(|encoded| picture(self.images, &encoded)),
                )
            };
            Ok(Contents {
                origin,
                concealed: has(CONCEALED),
                text,
                image,
                files,
            })
        })
    }

    // One item holds the text, the image and the marks, and each file has an item of its own.
    fn put(&mut self, put: &Put<'_>) -> Result<i64, RpcError> {
        let png = match (put.png, put.image) {
            (Some(png), _) => Some(png.to_vec()),
            (None, Some(image)) => Some(png(self.images, image)?),
            (None, None) => None,
        };
        guarded(|| {
            // SAFETY: -[NSPasteboard prepareForNewContentsWithOptions:] takes NSPasteboardContentsOptions and returns
            // an NSInteger.
            let cleared = unsafe {
                objc::integer_with(
                    self.general.raw(),
                    c"prepareForNewContentsWithOptions:",
                    CURRENT_HOST_ONLY,
                )
            };
            if put.is_empty() {
                return Ok(cleared as i64);
            }
            let first = self.item()?;
            let mut items = vec![];
            if let Some(text) = put.text {
                let text = std::str::from_utf8(text)
                    .map_err(|_| RpcError::invalid_params("the text is not UTF-8"))?;
                set_string(&first, &cf::string(text), TEXT)?;
            }
            if let Some(png) = &png {
                set_data(&first, png, PNG)?;
            }
            let files = put.files.unwrap_or_default();
            for (index, path) in files.iter().enumerate() {
                let folder = std::fs::metadata(path).is_ok_and(|metadata| metadata.is_dir());
                let url = cf::file_url(path, folder)
                    .ok_or_else(|| RpcError::invalid_params(format!("{path:?} is no file URL")))?;
                if index == 0 {
                    set_string(&first, &url, FILE_URL)?;
                } else {
                    let item = self.item()?;
                    set_string(&item, &url, FILE_URL)?;
                    items.push(item);
                }
            }
            let origin = if put.origin == Origin::Mac {
                FROM_MAC
            } else {
                FROM_HOST
            };
            set_data(&first, &[], origin)?;
            if put.concealed {
                set_data(&first, &[], CONCEALED)?;
            }
            items.insert(0, first);
            let pointers: Vec<Raw> = items.iter().map(Cf::raw).collect();
            let array = cf::array(&pointers);
            // SAFETY: -[NSPasteboard writeObjects:] takes an NSArray of objects that conform to NSPasteboardWriting,
            // which NSPasteboardItem does, and returns a BOOL.
            let written =
                unsafe { objc::flag_with(self.general.raw(), c"writeObjects:", array.raw()) };
            if !written {
                return Err(failed("the pasteboard did not take the items"));
            }
            // SAFETY: as in change_count.
            let count = unsafe { objc::integer(self.general.raw(), c"changeCount") };
            Ok(count as i64)
        })
    }
}

#[cfg(test)]
impl Drop for AppKit {
    fn drop(&mut self) {
        if self.unique {
            // SAFETY: -[NSPasteboard releaseGlobally] takes nothing; the pasteboard is the test's own.
            unsafe { objc::perform(self.general.raw(), c"releaseGlobally") };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // A pasteboard of the test's own, never the Mac's general one.
    #[test]
    fn a_private_pasteboard_gives_back_what_the_helper_put() {
        let mut board = AppKit::unique().unwrap();
        let before = board.change_count().unwrap();
        let bgra = [[0, 0, 255, 255], [0, 255, 0, 255]].concat().repeat(2);
        let image = Image {
            width: 2,
            height: 2,
            bgra: &bgra,
        };
        let after = board
            .put(&Put {
                origin: Origin::Mac,
                concealed: true,
                text: Some("Xin chào 😀".as_bytes()),
                png: None,
                image: Some(image),
                files: None,
            })
            .unwrap();
        assert!(after > before);
        assert_eq!(board.change_count().unwrap(), after);
        let contents = board.contents().unwrap();
        assert_eq!((contents.origin, contents.concealed), (Origin::Mac, true));
        assert_eq!(
            contents.text,
            Some(Text::Bytes("Xin chào 😀".as_bytes().to_vec()))
        );
        assert_eq!(
            contents.image,
            Some(Picture::Pixels {
                width: 2,
                height: 2,
                bgra: bgra.clone()
            })
        );
        assert_eq!(contents.files, None);

        let folder = std::env::temp_dir().join(format!("osmates-appkit-{}", std::process::id()));
        std::fs::create_dir_all(folder.join("b")).unwrap();
        std::fs::write(folder.join("a.txt"), "a").unwrap();
        let files: Vec<String> = ["a.txt", "b"]
            .iter()
            .map(|name| folder.join(name).to_string_lossy().into_owned())
            .collect();
        board
            .put(&Put {
                origin: Origin::Host,
                concealed: false,
                text: None,
                png: None,
                image: None,
                files: Some(&files),
            })
            .unwrap();
        let contents = board.contents().unwrap();
        assert_eq!((contents.origin, contents.concealed), (Origin::Host, false));
        assert_eq!(
            contents.files,
            Some(files.iter().map(PathBuf::from).collect())
        );
        assert_eq!((contents.text, contents.image), (None, None));

        board
            .put(&Put {
                origin: Origin::Host,
                concealed: false,
                text: None,
                png: None,
                image: None,
                files: None,
            })
            .unwrap();
        let contents = board.contents().unwrap();
        assert_eq!(contents.origin, Origin::Guest);
        assert_eq!(
            (contents.text, contents.image, contents.files),
            (None, None, None)
        );
        let _ = std::fs::remove_dir_all(&folder);
    }

    // Loads the frameworks and classes on this Mac and touches neither its pasteboard nor its images.
    #[test]
    fn appkit_and_imageio_load() {
        classes().unwrap();
        images().unwrap();
        let missing = Library::open(IMAGE_IO)
            .unwrap()
            .symbol(c"CGImageSourceNoSuchFunction")
            .unwrap_err();
        assert_eq!(missing, "ImageIO has no CGImageSourceNoSuchFunction");
    }

    #[test]
    fn an_image_crosses_as_a_png_and_back_as_its_pixels() {
        let images = images().unwrap();
        let bgra: Vec<u8> = [
            [0, 0, 255, 255],
            [0, 255, 0, 255],
            [255, 0, 0, 255],
            [9, 9, 9, 255],
        ]
        .concat()
        .repeat(3);
        let image = Image {
            width: 4,
            height: 3,
            bgra: &bgra,
        };
        let encoded = png(images, image).unwrap();
        assert!(encoded.starts_with(&[0x89, b'P', b'N', b'G']));
        assert_eq!(
            picture(images, &encoded),
            Some(Picture::Pixels {
                width: 4,
                height: 3,
                bgra: bgra.clone()
            })
        );
        assert_eq!(picture(images, b"not an image"), None);
    }

    #[test]
    fn an_image_past_the_limits_is_measured_not_decoded() {
        let images = images().unwrap();
        let wide = vec![255u8; (crate::clipboard::MAX_SIDE as usize + 1) * 4];
        let encoded = png(
            images,
            Image {
                width: crate::clipboard::MAX_SIDE + 1,
                height: 1,
                bgra: &wide,
            },
        )
        .unwrap();
        assert_eq!(
            picture(images, &encoded),
            Some(Picture::TooLarge {
                width: crate::clipboard::MAX_SIDE + 1,
                height: 1
            })
        );
    }
}
