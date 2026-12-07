//! Stands in for CRoaring when the build was not given `-Dcroaring`.  The driver
//! checks for `available` and leaves CRoaring out.  (One stub file per
//! optional module: Zig does not let one file root two modules.)

/// False: this module is not a real implementation.
pub const available = false;
