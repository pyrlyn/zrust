// The types both sides of the NEON vector interop agree on, compiled into each.
use std::arch::aarch64::*;

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct Big(pub u64, pub [u64; 2], pub u64);

pub fn words(v: uint8x16_t) -> [u64; 2] {
    unsafe { std::mem::transmute(v) }
}
