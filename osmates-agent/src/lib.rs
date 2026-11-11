// The parsers the fuzz crate in fuzz/ reads, the accessibility tree's walk over AT-SPI's replies, the capture
// connection's messages and grid, and the input connection's events; the executable uses them under their old paths
// (ADR-0103 point 8, ADR-0146, ADR-0174, ADR-0175).

pub mod capture_wire;
pub mod clipboard_formats;
pub mod clipboard_limits;
#[cfg(any(fuzzing, test))]
pub mod fuzzing;
pub mod gitignore;
pub mod helper_wire;
pub mod host_request;
pub mod input_wire;
pub mod logon_wire;
pub mod protocol;
pub mod tree;
