//! Stands in for zroar when the build was not given `-Dzroar`.  The driver
//! checks for `available` and leaves zroar out.  (One stub file per
//! optional module: Zig does not let one file root two modules.)

/// False: this module is not a real implementation.
pub const available = false;
