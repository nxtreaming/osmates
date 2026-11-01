// The session helper, in the user's session: in Windows, since no handle can be inherited across sessions (ADR-0041,
// ADR-0045); in macOS, the LaunchAgent that AX allows (ADR-0081).

pub mod wire;

#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(target_os = "macos")]
pub use macos::{Resident, listen, report_locale, report_trust, serve_session};

#[cfg(any(windows, test))]
mod windows;
#[cfg(windows)]
pub use windows::{Helper, Resident, StartRequest, serve, serve_resident};
