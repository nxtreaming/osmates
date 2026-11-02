// The clipboard's limits, which the helper's wire and the DIB reader check against.

pub const MAX_TEXT: u64 = 16 << 20;
pub const MAX_SIDE: u32 = 16384;
// Of 32-bit pixels.
pub const MAX_PIXELS: u64 = 128 << 20;
pub const MAX_PNG: u64 = 64 << 20;
pub const MAX_STAGE: u64 = MAX_TEXT + MAX_PIXELS + MAX_PNG;

pub fn fits(width: u32, height: u32) -> bool {
    (1..=MAX_SIDE).contains(&width)
        && (1..=MAX_SIDE).contains(&height)
        && u64::from(width) * u64::from(height) * 4 <= MAX_PIXELS
}
