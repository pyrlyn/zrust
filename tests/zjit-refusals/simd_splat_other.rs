// Other SIMD lane widths remain unsupported by the memory-only byte splat.
#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]
use std::hint::black_box;
use std::simd::u16x8;
#[inline(never)]
fn splat_local(value: u16, out: &mut [u16; 8]) {
    let vector: u16x8 = unsafe { core::intrinsics::simd::simd_splat(value) };
    *out = unsafe { std::mem::transmute(vector) };
}
fn main() {
    let mut result = [0u16; 8];
    splat_local(black_box(0xabcd), &mut result);
    assert!(result == [0xabcd; 8]);
    println!("other SIMD splat control ok");
}
