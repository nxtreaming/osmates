// The parsers the fuzz crate in fuzz/ reads, the accessibility tree's walk over AT-SPI's replies, the capture
// connection's messages and grid, the input connection's events, and the DNS connection's frames and messages; the
// executable uses them under their old paths (ADR-0103 point 8, ADR-0146, ADR-0174, ADR-0175, ADR-0015).

pub mod capture_wire;
pub mod clipboard_formats;
pub mod clipboard_limits;
pub mod dns_wire;
#[cfg(any(fuzzing, test))]
pub mod fuzzing;
pub mod gitignore;
pub mod helper_wire;
pub mod host_request;
pub mod input_wire;
pub mod logon_wire;
pub mod protocol;
pub mod tree;
