// expect-stdout: SIMD float ok
// zjit: strict

// Float arithmetic, comparisons and reductions, and integer saturating arithmetic, against values
// written as bits. Vectors stay in the function that builds them: only the shapes the Apple ARM64
// ABI already passes in a register may cross a call, and this program does not rely on that.

#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]

use std::hint::black_box;
use std::intrinsics::simd::*;
use std::mem::transmute;
use std::simd::Simd;

fn main() {
    let x: [f32; 4] = black_box([1.0, 2.0, f32::NAN, -0.0]);
    let y: [f32; 4] = black_box([2.0, 1.0, 3.0, 0.0]);
    let lt: [i32; 4] = unsafe { transmute(simd_lt::<Simd<f32, 4>, Simd<i32, 4>>(transmute(x), transmute(y))) };
    assert!(lt == [-1, 0, 0, 0]);
    let eq: [i32; 4] = unsafe { transmute(simd_eq::<Simd<f32, 4>, Simd<i32, 4>>(transmute(x), transmute(y))) };
    assert!(eq == [0, 0, 0, -1]);

    let left: [f32; 4] = black_box([1.5, -2.0, 8.0, 1.0]);
    let right: [f32; 4] = black_box([2.0, 0.5, 2.0, -2.0]);
    // 3.5, -1.5, 10.0, -1.0 and 0.75, -4.0, 4.0, -0.5.
    let sum: [f32; 4] = unsafe { transmute(simd_add::<Simd<f32, 4>>(transmute(left), transmute(right))) };
    let div: [f32; 4] = unsafe { transmute(simd_div::<Simd<f32, 4>>(transmute(left), transmute(right))) };
    let neg: [f32; 4] = unsafe { transmute(simd_neg::<Simd<f32, 4>>(transmute(left))) };
    let abs: [f32; 4] = unsafe { transmute(simd_fabs::<Simd<f32, 4>>(transmute(left))) };
    assert!(sum.map(f32::to_bits) == [0x4060_0000, 0xbfc0_0000, 0x4120_0000, 0xbf80_0000]);
    assert!(div.map(f32::to_bits) == [0x3f40_0000, 0xc080_0000, 0x4080_0000, 0xbf00_0000]);
    assert!(neg.map(f32::to_bits) == [0xbfc0_0000, 0x4000_0000, 0xc100_0000, 0xbf80_0000]);
    assert!(abs.map(f32::to_bits) == [0x3fc0_0000, 0x4000_0000, 0x4100_0000, 0x3f80_0000]);

    let nans: [f32; 2] = black_box([f32::NAN, 1.0]);
    let nums: [f32; 2] = black_box([4.0, f32::NAN]);
    let least: [f32; 2] = unsafe {
        transmute(simd_minimum_number_nsz::<Simd<f32, 2>>(transmute(nans), transmute(nums)))
    };
    let greatest: [f32; 2] = unsafe {
        transmute(simd_maximum_number_nsz::<Simd<f32, 2>>(transmute(nums), transmute(nans)))
    };
    assert!(least.map(f32::to_bits) == [0x4080_0000, 0x3f80_0000]);
    assert!(greatest.map(f32::to_bits) == [0x4080_0000, 0x3f80_0000]);

    let odd: [f64; 3] = black_box([1.0, -4.0, 0.5]);
    let scaled: [f64; 3] = unsafe { transmute(simd_mul::<Simd<f64, 3>>(transmute(odd), simd_splat(2.0))) };
    assert!(scaled[0].to_bits() == 2.0f64.to_bits());
    assert!(scaled[1].to_bits() == (-8.0f64).to_bits());
    assert!(scaled[2].to_bits() == 1.0f64.to_bits());
    let folded: f64 = unsafe { simd_reduce_add_ordered(transmute::<_, Simd<f64, 3>>(odd), 0.5) };
    assert!(folded.to_bits() == (-2.0f64).to_bits());

    let bytes: [u8; 6] = black_box([250, 1, 2, 3, 4, 255]);
    let sat: [u8; 6] = unsafe {
        transmute(simd_saturating_add::<Simd<u8, 6>>(transmute(bytes), simd_splat(10u8)))
    };
    assert!(sat == [255, 11, 12, 13, 14, 255]);
    let wide: [i16; 5] = black_box([1, -2, 300, 7, -9]);
    let vector: Simd<i16, 5> = unsafe { transmute(wide) };
    assert!(unsafe { simd_reduce_max::<_, i16>(vector) } == 300);
    assert!(unsafe { simd_reduce_min::<_, i16>(vector) } == -9);
    assert!(unsafe { simd_reduce_add_unordered::<_, i16>(vector) } == 297);

    println!("SIMD float ok");
}
