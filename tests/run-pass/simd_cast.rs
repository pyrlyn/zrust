// expect-stdout: SIMD cast ok
// zjit: strict

// Float and integer SIMD casts against the scalar `as` of the same bits. The vectors stay in this function:
// only a few Apple ARM64 shapes may cross a call. Values that `as` defines stay in range except where
// `simd_as` is required to saturate.

#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]

use std::hint::black_box;
use std::intrinsics::simd::{simd_as, simd_cast};
use std::mem::transmute;
use std::simd::Simd;

fn main() {
    let floats: [f32; 4] = black_box([1.9, -1.9, 0.0, 256.0]);
    let truncated: [i32; 4] = unsafe { transmute(simd_cast::<Simd<f32, 4>, Simd<i32, 4>>(transmute(floats))) };
    let same: [i32; 4] = unsafe { transmute(simd_as::<Simd<f32, 4>, Simd<i32, 4>>(transmute(floats))) };
    for lane in 0..4 {
        assert!(truncated[lane] == floats[lane] as i32);
        assert!(same[lane] == floats[lane] as i32);
    }

    let odd: [f64; 3] = black_box([1.5, -2.5, 8.0]);
    let narrow: [f32; 3] = unsafe { transmute(simd_cast::<Simd<f64, 3>, Simd<f32, 3>>(transmute(odd))) };
    assert!(narrow[0].to_bits() == 1.5f32.to_bits());
    assert!(narrow[1].to_bits() == (-2.5f32).to_bits());
    assert!(narrow[2].to_bits() == 8.0f32.to_bits());

    let ints: [i16; 5] = black_box([1, -2, 300, 7, -9]);
    let lifted: [f64; 5] = unsafe { transmute(simd_cast::<Simd<i16, 5>, Simd<f64, 5>>(transmute(ints))) };
    for lane in 0..5 {
        assert!(lifted[lane].to_bits() == (ints[lane] as f64).to_bits());
    }

    let huge: [f32; 3] = black_box([f32::NAN, 1.0e20, -1.0e20]);
    let sat: [i32; 3] = unsafe { transmute(simd_as::<Simd<f32, 3>, Simd<i32, 3>>(transmute(huge))) };
    assert!(sat[0] == 0);
    assert!(sat[1] == i32::MAX);
    assert!(sat[2] == i32::MIN);

    let big = black_box(1u64 << 63);
    let back: [u64; 1] = unsafe { transmute(simd_as::<Simd<f64, 1>, Simd<u64, 1>>(transmute([big as f64]))) };
    assert!(back[0] == big);

    println!("SIMD cast ok");
}
