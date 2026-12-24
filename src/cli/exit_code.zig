//! Process exit codes shared with QC.

pub const success: u8 = 0;
pub const failure: u8 = 1;
pub const auth: u8 = 41;
pub const input: u8 = 42;
pub const config: u8 = 52;
/// What a shell reports for SIGHUP.
pub const hangup: u8 = 129;
/// Also what a shell reports for SIGINT.
pub const canceled: u8 = 130;
/// What a shell reports for SIGTERM.
pub const terminated: u8 = 143;
