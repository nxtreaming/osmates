// A text console's screen for a view: /dev/fb0, the DRM driver's fbdev emulation of the virtio GPU, read by the root
// agent at the visible mode the console keeps, even after the display took another size (ADR-0174). No damage events
// exist, so at a credit it compares the mapping row by row with its copy of the last frame sent and marks what changed.

use osmates_agent::capture_wire::{CELL, Grid};

const BYTES_PER_PIXEL: usize = 4;

// The copy of what was sent, which the next compare reads against.
pub struct Scanner {
    width: u32,
    height: u32,
    copy: Vec<u8>,
}

impl Scanner {
    pub fn new(width: u32, height: u32) -> Scanner {
        Scanner {
            width,
            height,
            copy: vec![0; width as usize * height as usize * BYTES_PER_PIXEL],
        }
    }

    // Each cell of each row that differs from the copy is taken into it and marked; `screen` holds the visible rows,
    // `stride` bytes apart.
    pub fn scan(&mut self, screen: &[u8], stride: usize, grid: &mut Grid) {
        let row = self.width as usize * BYTES_PER_PIXEL;
        let cell = CELL as usize * BYTES_PER_PIXEL;
        for y in 0..self.height as usize {
            let visible = &screen[y * stride..y * stride + row];
            let copied = &mut self.copy[y * row..(y + 1) * row];
            if visible == copied {
                continue;
            }
            for (column, (seen, kept)) in visible
                .chunks(cell)
                .zip(copied.chunks_mut(cell))
                .enumerate()
            {
                if seen != kept {
                    kept.copy_from_slice(seen);
                    grid.mark_cell(column as u32, (y / CELL as usize) as u32);
                }
            }
        }
    }

    pub fn image(&self) -> &[u8] {
        &self.copy
    }

    #[cfg(target_os = "linux")]
    pub fn stride(&self) -> usize {
        self.width as usize * BYTES_PER_PIXEL
    }
}

// The fbdev mode as FBIOGET_VSCREENINFO and FBIOGET_FSCREENINFO give it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mode {
    pub width: u32,
    pub height: u32,
    pub x_offset: u32,
    pub y_offset: u32,
    pub line_length: u32,
    pub bits_per_pixel: u32,
    // Offset and length of red, green and blue.
    pub red: (u32, u32),
    pub green: (u32, u32),
    pub blue: (u32, u32),
    pub memory: u32,
}

impl Mode {
    // 32 bits with red at 16, green at 8 and blue at 0 is 'BGRA'; anything else is a format a view can't take.
    pub fn is_bgra(&self) -> bool {
        self.bits_per_pixel == 32
            && self.red == (16, 8)
            && self.green == (8, 8)
            && self.blue == (0, 8)
    }

    // Where the visible area starts in the mapping, when it lies wholly inside it.
    pub fn visible_start(&self) -> Option<usize> {
        let start = self.y_offset as usize * self.line_length as usize
            + self.x_offset as usize * BYTES_PER_PIXEL;
        let last = start + (self.height as usize).checked_sub(1)? * self.line_length as usize;
        let end = last + self.width as usize * BYTES_PER_PIXEL;
        (self.line_length as usize >= self.width as usize * BYTES_PER_PIXEL
            && end <= self.memory as usize)
            .then_some(start)
    }
}

#[cfg(target_os = "linux")]
pub use platform::{serve, serve_standard_input};

#[cfg(target_os = "linux")]
mod platform {
    use std::fs::File;
    use std::io;
    use std::os::fd::AsRawFd;
    use std::time::{Duration, Instant};

    use osmates_agent::capture_wire::{
        Format, Grid, Held, Pacer, PixelFormat, Rect, Source, bands, bgra_pixels, format_message,
        send_frame,
    };

    use super::{Mode, Scanner};
    use crate::capture::Link;

    const FBIOGET_VSCREENINFO: libc::c_ulong = 0x4600;
    const FBIOGET_FSCREENINFO: libc::c_ulong = 0x4602;
    // How often the mode is read again while no credit is out.
    const MODE_CHECK: Duration = Duration::from_secs(1);

    #[repr(C)]
    #[derive(Default)]
    struct Bitfield {
        offset: u32,
        length: u32,
        msb_right: u32,
    }

    #[repr(C)]
    #[derive(Default)]
    struct VarScreenInfo {
        xres: u32,
        yres: u32,
        xres_virtual: u32,
        yres_virtual: u32,
        xoffset: u32,
        yoffset: u32,
        bits_per_pixel: u32,
        grayscale: u32,
        red: Bitfield,
        green: Bitfield,
        blue: Bitfield,
        transp: Bitfield,
        nonstd: u32,
        activate: u32,
        height: u32,
        width: u32,
        accel_flags: u32,
        timing: [u32; 7],
        sync: u32,
        vmode: u32,
        rotate: u32,
        colorspace: u32,
        reserved: [u32; 4],
    }

    #[repr(C)]
    #[derive(Default)]
    struct FixScreenInfo {
        id: [u8; 16],
        smem_start: libc::c_ulong,
        smem_len: u32,
        kind: u32,
        type_aux: u32,
        visual: u32,
        xpanstep: u16,
        ypanstep: u16,
        ywrapstep: u16,
        line_length: u32,
        mmio_start: libc::c_ulong,
        mmio_len: u32,
        accel: u32,
        capabilities: u16,
        reserved: [u16; 2],
    }

    struct Framebuffer {
        file: File,
        mode: Mode,
        mapping: *const u8,
        length: usize,
    }

    impl Framebuffer {
        fn open() -> io::Result<Framebuffer> {
            let file = File::open("/dev/fb0")?;
            let mode = read_mode(&file)?;
            let length = mode.memory as usize;
            // SAFETY: a read-only shared mapping of the framebuffer's memory, of the length the driver reports.
            let mapping = unsafe {
                libc::mmap(
                    std::ptr::null_mut(),
                    length,
                    libc::PROT_READ,
                    libc::MAP_SHARED,
                    file.as_raw_fd(),
                    0,
                )
            };
            if mapping == libc::MAP_FAILED {
                return Err(io::Error::last_os_error());
            }
            Ok(Framebuffer {
                file,
                mode,
                mapping: mapping.cast(),
                length,
            })
        }

        fn memory(&self) -> &[u8] {
            // SAFETY: the mapping lives as long as self and is `length` bytes; the guest's console writes it meanwhile,
            // which only changes the bytes read.
            unsafe { std::slice::from_raw_parts(self.mapping, self.length) }
        }
    }

    impl Drop for Framebuffer {
        fn drop(&mut self) {
            // SAFETY: the mapping made in `open`, unmapped once.
            unsafe { libc::munmap(self.mapping as *mut libc::c_void, self.length) };
        }
    }

    fn read_mode(file: &File) -> io::Result<Mode> {
        let mut variable = VarScreenInfo::default();
        let mut fixed = FixScreenInfo::default();
        // SAFETY: each ioctl fills a structure of the layout the kernel's fb.h gives it.
        let read = unsafe {
            libc::ioctl(file.as_raw_fd(), FBIOGET_VSCREENINFO as _, &mut variable) == 0
                && libc::ioctl(file.as_raw_fd(), FBIOGET_FSCREENINFO as _, &mut fixed) == 0
        };
        if !read {
            return Err(io::Error::last_os_error());
        }
        Ok(Mode {
            width: variable.xres,
            height: variable.yres,
            x_offset: variable.xoffset,
            y_offset: variable.yoffset,
            line_length: fixed.line_length,
            bits_per_pixel: variable.bits_per_pixel,
            red: (variable.red.offset, variable.red.length),
            green: (variable.green.offset, variable.green.length),
            blue: (variable.blue.offset, variable.blue.length),
            memory: fixed.smem_len,
        })
    }

    fn checked(mode: &Mode) -> Result<usize, Held> {
        if !mode.is_bgra() {
            return Err(Held::UnsupportedFormat);
        }
        Format::check(mode.width, mode.height)?;
        mode.visible_start().ok_or(Held::UnsupportedFormat)
    }

    // `capture console <interval in ms>`: standard input and output carry the capture messages.
    pub fn serve_standard_input(interval: &str) -> u8 {
        use std::os::fd::{FromRawFd, OwnedFd};
        let Ok(milliseconds) = interval.parse::<u64>() else {
            return 64;
        };
        // SAFETY: the caller gave this process a socket as its standard input, which nothing else owns.
        let file = File::from(unsafe { OwnedFd::from_raw_fd(0) });
        match serve(&mut Link::new(file), Duration::from_millis(milliseconds)) {
            Ok(()) => 0,
            Err(error) => {
                eprintln!("The console capture stopped: {error}");
                1
            }
        }
    }

    // Serves the connection until it ends, the mode can't be sent, or the framebuffer goes.
    pub fn serve(link: &mut Link, interval: Duration) -> io::Result<()> {
        let mut framebuffer = match Framebuffer::open() {
            Ok(framebuffer) => framebuffer,
            Err(_) => return link.hold_until_closed(Held::NoDisplay),
        };
        let mut pacer = Pacer::new(interval);
        'mode: loop {
            let start = match checked(&framebuffer.mode) {
                Ok(start) => start,
                Err(reason) => return link.hold_until_closed(reason),
            };
            let mode = framebuffer.mode;
            link.send(&format_message(&Format {
                width: mode.width,
                height: mode.height,
                mode_width: mode.width,
                mode_height: mode.height,
                pixels: PixelFormat::Bgra,
                source: Source::Console,
            }))?;
            let mut scanner = Scanner::new(mode.width, mode.height);
            let mut grid = Grid::new(mode.width, mode.height);
            pacer.need_full();
            let mut checked_at = Instant::now();
            loop {
                let now = Instant::now();
                let wait = pacer.wait(now).unwrap_or(MODE_CHECK);
                if link.readable(Some(wait))? {
                    match link.read()? {
                        Some(message) if pacer.take(message) => continue,
                        Some(_) => {
                            return Err(io::Error::other(
                                "the worker gave more credits than it may",
                            ));
                        }
                        None => return Ok(()),
                    }
                }
                let now = Instant::now();
                if now.duration_since(checked_at) >= interval.min(MODE_CHECK) {
                    checked_at = now;
                    if read_mode(&framebuffer.file)? != mode {
                        framebuffer = Framebuffer::open()?;
                        continue 'mode;
                    }
                }
                if pacer.wait(now) != Some(Duration::ZERO) {
                    continue;
                }
                let (full, token) = pacer.begin();
                scanner.scan(
                    &framebuffer.memory()[start..],
                    mode.line_length as usize,
                    &mut grid,
                );
                let rects: Vec<Rect> = if full {
                    bands(mode.width, mode.height, PixelFormat::Bgra)
                } else if grid.is_empty() {
                    continue;
                } else {
                    grid.rects()
                };
                let sequence = pacer.sent(full, now);
                let (image, stride) = (scanner.image(), scanner.stride());
                send_frame(
                    link.writer(),
                    &rects,
                    |rect| bgra_pixels(image, stride, rect),
                    sequence,
                    full,
                    token,
                )?;
                grid.clear();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_compare_marks_only_the_cells_that_changed_and_takes_them() {
        let (width, height) = (96, 64);
        let stride = width * 4 + 16;
        let mut screen = vec![0u8; stride * height];
        let mut scanner = Scanner::new(width as u32, height as u32);
        let mut grid = Grid::new(width as u32, height as u32);
        scanner.scan(&screen, stride, &mut grid);
        assert!(grid.is_empty());
        screen[33 * stride + 70 * 4] = 9;
        scanner.scan(&screen, stride, &mut grid);
        let rects = grid.rects();
        assert_eq!(rects.len(), 1);
        assert_eq!((rects[0].x, rects[0].y), (64, 32));
        assert_eq!(scanner.image()[33 * width * 4 + 70 * 4], 9);
        grid.clear();
        scanner.scan(&screen, stride, &mut grid);
        assert!(grid.is_empty(), "the copy holds what was taken");
    }

    #[test]
    fn only_32_bit_bgra_inside_the_mapping_is_taken() {
        let mode = Mode {
            width: 1024,
            height: 768,
            x_offset: 0,
            y_offset: 768,
            line_length: 4096,
            bits_per_pixel: 32,
            red: (16, 8),
            green: (8, 8),
            blue: (0, 8),
            memory: 4096 * 768 * 2,
        };
        assert!(mode.is_bgra());
        assert_eq!(mode.visible_start(), Some(4096 * 768));
        assert_eq!(
            Mode {
                y_offset: 769,
                ..mode
            }
            .visible_start(),
            None
        );
        assert!(
            !Mode {
                red: (0, 8),
                blue: (16, 8),
                ..mode
            }
            .is_bgra()
        );
        assert!(
            !Mode {
                bits_per_pixel: 16,
                ..mode
            }
            .is_bgra()
        );
    }
}
