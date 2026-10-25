use std::io::{Read, Write};

#[cfg(unix)]
pub use super::unix::{Group, Process, spawn};
#[cfg(windows)]
pub use super::windows::{Group, Process, spawn};

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Exit {
    pub code: Option<i32>,
    pub signal: Option<i32>,
}

pub struct Spawned {
    pub process: Process,
    // The guest's id for the program, which the host names when it no longer follows it.
    pub pid: u32,
    pub group: Group,
    pub stdin: Option<Box<dyn Write + Send>>,
    pub stdout: Box<dyn Read + Send>,
    pub stderr: Box<dyn Read + Send>,
}
