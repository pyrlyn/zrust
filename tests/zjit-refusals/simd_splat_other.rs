// The 64-bit 4×16 SIMD form remains unsupported by this exact splat subset.
#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]
use std::hint::black_box;
use std::simd::u16x4;
#[inline(never)]
fn splat_local(value: u16, out: &mut [u16; 4]) {
    let vector: u16x4 = unsafe { core::intrinsics::simd::simd_splat(value) };
    *out = unsafe { std::mem::transmute(vector) };
}
fn main() {
    let mut result = [0u16; 4];
    splat_local(black_box(0xabcd), &mut result);
    assert!(result == [0xabcd; 4]);
    println!("other SIMD splat control ok");
}
