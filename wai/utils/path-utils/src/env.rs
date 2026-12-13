//! Functions for environment detection that need to be shared across crates.

/// Returns true if the current process is running under Windows Subsystem for
/// Linux. Always false on macOS.
pub fn is_wsl() -> bool {
    false
}
