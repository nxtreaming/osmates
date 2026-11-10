// The X server's screen for a view (ADR-0174), in `osmates-agent session capture` as the signed-in user: DAMAGE on the
// root window at NonEmpty, the damage taken with DamageSubtract and XFixesFetchRegion at a credit, and the pixels of the
// grid's rects read with ShmGetImage into one System V segment of the screen's size. xfwm4's compositor paints into the
// overlay window, an inferior of the root, so its output damages the root too. The pointer isn't in the root's pixels.

use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::time::{Duration, Instant};

use osmates_agent::capture_wire::{
    Format, Grid, Held, Pacer, PixelFormat, Rect, Source, bands, format_message, send_frame,
};
use x11rb::connection::Connection;
use x11rb::protocol::Event;
use x11rb::protocol::damage::{ConnectionExt as _, ReportLevel};
use x11rb::protocol::randr::{ConnectionExt as _, NotifyMask};
use x11rb::protocol::shm::ConnectionExt as _;
use x11rb::protocol::xfixes::ConnectionExt as _;
use x11rb::protocol::xproto::{ConnectionExt as _, ImageFormat, ImageOrder, VisualClass};
use x11rb::rust_connection::RustConnection;

use crate::capture::{Link, poll};

enum Failure {
    Held(Held),
    Io(io::Error),
}

impl From<io::Error> for Failure {
    fn from(error: io::Error) -> Failure {
        Failure::Io(error)
    }
}

fn failed<E>(_: E) -> Failure {
    Failure::Held(Held::CaptureFailed)
}

// `session capture <interval in ms>`: standard input and output are the capture connection.
pub fn serve_session(interval: &str) -> u8 {
    let Ok(milliseconds) = interval.parse::<u64>() else {
        return 64;
    };
    // SAFETY: the root agent gave this process the capture connection as its standard input, which nothing else owns.
    let file = File::from(unsafe { OwnedFd::from_raw_fd(0) });
    let mut link = Link::new(file);
    match serve(&mut link, Duration::from_millis(milliseconds)) {
        Ok(()) => 0,
        Err(Failure::Held(reason)) => match link.hold_until_closed(reason) {
            Ok(()) => 0,
            Err(_) => 1,
        },
        Err(Failure::Io(error)) => {
            eprintln!("The capture helper stopped: {error}");
            1
        }
    }
}

// One System V segment of the screen's size, removed as soon as the server attached it, so nothing outlives the
// process.
struct Segment {
    address: *mut u8,
    size: usize,
}

impl Segment {
    fn make(size: usize) -> io::Result<(Segment, i32)> {
        // SAFETY: a private segment of `size` bytes, readable and writable only by this user.
        let id = unsafe { libc::shmget(libc::IPC_PRIVATE, size, libc::IPC_CREAT | 0o600) };
        if id < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the segment made above, attached where the kernel chooses.
        let address = unsafe { libc::shmat(id, std::ptr::null(), 0) };
        if address as isize == -1 {
            let error = io::Error::last_os_error();
            // SAFETY: removes the segment made above.
            unsafe { libc::shmctl(id, libc::IPC_RMID, std::ptr::null_mut()) };
            return Err(error);
        }
        Ok((
            Segment {
                address: address.cast(),
                size,
            },
            id,
        ))
    }

    fn bytes(&self, offset: usize, count: usize) -> &[u8] {
        let end = (offset + count).min(self.size);
        // SAFETY: the attached segment is `size` bytes; the server wrote the bytes read before its reply came.
        unsafe {
            std::slice::from_raw_parts(self.address.add(offset.min(end)), end - offset.min(end))
        }
    }
}

impl Drop for Segment {
    fn drop(&mut self) {
        // SAFETY: the address shmat gave, detached once.
        unsafe { libc::shmdt(self.address.cast()) };
    }
}

struct Screen {
    connection: RustConnection,
    root: u32,
    damage: u32,
    region: u32,
    segment: Option<(Segment, u32)>,
    width: u32,
    height: u32,
}

impl Screen {
    fn open() -> Result<Screen, Failure> {
        let (connection, number) = x11rb::connect(None).map_err(failed)?;
        let setup = connection.setup();
        let screen = setup
            .roots
            .get(number)
            .ok_or(Failure::Held(Held::CaptureFailed))?;
        let bits = setup
            .pixmap_formats
            .iter()
            .find(|format| format.depth == screen.root_depth)
            .map(|format| format.bits_per_pixel);
        let visual = screen
            .allowed_depths
            .iter()
            .flat_map(|depth| depth.visuals.iter())
            .find(|visual| visual.visual_id == screen.root_visual);
        // 'BGRA' with the alpha ignored: TrueColor, 32 bits a pixel, red 0xff0000, green 0xff00, blue 0xff, LSBFirst.
        let bgra = visual.is_some_and(|visual| {
            visual.class == VisualClass::TRUE_COLOR
                && (visual.red_mask, visual.green_mask, visual.blue_mask)
                    == (0xff_0000, 0xff00, 0xff)
        }) && bits == Some(32)
            && setup.image_byte_order == ImageOrder::LSB_FIRST;
        if !bgra {
            return Err(Failure::Held(Held::UnsupportedFormat));
        }
        let root = screen.root;
        connection
            .damage_query_version(1, 1)
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        connection
            .xfixes_query_version(5, 0)
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        connection
            .shm_query_version()
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        connection
            .randr_query_version(1, 2)
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        let damage = connection.generate_id().map_err(failed)?;
        let region = connection.generate_id().map_err(failed)?;
        connection
            .damage_create(damage, root, ReportLevel::NON_EMPTY)
            .map_err(failed)?;
        connection
            .xfixes_create_region(region, &[])
            .map_err(failed)?;
        connection
            .randr_select_input(root, NotifyMask::SCREEN_CHANGE)
            .map_err(failed)?;
        let mut screen = Screen {
            connection,
            root,
            damage,
            region,
            segment: None,
            width: 0,
            height: 0,
        };
        screen.resize()?;
        Ok(screen)
    }

    // The root's size now, and a segment of that size; false when it didn't change.
    fn resize(&mut self) -> Result<bool, Failure> {
        let geometry = self
            .connection
            .get_geometry(self.root)
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        let (width, height) = (u32::from(geometry.width), u32::from(geometry.height));
        if (width, height) == (self.width, self.height) && self.segment.is_some() {
            return Ok(false);
        }
        Format::check(width, height).map_err(Failure::Held)?;
        if let Some((_, old)) = self.segment.take() {
            self.connection.shm_detach(old).map_err(failed)?;
        }
        let (segment, id) = Segment::make(PixelFormat::Bgra.bytes(width, height))?;
        let seg = self.connection.generate_id().map_err(failed)?;
        self.connection
            .shm_attach(seg, id as u32, false)
            .map_err(failed)?;
        // Once the server attached it, the segment goes when both ends detach.
        self.connection
            .get_input_focus()
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        // SAFETY: removes the segment made above, which stays while attached.
        unsafe { libc::shmctl(id, libc::IPC_RMID, std::ptr::null_mut()) };
        self.segment = Some((segment, seg));
        (self.width, self.height) = (width, height);
        Ok(true)
    }

    // Takes the damage since the last call into `grid`.
    fn take_damage(&self, grid: &mut Grid) -> Result<(), Failure> {
        self.connection
            .damage_subtract(self.damage, x11rb::NONE, self.region)
            .map_err(failed)?;
        let reply = self
            .connection
            .xfixes_fetch_region(self.region)
            .map_err(failed)?
            .reply()
            .map_err(failed)?;
        for area in reply.rectangles {
            grid.mark(
                i64::from(area.x),
                i64::from(area.y),
                i64::from(area.width),
                i64::from(area.height),
            );
        }
        Ok(())
    }

    // The rects' pixels, read into the segment one after another in one round of requests.
    fn read(&self, rects: &[Rect]) -> Result<Vec<Vec<u8>>, Failure> {
        let Some((segment, seg)) = &self.segment else {
            return Err(Failure::Held(Held::CaptureFailed));
        };
        let mut offset = 0usize;
        let mut cookies = Vec::with_capacity(rects.len());
        for rect in rects {
            let bytes = PixelFormat::Bgra.bytes(rect.width, rect.height);
            let cookie = self
                .connection
                .shm_get_image(
                    self.root,
                    rect.x as i16,
                    rect.y as i16,
                    rect.width as u16,
                    rect.height as u16,
                    !0,
                    ImageFormat::Z_PIXMAP.into(),
                    *seg,
                    offset as u32,
                )
                .map_err(failed)?;
            cookies.push((cookie, offset, bytes));
            offset += bytes;
        }
        let mut pixels = Vec::with_capacity(rects.len());
        for (cookie, offset, bytes) in cookies {
            cookie.reply().map_err(failed)?;
            pixels.push(segment.bytes(offset, bytes).to_vec());
        }
        Ok(pixels)
    }
}

fn serve(link: &mut Link, interval: Duration) -> Result<(), Failure> {
    let mut screen = Screen::open()?;
    let mut pacer = Pacer::new(interval);
    'format: loop {
        link.send(&format_message(&Format {
            width: screen.width,
            height: screen.height,
            mode_width: screen.width,
            mode_height: screen.height,
            pixels: PixelFormat::Bgra,
            source: Source::X11,
        }))?;
        let mut grid = Grid::new(screen.width, screen.height);
        let mut damaged = true;
        pacer.need_full();
        loop {
            let mut resized = false;
            while let Some(event) = screen.connection.poll_for_event().map_err(failed)? {
                match event {
                    Event::DamageNotify(_) => damaged = true,
                    Event::RandrScreenChangeNotify(_) => resized = true,
                    _ => {}
                }
            }
            if resized && screen.resize()? {
                continue 'format;
            }
            screen.connection.flush().map_err(failed)?;
            let now = Instant::now();
            let ready = damaged || pacer.wants_full();
            let wait = pacer.wait(now).filter(|_| ready);
            if wait != Some(Duration::ZERO) {
                let x = screen.connection.stream().as_raw_fd();
                let readable = poll(&[link.raw_fd(), x], wait)?;
                if readable[0] {
                    match link.read()? {
                        Some(message) if pacer.take(message) => {}
                        Some(_) => {
                            return Err(io::Error::other(
                                "the worker gave more credits than it may",
                            )
                            .into());
                        }
                        None => return Ok(()),
                    }
                }
                continue;
            }
            let (full, token) = pacer.begin();
            screen.take_damage(&mut grid)?;
            damaged = false;
            let rects = if full {
                bands(screen.width, screen.height, PixelFormat::Bgra)
            } else if grid.is_empty() {
                continue;
            } else {
                grid.rects()
            };
            let pixels = screen.read(&rects)?;
            let sequence = pacer.sent(full, now);
            let mut parts = pixels.into_iter();
            send_frame(
                link.writer(),
                &rects,
                |_| parts.next().unwrap_or_default(),
                sequence,
                full,
                token,
            )?;
            grid.clear();
        }
    }
}
