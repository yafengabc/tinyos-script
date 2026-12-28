//! Target widths the front end and the IR must agree on.
//!
//! Types are built long before a backend runs (`CTy.bits`, struct layout,
//! `ir.bits(.ptr)`), so the pointer width lives in one place both of them read.
//! The driver sets it once from the selected target; nothing else may change it
//! mid-compile, or half the program would be laid out for one ABI.
//!
//! x86-64 (host test bed): 64.  RV32 (the real target): 32.

pub var ptr_bits: u8 = 64;

pub fn ptrBytes() u32 {
    return ptr_bits / 8;
}

/// Alignment of a pointer-sized object: the ABI never asks for more than its
/// own size.
pub fn ptrAlign() u32 {
    return ptrBytes();
}
