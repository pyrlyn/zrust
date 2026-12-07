// A comparison of float lanes: zjit builds a SIMD intrinsic from the integer operations on its lanes, and the order of
// floats (a NaN is unordered) is not one of them, so the unit is refused and LLVM takes it.
#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]
use std::hint::black_box;
use std::simd::{f32x4, i32x4};
#[inline(never)]
fn less(x: &[f32; 4], y: &[f32; 4], out: &mut [i32; 4]) {
    let x: f32x4 = unsafe { std::mem::transmute(*x) };
    let y: f32x4 = unsafe { std::mem::transmute(*y) };
    let mask: i32x4 = unsafe { core::intrinsics::simd::simd_lt(x, y) };
    *out = unsafe { std::mem::transmute(mask) };
}
fn main() {
    let mut result = [0i32; 4];
    less(&black_box([1.0, 2.0, f32::NAN, -0.0]), &black_box([2.0, 1.0, 3.0, 0.0]), &mut result);
    assert!(result == [-1, 0, 0, 0]);
    println!("SIMD float comparison control ok");
}
