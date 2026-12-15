// expect-stdout: SIMD odd lanes ok

// Vectors whose lane count is no power of two, through the API of `std::simd` and across calls. `Simd<T, N>` is a
// packed vector: with such a count rustc gives it the layout of memory, `N` lanes and no padding, and the code
// generators find its lanes from the type. A `#[repr(simd)]` type that is not packed keeps the layout of a vector
// and is padded, and so are the indices of a `simd_shuffle` (`reverse`). The unit has operations zjit refuses, so an
// unoptimized build of it is LLVM's: `simd_lanes.rs` is the one that holds zjit to these vectors.

#![allow(internal_features)]
#![feature(portable_simd, repr_simd, core_intrinsics)]

use std::hint::black_box;
use std::simd::prelude::*;
use std::simd::Simd;

/// Not packed: the layout of a vector, three lanes in four bytes.
#[repr(simd)]
#[derive(Clone, Copy)]
struct Padded([u8; 3]);
#[repr(simd)]
#[derive(Clone, Copy)]
struct PaddedMask([i8; 3]);
#[repr(simd)]
#[derive(Clone, Copy)]
struct Wide([u32; 3]);

#[inline(never)]
fn padded_eq(x: Padded, y: Padded) -> PaddedMask {
    unsafe { std::intrinsics::simd::simd_eq(x, y) }
}
#[inline(never)]
fn padded_add(x: Padded, y: Padded) -> Padded {
    unsafe { std::intrinsics::simd::simd_add(x, y) }
}
#[inline(never)]
fn padded_bits(x: PaddedMask) -> u8 {
    unsafe { std::intrinsics::simd::simd_bitmask(x) }
}
#[inline(never)]
fn padded_wide(x: Padded) -> Wide {
    unsafe { std::intrinsics::simd::simd_cast(x) }
}
#[inline(never)]
fn padded_last(x: Padded) -> u8 {
    unsafe { std::intrinsics::simd::simd_extract(x, 2) }
}

#[inline(never)]
fn sum(x: Simd<u32, 3>) -> u32 {
    x.reduce_sum()
}
#[inline(never)]
fn max(x: Simd<i16, 5>) -> i16 {
    x.reduce_max()
}
#[inline(never)]
fn equal(x: Simd<u8, 7>, y: Simd<u8, 7>) -> u64 {
    x.simd_eq(y).to_bitmask()
}
#[inline(never)]
fn rev(x: Simd<u16, 3>) -> Simd<u16, 3> {
    x.reverse()
}
#[inline(never)]
fn scale(x: Simd<f32, 3>, by: f32) -> Simd<f32, 3> {
    x * Simd::splat(by) + Simd::from_array([1.0, 2.0, 3.0])
}
#[inline(never)]
fn pick(mask: Mask<i64, 5>, x: Simd<u64, 5>, y: Simd<u64, 5>) -> Simd<u64, 5> {
    mask.select(x, y)
}
#[inline(never)]
fn sat(x: Simd<u8, 6>, y: Simd<u8, 6>) -> Simd<u8, 6> {
    x.saturating_add(y)
}
#[inline(never)]
fn wide(x: Simd<u8, 3>) -> Simd<u64, 3> {
    x.cast()
}
struct Holds {
    tag: u8,
    lanes: Simd<u8, 3>,
    after: u8,
}
#[inline(never)]
fn held(h: &mut Holds, x: Simd<u8, 3>) {
    h.lanes = h.lanes + x;
}

/// The lanes of a vector as an array: a field of a SIMD type cannot be read, and a padded one is larger than its lanes.
fn lanes<V: Copy, A: Copy>(v: V) -> A {
    assert!(std::mem::size_of::<A>() <= std::mem::size_of::<V>());
    unsafe { std::mem::transmute_copy(&v) }
}

fn main() {
    let e = padded_eq(black_box(Padded([1, 2, 3])), Padded([1, 9, 3]));
    assert!(lanes::<_, [i8; 3]>(e) == [-1, 0, -1]);
    assert!(padded_bits(e) == 0b101);
    assert!(lanes::<_, [u8; 3]>(padded_add(black_box(Padded([250, 2, 3])), Padded([10, 9, 3]))) == [4, 11, 6]);
    assert!(lanes::<_, [u32; 3]>(padded_wide(black_box(Padded([250, 2, 3])))) == [250, 2, 3]);
    assert!(padded_last(black_box(Padded([250, 2, 3]))) == 3);

    assert!(sum(black_box(Simd::from_array([1, 2, u32::MAX]))) == 2);
    assert!(max(black_box(Simd::from_array([1, -2, 300, 7, -9]))) == 300);
    assert!(equal(black_box(Simd::from_array([1, 2, 3, 4, 5, 6, 7])), Simd::from_array([1, 0, 3, 0, 5, 0, 7])) == 0b1010101);
    assert!(rev(black_box(Simd::from_array([1, 2, 3]))).to_array() == [3, 2, 1]);
    assert!(scale(black_box(Simd::from_array([1.0, 2.0, 3.0])), 2.0).to_array() == [3.0, 6.0, 9.0]);
    let m = Mask::from_array([true, false, true, false, false]);
    assert!(pick(black_box(m), Simd::splat(1), Simd::splat(2)).to_array() == [1, 2, 1, 2, 2]);
    assert!(sat(black_box(Simd::from_array([250, 1, 2, 3, 4, 255])), Simd::splat(10)).to_array() == [255, 11, 12, 13, 14, 255]);
    assert!(wide(black_box(Simd::from_array([255, 0, 7]))).to_array() == [255, 0, 7]);
    let mut h = Holds { tag: 0xaa, lanes: Simd::from_array([1, 2, 3]), after: 0xbb };
    held(black_box(&mut h), Simd::splat(1));
    assert!(h.tag == 0xaa && h.after == 0xbb && h.lanes.to_array() == [2, 3, 4]);
    assert!(std::mem::size_of::<Simd<u8, 3>>() == 3 && std::mem::size_of::<Holds>() == 5);
    println!("SIMD odd lanes ok");
}
