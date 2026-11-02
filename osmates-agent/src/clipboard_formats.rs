// Windows' clipboard formats as bytes, apart from the system calls so that cargo test checks them on any system.

use crate::clipboard_limits::fits;

const BI_RGB: u32 = 0;
const BI_BITFIELDS: u32 = 3;
const V5_SIZE: u32 = 124;
const LCS_SRGB: u32 = u32::from_be_bytes(*b"sRGB");
const LCS_GM_IMAGES: u32 = 4;
// Red, green, blue and alpha of a 32-bit pixel stored B, G, R, A.
const MASKS: [u32; 4] = [0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0xFF00_0000];
const NAME_SURROGATE: u32 = 0x2000_0000;

#[derive(Debug, PartialEq)]
pub struct DibLayout {
    pub width: u32,
    pub height: u32,
    pub top_down: bool,
    // Where the pixels start: after the header, the masks that follow a short one, and the color table.
    pub offset: usize,
    // 32 bits a pixel with a mask for each byte, alpha among them, so the pixels are read as they are.
    pub alpha: bool,
}

#[derive(Debug, PartialEq)]
pub enum DibError {
    Malformed(&'static str),
    TooLarge { width: u32, height: u32 },
}

// A BITMAPINFOHEADER or a later header of up to BITMAPV5HEADER, checked against the length of the memory it is in.
pub fn dib_layout(dib: &[u8]) -> Result<DibLayout, DibError> {
    let malformed = DibError::Malformed;
    let size = u32_at(dib, 0).ok_or(malformed("no header"))?;
    if ![40, 52, 56, 108, 124].contains(&size) || dib.len() < size as usize {
        return Err(malformed("the header's size"));
    }
    let width = i32_at(dib, 4).unwrap_or(0);
    let height = i32_at(dib, 8).unwrap_or(0);
    let planes = u16_at(dib, 12).unwrap_or(0);
    let bits = u16_at(dib, 14).unwrap_or(0);
    let compression = u32_at(dib, 16).unwrap_or(u32::MAX);
    let colors_used = u32_at(dib, 32).unwrap_or(0);
    if width <= 0 || height == 0 || height == i32::MIN {
        return Err(malformed("a side of zero"));
    }
    let (width, top_down, height) = (width as u32, height < 0, height.unsigned_abs());
    if planes != 1 || ![1, 4, 8, 16, 24, 32].contains(&bits) {
        return Err(malformed("the bit count"));
    }
    let bitfields = match compression {
        BI_RGB => false,
        BI_BITFIELDS if bits == 16 || bits == 32 => true,
        _ => return Err(malformed("the compression")),
    };
    if !fits(width, height) {
        return Err(DibError::TooLarge { width, height });
    }
    let palette = match bits {
        1 | 4 | 8 if colors_used == 0 => 1u64 << bits,
        1 | 4 | 8 if colors_used > 1 << bits => return Err(malformed("the color table")),
        _ if colors_used > 256 => return Err(malformed("the color table")),
        _ => u64::from(colors_used),
    };
    let masks = if bitfields && size == 40 { 12 } else { 0 };
    let offset = u64::from(size) + masks + palette * 4;
    let stride = (u64::from(width) * u64::from(bits)).div_ceil(32) * 4;
    if offset + stride * u64::from(height) > dib.len() as u64 {
        return Err(malformed("the pixels run past the end"));
    }
    let header_masks = [40, 44, 48, 52].map(|at| u32_at(dib, at));
    let alpha = bits == 32 && bitfields && size >= 56 && header_masks == MASKS.map(Some);
    Ok(DibLayout {
        width,
        height,
        top_down,
        offset: offset as usize,
        alpha,
    })
}

// A color above its alpha means the alpha is not premultiplied, or is garbage: the image is then opaque, as in Chromium.
pub fn bgra_from_dib(dib: &[u8], layout: &DibLayout) -> Vec<u8> {
    let stride = layout.width as usize * 4;
    let height = layout.height as usize;
    let mut pixels = Vec::with_capacity(stride * height);
    for row in 0..height {
        let source = if layout.top_down {
            row
        } else {
            height - 1 - row
        };
        let start = layout.offset + source * stride;
        pixels.extend_from_slice(&dib[start..start + stride]);
    }
    let premultiplied = pixels
        .as_chunks::<4>()
        .0
        .iter()
        .all(|pixel| pixel[..3].iter().all(|&channel| channel <= pixel[3]));
    if !premultiplied {
        make_opaque(&mut pixels);
    }
    pixels
}

pub fn make_opaque(pixels: &mut [u8]) {
    for pixel in pixels.as_chunks_mut::<4>().0 {
        pixel[3] = 255;
    }
}

// Bottom-up after a BITMAPV5HEADER with an alpha mask, in sRGB.
pub fn dibv5_from_bgra(width: u32, height: u32, bgra: &[u8]) -> Vec<u8> {
    let stride = width as usize * 4;
    let mut dib = Vec::with_capacity(V5_SIZE as usize + bgra.len());
    dib.extend_from_slice(&V5_SIZE.to_le_bytes());
    dib.extend_from_slice(&(width as i32).to_le_bytes());
    dib.extend_from_slice(&(height as i32).to_le_bytes());
    dib.extend_from_slice(&1u16.to_le_bytes());
    dib.extend_from_slice(&32u16.to_le_bytes());
    dib.extend_from_slice(&BI_BITFIELDS.to_le_bytes());
    dib.extend_from_slice(&(bgra.len() as u32).to_le_bytes());
    // Pixels per meter, colors used and colors important: none given.
    dib.extend_from_slice(&[0; 16]);
    for mask in MASKS {
        dib.extend_from_slice(&mask.to_le_bytes());
    }
    dib.extend_from_slice(&LCS_SRGB.to_le_bytes());
    // The endpoints and gammas, which sRGB does not use.
    dib.extend_from_slice(&[0; 48]);
    dib.extend_from_slice(&LCS_GM_IMAGES.to_le_bytes());
    // The profile's offset and size, and the reserved word.
    dib.extend_from_slice(&[0; 12]);
    for row in (0..height as usize).rev() {
        dib.extend_from_slice(&bgra[row * stride..(row + 1) * stride]);
    }
    dib
}

// A DROPFILES whose paths follow it as UTF-16, each ending in a null, with one more null after the last.
pub fn dropfiles(paths: &[Vec<u16>]) -> Vec<u8> {
    let mut data = Vec::new();
    data.extend_from_slice(&20u32.to_le_bytes());
    // The drop point and fNC, which a clipboard leaves zero.
    data.extend_from_slice(&[0; 12]);
    data.extend_from_slice(&1u32.to_le_bytes());
    for unit in paths
        .iter()
        .flat_map(|path| path.iter().copied().chain([0]))
        .chain([0])
    {
        data.extend_from_slice(&unit.to_le_bytes());
    }
    data
}

// Junctions, symbolic links and mount points name another entity; the tags of Cloud Files and WOF do not.
pub fn is_name_surrogate(tag: u32) -> bool {
    tag & NAME_SURROGATE != 0
}

// The UTF-8 bytes of UTF-16 text, as String::from_utf16_lossy makes them.
pub fn utf8_size(units: impl Iterator<Item = u16>) -> u64 {
    char::decode_utf16(units)
        .map(|unit| unit.map_or(3, char::len_utf8) as u64)
        .sum()
}

// \\?\C:\... or \\?\UNC\server\share\..., in which Windows takes a path past MAX_PATH. It does not normalise them, so
// the separators become backslashes.
pub fn extended_path(path: &[u16]) -> Vec<u16> {
    let backslash = u16::from(b'\\');
    let units: Vec<u16> = path
        .iter()
        .map(|&unit| {
            if unit == u16::from(b'/') {
                backslash
            } else {
                unit
            }
        })
        .collect();
    let (prefix, rest) = if units.starts_with(&[backslash, backslash, u16::from(b'?'), backslash]) {
        ("", &units[..])
    } else if units.starts_with(&[backslash, backslash]) {
        (r"\\?\UNC", &units[1..])
    } else {
        (r"\\?\", &units[..])
    };
    prefix.encode_utf16().chain(rest.iter().copied()).collect()
}

fn u16_at(bytes: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_le_bytes(bytes.get(at..at + 2)?.try_into().ok()?))
}

fn u32_at(bytes: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

fn i32_at(bytes: &[u8], at: usize) -> Option<i32> {
    u32_at(bytes, at).map(|value| value as i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Two rows of two pixels, top row first: red and green, then blue and transparent.
    const PIXELS: [u8; 16] = [
        0, 0, 128, 128, 0, 255, 0, 255, //
        255, 0, 0, 255, 0, 0, 0, 0,
    ];

    #[test]
    fn builds_a_bottom_up_dibv5_with_alpha() {
        let dib = dibv5_from_bgra(2, 2, &PIXELS);
        let mut expected = vec![
            124, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 32, 0, 3, 0, 0, 0, 16, 0, 0, 0, //
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
            0, 0, 255, 0, 0, 255, 0, 0, 255, 0, 0, 0, 0, 0, 0, 255, //
            b'B', b'G', b'R', b's',
        ];
        expected.extend_from_slice(&[0; 48]);
        expected.extend_from_slice(&[4, 0, 0, 0]);
        expected.extend_from_slice(&[0; 12]);
        expected.extend_from_slice(&PIXELS[8..]);
        expected.extend_from_slice(&PIXELS[..8]);
        assert_eq!(dib, expected);

        let layout = dib_layout(&dib).unwrap();
        assert_eq!(
            layout,
            DibLayout {
                width: 2,
                height: 2,
                top_down: false,
                offset: 124,
                alpha: true
            }
        );
        assert_eq!(bgra_from_dib(&dib, &layout), PIXELS);
    }

    // A BITMAPINFOHEADER with its masks after it, as an older program writes, top-down.
    #[test]
    fn reads_a_dibv5_with_alpha() {
        let mut dib = dibv5_from_bgra(2, 2, &PIXELS);
        dib[8..12].copy_from_slice(&(-2i32).to_le_bytes());
        let pixels = dib.split_off(124);
        dib.extend(pixels[8..].iter().chain(&pixels[..8]));
        let layout = dib_layout(&dib).unwrap();
        assert!(layout.top_down && layout.alpha);
        assert_eq!(bgra_from_dib(&dib, &layout), PIXELS);

        let mut short = dib[..40].to_vec();
        short[0] = 40;
        short.extend_from_slice(&dib[40..52]);
        short.extend_from_slice(&dib[124..]);
        let layout = dib_layout(&short).unwrap();
        assert_eq!((layout.offset, layout.alpha), (52, false));
    }

    #[test]
    fn takes_alpha_that_is_not_premultiplied_as_opaque() {
        let mut straight = PIXELS;
        straight[2] = 200;
        let dib = dibv5_from_bgra(2, 2, &straight);
        let pixels = bgra_from_dib(&dib, &dib_layout(&dib).unwrap());
        assert!(
            pixels
                .as_chunks::<4>()
                .0
                .iter()
                .all(|pixel| pixel[3] == 255)
        );
        assert_eq!(pixels[2], 200);
    }

    #[test]
    fn refuses_malformed_dibs() {
        let dib = dibv5_from_bgra(2, 2, &PIXELS);
        let malformed = |change: &dyn Fn(&mut Vec<u8>)| {
            let mut copy = dib.clone();
            change(&mut copy);
            dib_layout(&copy)
        };
        assert!(matches!(
            malformed(&|dib| dib[0] = 100),
            Err(DibError::Malformed(_))
        ));
        assert!(matches!(
            malformed(&|dib| dib.truncate(130)),
            Err(DibError::Malformed(_))
        ));
        assert!(matches!(
            malformed(&|dib| dib[32..36].copy_from_slice(&300u32.to_le_bytes())),
            Err(DibError::Malformed(_))
        ));
        assert!(matches!(
            malformed(&|dib| dib[4..8].copy_from_slice(&0i32.to_le_bytes())),
            Err(DibError::Malformed(_))
        ));
        assert!(matches!(
            malformed(&|dib| dib[16..20].copy_from_slice(&4u32.to_le_bytes())),
            Err(DibError::Malformed(_))
        ));
        assert!(matches!(
            dib_layout(&dib[..10]),
            Err(DibError::Malformed(_))
        ));
        assert_eq!(
            malformed(&|dib| dib[4..8].copy_from_slice(&16385i32.to_le_bytes())),
            Err(DibError::TooLarge {
                width: 16385,
                height: 2
            })
        );
        assert_eq!(
            malformed(&|dib| {
                dib[4..8].copy_from_slice(&8000i32.to_le_bytes());
                dib[8..12].copy_from_slice(&8000i32.to_le_bytes());
            }),
            Err(DibError::TooLarge {
                width: 8000,
                height: 8000
            })
        );
    }

    #[test]
    fn builds_dropfiles() {
        let paths: Vec<Vec<u16>> = ["C:\\a", "C:\\ü"]
            .iter()
            .map(|path| path.encode_utf16().collect())
            .collect();
        let data = dropfiles(&paths);
        assert_eq!(
            &data[..20],
            &[20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0]
        );
        let units: Vec<u16> = data[20..]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| u16::from_le_bytes(*pair))
            .collect();
        assert_eq!(String::from_utf16(&units).unwrap(), "C:\\a\0C:\\ü\0\0");
    }

    #[test]
    fn measures_utf16_text_as_utf8() {
        let units = |text: &str| text.encode_utf16().collect::<Vec<_>>();
        assert_eq!(
            utf8_size(units("a ä 漢 😀").into_iter()),
            1 + 1 + 2 + 1 + 3 + 1 + 4
        );
        assert_eq!(utf8_size([0xD800u16, u16::from(b'a')].into_iter()), 3 + 1);
    }

    #[test]
    fn extends_paths_past_max_path() {
        let extended = |path: &str| {
            String::from_utf16(&extended_path(&path.encode_utf16().collect::<Vec<_>>())).unwrap()
        };
        assert_eq!(extended(r"C:\Users\dat/a"), r"\\?\C:\Users\dat\a");
        assert_eq!(extended(r"\\server\share\a"), r"\\?\UNC\server\share\a");
        assert_eq!(extended(r"\\?\C:\a"), r"\\?\C:\a");
    }

    #[test]
    fn treats_only_name_surrogates_as_links() {
        for tag in [0xA000_0003, 0xA000_000C] {
            assert!(is_name_surrogate(tag), "{tag:#x}");
        }
        for tag in [0x9000_001A, 0x9000_101A, 0x8000_0017] {
            assert!(!is_name_surrogate(tag), "{tag:#x}");
        }
    }
}
