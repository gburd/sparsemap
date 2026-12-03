//! Stands in for an implementation the build was not given (zroar, the Zig
//! sparsemap port, or CRoaring).  The driver checks `available` and skips
//! every row of an implementation whose module is this stub.

/// False: this module is not a real implementation.
pub const available = false;
