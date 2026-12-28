//! Target widths the front end and the IR must agree on.
//!
//! Types are built long before a backend runs (`CTy.bits`, struct layout,
//! `ir.bits(.ptr)`), so the pointer width lives in one place both of them read.
//! The driver sets it once from the selected target; nothing else may change it
//! mid-compile, or half the program would be laid out for one ABI.
//!
//! x86-64 (host test bed): 64.  RV32 (the real target): 32.

pub var ptr_bits: u8 = 64;

/// `--i64-narrow`: a widen-cast of a 32-bit integer stays 32-bit arithmetic.
/// Only meaningful on 32-bit targets, where 64-bit values cost a register pair
/// the backend does not model; code that uses such casts as overflow guards is
/// still correct as long as the values fit (range checks, size arithmetic).
pub var narrow_i64: bool = false;

pub fn ptrBytes() u32 {
    return ptr_bits / 8;
}

/// Alignment of a pointer-sized object: the ABI never asks for more than its
/// own size.
pub fn ptrAlign() u32 {
    return ptrBytes();
}
