//! Stands in for the Zig sparsemap port when the build did not find it (`-Dzigsm`).  The driver
//! checks for `available` and leaves the port out.  (One stub file per
//! optional module: Zig does not let one file root two modules.)

/// False: this module is not a real implementation.
pub const available = false;
