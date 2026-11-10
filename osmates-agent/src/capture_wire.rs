// The capture connection's messages and the one rule every screen source sends its changes by (ADR-0174): a type byte,
// a 4-byte big-endian length, the fields. Changes mark cells of a 32-pixel grid; a frame goes as runs of dirty cells per
// grid row while there are at most 512, else one span per grid row, and a full frame as bands of whole rows of at most
// 4 MiB. The host's CaptureMessage and CaptureStream read them and close the connection on anything else.

use std::io::{self, Read, Write};
use std::time::{Duration, Instant};

pub const CELL: u32 = 32;
pub const MAX_RUNS: usize = 512;
pub const MAX_BAND: usize = 4 << 20;
pub const MAX_PIXELS: u64 = 16_777_216;
pub const SIDES: std::ops::RangeInclusive<u32> = 64..=8192;
// The rect header and 4 MiB of pixels.
pub const MAX_PAYLOAD: usize = 8 + MAX_BAND;

const FORMAT: u8 = 0x01;
const RECT: u8 = 0x02;
const END: u8 = 0x03;
const HELD: u8 = 0x04;
const WANT: u8 = 0x41;
const FULL: u8 = 0x42;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PixelFormat {
    // 4 bytes a pixel, blue first.
    Bgra,
    // 4:2:0, the Y rows then the interleaved CbCr rows.
    Yuv420v,
}

impl PixelFormat {
    pub fn four_cc(self) -> u32 {
        match self {
            PixelFormat::Bgra => u32::from_be_bytes(*b"BGRA"),
            PixelFormat::Yuv420v => u32::from_be_bytes(*b"420v"),
        }
    }

    pub fn named(name: &str) -> Option<PixelFormat> {
        match name {
            "BGRA" => Some(PixelFormat::Bgra),
            "420v" => Some(PixelFormat::Yuv420v),
            _ => None,
        }
    }

    pub fn bytes(self, width: u32, height: u32) -> usize {
        let pixels = width as usize * height as usize;
        match self {
            PixelFormat::Bgra => pixels * 4,
            PixelFormat::Yuv420v => pixels * 3 / 2,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    X11 = 1,
    Wayland = 2,
    MacOS = 3,
    Console = 4,
}

// The reasons a source says in `held`, the same codes as the host's RemoteViewReason.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Held {
    DisplayAsleep = 1,
    CaptureSuspended = 2,
    ScreenRecordingNotAllowed = 3,
    ScreenRecordingToConfirm = 4,
    LoginWindow = 5,
    Locked = 6,
    LoginScreen = 7,
    NobodySignedIn = 8,
    SessionInactive = 9,
    NoPortal = 10,
    PortalTooOld = 11,
    NoPipeWire = 12,
    Consent = 13,
    ConsentRefused = 14,
    InstallingHelper = 15,
    HelperInstallFailed = 16,
    UnsupportedFormat = 17,
    DisplayTooLarge = 18,
    CaptureFailed = 19,
    NoDisplay = 20,
    WaylandUnsupported = 21,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Format {
    pub width: u32,
    pub height: u32,
    pub mode_width: u32,
    pub mode_height: u32,
    pub pixels: PixelFormat,
    pub source: Source,
}

impl Format {
    // A mode the host takes as sent: each side 64 to 8192 and at most the canvas cap.
    pub fn check(width: u32, height: u32) -> Result<(), Held> {
        if !SIDES.contains(&width) || !SIDES.contains(&height) {
            return Err(Held::UnsupportedFormat);
        }
        if u64::from(width) * u64::from(height) > MAX_PIXELS {
            return Err(Held::DisplayTooLarge);
        }
        Ok(())
    }

    pub fn bytes(&self) -> usize {
        self.pixels.bytes(self.width, self.height)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl Rect {
    pub fn full(width: u32, height: u32) -> Rect {
        Rect {
            x: 0,
            y: 0,
            width,
            height,
        }
    }
}

// What the worker says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FromWorker {
    Want(u8),
    Full(u64),
}

fn header(kind: u8, length: usize) -> [u8; 5] {
    let length = (length as u32).to_be_bytes();
    [kind, length[0], length[1], length[2], length[3]]
}

pub fn format_message(format: &Format) -> Vec<u8> {
    let mut message = header(FORMAT, 13).to_vec();
    for side in [
        format.width,
        format.height,
        format.mode_width,
        format.mode_height,
    ] {
        message.extend_from_slice(&(side as u16).to_be_bytes());
    }
    message.extend_from_slice(&format.pixels.four_cc().to_be_bytes());
    message.push(format.source as u8);
    message
}

pub fn rect_header(rect: Rect, bytes: usize) -> [u8; 13] {
    let mut message = [0u8; 13];
    message[..5].copy_from_slice(&header(RECT, 8 + bytes));
    for (index, value) in [rect.x, rect.y, rect.width, rect.height].iter().enumerate() {
        message[5 + index * 2..7 + index * 2].copy_from_slice(&(*value as u16).to_be_bytes());
    }
    message
}

pub fn end_message(sequence: u64, full: bool, token: u64) -> Vec<u8> {
    let mut message = header(END, 17).to_vec();
    message.extend_from_slice(&sequence.to_be_bytes());
    message.push(u8::from(full));
    message.extend_from_slice(&token.to_be_bytes());
    message
}

pub fn held_message(reason: Held) -> Vec<u8> {
    let mut message = header(HELD, 1).to_vec();
    message.push(reason as u8);
    message
}

// One message of the worker's, or the end of the connection; anything else breaks the connection.
pub fn read_from_worker(reader: &mut impl Read) -> io::Result<Option<FromWorker>> {
    let mut head = [0u8; 5];
    match reader.read(&mut head[..1]) {
        Ok(0) => return Ok(None),
        Ok(_) => {}
        Err(error) => return Err(error),
    }
    reader.read_exact(&mut head[1..])?;
    let length = u32::from_be_bytes([head[1], head[2], head[3], head[4]]) as usize;
    let invalid = |what: &str| io::Error::new(io::ErrorKind::InvalidData, what.to_string());
    match (head[0], length) {
        (WANT, 1) => {
            let mut credits = [0u8; 1];
            reader.read_exact(&mut credits)?;
            match credits[0] {
                1 | 2 => Ok(Some(FromWorker::Want(credits[0]))),
                _ => Err(invalid("a want of other than 1 or 2 credits")),
            }
        }
        (FULL, 8) => {
            let mut token = [0u8; 8];
            reader.read_exact(&mut token)?;
            match u64::from_be_bytes(token) {
                0 => Err(invalid("a full request with token 0")),
                token => Ok(Some(FromWorker::Full(token))),
            }
        }
        _ => Err(invalid("a message the capture connection doesn't take")),
    }
}

// The pending changes of a source: a bit per 32-pixel cell of its image, at most 256 x 256 cells.
#[derive(Debug, Clone, PartialEq)]
pub struct Grid {
    width: u32,
    height: u32,
    columns: u32,
    rows: u32,
    cells: Vec<bool>,
}

impl Grid {
    pub fn new(width: u32, height: u32) -> Grid {
        let columns = width.div_ceil(CELL);
        let rows = height.div_ceil(CELL);
        Grid {
            width,
            height,
            columns,
            rows,
            cells: vec![false; (columns * rows) as usize],
        }
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn is_empty(&self) -> bool {
        !self.cells.contains(&true)
    }

    pub fn mark_all(&mut self) {
        self.cells.fill(true);
    }

    pub fn clear(&mut self) {
        self.cells.fill(false);
    }

    pub fn mark_cell(&mut self, column: u32, row: u32) {
        if column < self.columns && row < self.rows {
            self.cells[(row * self.columns + column) as usize] = true;
        }
    }

    // A changed area in the image's pixels, clipped to it.
    pub fn mark(&mut self, x: i64, y: i64, width: i64, height: i64) {
        let (left, top) = (x.max(0), y.max(0));
        let right = (x + width).min(i64::from(self.width));
        let bottom = (y + height).min(i64::from(self.height));
        if right <= left || bottom <= top {
            return;
        }
        let cell = i64::from(CELL);
        for row in (top / cell)..=((bottom - 1) / cell) {
            for column in (left / cell)..=((right - 1) / cell) {
                self.mark_cell(column as u32, row as u32);
            }
        }
    }

    fn dirty(&self, column: u32, row: u32) -> bool {
        self.cells[(row * self.columns + column) as usize]
    }

    // Runs of dirty cells per grid row while there are at most 512; past that, one span from the first to the last
    // dirty cell of each grid row. Either way no frame passes 512 rects of at most 8192 x 32 pixels.
    pub fn rects(&self) -> Vec<Rect> {
        let mut runs = Vec::new();
        for row in 0..self.rows {
            let mut column = 0;
            while column < self.columns {
                if !self.dirty(column, row) {
                    column += 1;
                    continue;
                }
                let start = column;
                while column < self.columns && self.dirty(column, row) {
                    column += 1;
                }
                runs.push(self.cell_rect(start, column - 1, row));
            }
        }
        if runs.len() <= MAX_RUNS {
            return runs;
        }
        (0..self.rows)
            .filter_map(|row| {
                let first = (0..self.columns).find(|&column| self.dirty(column, row))?;
                let last = (0..self.columns)
                    .rev()
                    .find(|&column| self.dirty(column, row))?;
                Some(self.cell_rect(first, last, row))
            })
            .collect()
    }

    fn cell_rect(&self, first: u32, last: u32, row: u32) -> Rect {
        let x = first * CELL;
        let y = row * CELL;
        Rect {
            x,
            y,
            width: ((last + 1) * CELL).min(self.width) - x,
            height: ((row + 1) * CELL).min(self.height) - y,
        }
    }
}

// A full frame as bands of whole rows of at most 4 MiB each, an even number of rows for 4:2:0.
pub fn bands(width: u32, height: u32, pixels: PixelFormat) -> Vec<Rect> {
    let row = pixels.bytes(width, 2) / 2;
    let mut per_band = (MAX_BAND / row.max(1)).max(1) as u32;
    if pixels == PixelFormat::Yuv420v {
        per_band = (per_band & !1).max(2);
    }
    (0..height)
        .step_by(per_band as usize)
        .map(|y| Rect {
            x: 0,
            y,
            width,
            height: per_band.min(height - y),
        })
        .collect()
}

// A rect's pixels out of an image of `stride` bytes a row, 'BGRA' rows packed.
pub fn bgra_pixels(image: &[u8], stride: usize, rect: Rect) -> Vec<u8> {
    let row = rect.width as usize * 4;
    let mut pixels = Vec::with_capacity(row * rect.height as usize);
    for y in rect.y..rect.y + rect.height {
        let start = y as usize * stride + rect.x as usize * 4;
        pixels.extend_from_slice(&image[start..start + row]);
    }
    pixels
}

// Credits, full requests and the interval: what lets a source send its next frame, and what that frame says.
#[derive(Debug)]
pub struct Pacer {
    interval: Duration,
    credits: u8,
    // The newest full request read, and whether a frame answered it yet.
    newest_full: u64,
    full_pending: bool,
    sequence: u64,
    last_sent: Option<Instant>,
}

impl Pacer {
    pub fn new(interval: Duration) -> Pacer {
        Pacer {
            interval,
            credits: 0,
            newest_full: 0,
            full_pending: false,
            sequence: 0,
            last_sent: None,
        }
    }

    // False when the worker gives more than 2 credits out at once.
    pub fn take(&mut self, message: FromWorker) -> bool {
        match message {
            FromWorker::Want(count) => {
                self.credits += count;
                self.credits <= 2
            }
            FromWorker::Full(token) if token > self.newest_full => {
                self.newest_full = token;
                self.full_pending = true;
                true
            }
            FromWorker::Full(_) => false,
        }
    }

    pub fn has_credit(&self) -> bool {
        self.credits > 0
    }

    pub fn credits(&self) -> u8 {
        self.credits
    }

    pub fn newest_full(&self) -> u64 {
        self.newest_full
    }

    pub fn wants_full(&self) -> bool {
        self.full_pending
    }

    // Leaving held, or a new format: the next frame is full.
    pub fn need_full(&mut self) {
        self.full_pending = true;
    }

    // How long until the interval allows the next frame, if a credit is out.
    pub fn wait(&self, now: Instant) -> Option<Duration> {
        if !self.has_credit() {
            return None;
        }
        Some(
            self.last_sent
                .map(|sent| (sent + self.interval).saturating_duration_since(now))
                .unwrap_or(Duration::ZERO),
        )
    }

    // The frame about to be read: whether it is full and the token it names, read before the image is.
    pub fn begin(&self) -> (bool, u64) {
        (self.full_pending, self.newest_full)
    }

    pub fn sent(&mut self, full: bool, now: Instant) -> u64 {
        self.credits -= 1;
        if full {
            self.full_pending = false;
        }
        self.sequence += 1;
        self.last_sent = Some(now);
        self.sequence
    }
}

// Sends a frame: its rects with their pixels, then its end.
pub fn send_frame(
    writer: &mut impl Write,
    rects: &[Rect],
    mut pixels: impl FnMut(Rect) -> Vec<u8>,
    sequence: u64,
    full: bool,
    token: u64,
) -> io::Result<()> {
    for &rect in rects {
        let bytes = pixels(rect);
        writer.write_all(&rect_header(rect, bytes.len()))?;
        writer.write_all(&bytes)?;
    }
    writer.write_all(&end_message(sequence, full, token))?;
    writer.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn changes_go_as_runs_of_cells_clipped_to_the_image() {
        let mut grid = Grid::new(100, 70);
        grid.mark(0, 0, 1, 1);
        grid.mark(40, 0, 50, 1);
        grid.mark(95, 65, 10, 10);
        assert_eq!(
            grid.rects(),
            vec![
                Rect {
                    x: 0,
                    y: 0,
                    width: 96,
                    height: 32
                },
                Rect {
                    x: 64,
                    y: 64,
                    width: 36,
                    height: 6
                },
            ]
        );
    }

    // Checkerboard damage at 1920 x 1200 is 1140 runs, so it goes as 38 spans.
    #[test]
    fn past_512_runs_each_grid_row_goes_as_one_span() {
        let mut grid = Grid::new(1920, 1200);
        for row in 0..38 {
            for column in (row % 2..60).step_by(2) {
                grid.mark_cell(column, row);
            }
        }
        let rects = grid.rects();
        assert_eq!(rects.len(), 38);
        assert!(
            rects
                .iter()
                .all(|rect| rect.height <= 32 && rect.width <= 1920)
        );
    }

    #[test]
    fn a_full_frame_goes_in_bands_of_at_most_4_mib() {
        let bands = bands(5120, 3200, PixelFormat::Bgra);
        assert_eq!(bands.len(), 16);
        assert!(
            bands
                .iter()
                .all(|band| band.width as usize * band.height as usize * 4 <= MAX_BAND)
        );
        assert_eq!(bands.iter().map(|band| band.height).sum::<u32>(), 3200);
        let yuv = super::bands(2880, 1800, PixelFormat::Yuv420v);
        assert!(
            yuv.iter()
                .all(|band| band.height % 2 == 0 && band.y % 2 == 0)
        );
        assert_eq!(yuv.iter().map(|band| band.height).sum::<u32>(), 1800);
    }

    #[test]
    fn a_frame_names_the_newest_full_request_read_before_its_image() {
        let mut pacer = Pacer::new(Duration::from_millis(33));
        let now = Instant::now();
        assert_eq!(pacer.wait(now), None);
        assert!(pacer.take(FromWorker::Full(1)));
        assert!(pacer.take(FromWorker::Want(2)));
        assert!(!Pacer::new(Duration::ZERO).take(FromWorker::Full(0)));
        assert_eq!(pacer.begin(), (true, 1));
        assert_eq!(pacer.sent(true, now), 1);
        assert_eq!(pacer.begin(), (false, 1));
        assert_eq!(pacer.wait(now), Some(Duration::from_millis(33)));
        assert_eq!(pacer.sent(false, now), 2);
        assert!(!pacer.has_credit());
        assert_eq!((pacer.credits(), pacer.newest_full()), (0, 1));
        assert!(!pacer.take(FromWorker::Full(1)), "a token never goes back");
        let mut greedy = Pacer::new(Duration::ZERO);
        assert!(greedy.take(FromWorker::Want(2)));
        assert!(!greedy.take(FromWorker::Want(1)));
    }

    #[test]
    fn worker_messages_are_strict() {
        let read = |bytes: &[u8]| read_from_worker(&mut &bytes[..]);
        assert_eq!(
            read(&[0x41, 0, 0, 0, 1, 2]).unwrap(),
            Some(FromWorker::Want(2))
        );
        assert_eq!(
            read(&[0x42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 7]).unwrap(),
            Some(FromWorker::Full(7))
        );
        assert_eq!(read(&[]).unwrap(), None);
        assert!(read(&[0x41, 0, 0, 0, 1, 3]).is_err());
        assert!(read(&[0x41, 0, 0, 0, 2, 1, 1]).is_err());
        assert!(read(&[0x42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0]).is_err());
        assert!(read(&[0x01, 0, 0, 0, 0]).is_err());
    }

    #[test]
    fn messages_are_laid_out_as_the_host_reads_them() {
        let format = Format {
            width: 1280,
            height: 800,
            mode_width: 1280,
            mode_height: 800,
            pixels: PixelFormat::Bgra,
            source: Source::Console,
        };
        assert_eq!(
            format_message(&format),
            [
                1, 0, 0, 0, 13, 5, 0, 3, 32, 5, 0, 3, 32, b'B', b'G', b'R', b'A', 4
            ]
        );
        let rect = Rect {
            x: 32,
            y: 64,
            width: 2,
            height: 1,
        };
        assert_eq!(
            rect_header(rect, 8),
            [2, 0, 0, 0, 16, 0, 32, 0, 64, 0, 2, 0, 1]
        );
        assert_eq!(held_message(Held::Locked), [4, 0, 0, 0, 1, 6]);
        assert_eq!(end_message(3, true, 1)[..6], [3, 0, 0, 0, 17, 0]);
        assert_eq!(Format::check(8192, 8192), Err(Held::DisplayTooLarge));
        assert_eq!(Format::check(63, 800), Err(Held::UnsupportedFormat));
        assert_eq!(Format::check(5120, 3200), Ok(()));
    }

    #[test]
    fn a_rects_pixels_come_from_its_rows() {
        let stride = 8 * 4;
        let image: Vec<u8> = (0..stride * 4).map(|byte| byte as u8).collect();
        let pixels = bgra_pixels(
            &image,
            stride,
            Rect {
                x: 1,
                y: 2,
                width: 2,
                height: 2,
            },
        );
        assert_eq!(pixels.len(), 16);
        assert_eq!(pixels[0], (2 * stride + 4) as u8);
        assert_eq!(pixels[8], (3 * stride + 4) as u8);
    }
}
