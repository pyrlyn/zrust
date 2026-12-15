// A funnel shift has no scalar form here yet. Strict zjit refuses it; the default backend compiles it with LLVM.
#![allow(internal_features)]
#![feature(core_intrinsics, repr_simd)]

use std::hint::black_box;
use std::intrinsics::simd::simd_funnel_shl;
use std::mem::transmute;

#[repr(simd)]
#[derive(Copy, Clone)]
struct Words([u32; 4]);

fn main() {
    let value = black_box(Words([1, 2, 3, 4]));
    let shifted = black_box(unsafe { simd_funnel_shl(value, value, Words([1, 1, 1, 1])) });
    // The same vector on both sides is a rotate left. 1, 2, 3, 4 rotated by one bit.
    let lanes: [u32; 4] = unsafe { transmute(shifted) };
    assert!(lanes == [2, 4, 6, 8]);
    println!("SIMD funnel control ok");
}
