// expect-stdout: 81.81.8001.80000001.8000000000000003.8000000000000005.fffffffe 3.c0.3.c0000000.7.c000000000000002.fffffffd c0.3.c000.3.c000000000000001.b.7fffffff 72730bbf8fc8218c
// expect-stdout: -128 true 128 true
// expect-stdout: a5 3c 4a 9e 53 53 9e 4a 123456789abcdef fedcba9876543210 2468acf13579bdf ff6e5d4c3b2a1908 c4d5e6f7ff6e5d4c 13579bdffdb97530 ff6e5d4c3b2a1908 2468acf13579bdf
// expect-stdout: -3 5 -128 1 18446744073709551615 200 -1 9
// expect-stdout: 4 5 -20 kept false
// expect-stdout: [7, 8, 9] [1, 2, 3] (5, 6, 7, 8) 4 14 10
// expect-stdout: 1.4142135623730951 1.5 true true
// zjit: strict
#![feature(core_intrinsics)]
#![allow(internal_features)]

// Intrinsics that have a body of their own, which zjit builds in place of calling it: rotations and funnel shifts by
// every edge of the width, narrow and signed; the smaller and the larger of two integers both ways; a choice of a
// value of any size; a swap of a few bytes and of more than a register; a square root.

use std::intrinsics;

#[inline(never)]
fn opaque<T>(value: T) -> T {
    std::hint::black_box(value)
}

fn rotations() {
    let shifts = [0u32, 1, 7, 8, 9, 15, 31, 32, 63, 64, 65, 1000];
    let mut sum = 0u64;
    for &s in &shifts {
        let s = opaque(s);
        let a = opaque(0x81u8).rotate_left(s) as u64;
        let b = opaque(-0x7fi8).rotate_right(s) as u8 as u64;
        let c = opaque(0x8001u16).rotate_left(s) as u64;
        let d = opaque(0x8000_0001u32).rotate_right(s) as u64;
        let e = opaque(0x8000_0000_0000_0003u64).rotate_left(s);
        let f = opaque(i64::MIN + 5).rotate_right(s) as u64;
        let g = opaque(-2i32).rotate_left(s) as u32 as u64;
        sum = sum.wrapping_mul(31).wrapping_add(a ^ b ^ c ^ d ^ e ^ f ^ g);
        if s < 4 || s == 63 {
            print!("{:x}.{:x}.{:x}.{:x}.{:x}.{:x}.{:x} ", a, b, c, d, e, f, g);
        }
    }
    println!("{:x}", sum);
    // A rotated value read back by its own type: the bits above it have to be its extension.
    let r = opaque(0x40i8).rotate_left(opaque(1));
    let m = opaque(1u8).rotate_right(opaque(1));
    println!("{} {} {} {}", r, r < 0, m, m > 127);
}

fn funnels() {
    let mut out = Vec::new();
    for s in [0u32, 1, 4, 7] {
        let s = opaque(s);
        out.push(opaque(0xa5u8).funnel_shl(opaque(0x3cu8), s) as u64);
        out.push(opaque(0xa5u8).funnel_shr(opaque(0x3cu8), s) as u64);
    }
    for s in [0u32, 1, 31, 63] {
        let s = opaque(s);
        out.push(opaque(0x0123_4567_89ab_cdefu64).funnel_shl(opaque(0xfedc_ba98_7654_3210u64), s));
        out.push(opaque(0x0123_4567_89ab_cdefu64).funnel_shr(opaque(0xfedc_ba98_7654_3210u64), s));
    }
    let shown: Vec<String> = out.iter().map(|v| format!("{:x}", v)).collect();
    println!("{}", shown.join(" "));
}

fn extremes() {
    let small = [opaque(-3i8), opaque(5i8), opaque(i8::MIN)];
    let wide = [opaque(u64::MAX), opaque(1u64)];
    println!(
        "{} {} {} {} {} {} {} {}",
        small[0].min(small[1]),
        small[0].max(small[1]),
        small[2].min(small[0]),
        wide[0].min(wide[1]),
        wide[0].max(wide[1]),
        opaque(200u8).max(opaque(100)),
        opaque(-1i64).min(opaque(0)),
        opaque(usize::MAX).clamp(opaque(3), opaque(9)),
    );
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Big {
    a: u64,
    b: [u8; 11],
    c: u16,
}

fn choices() {
    let x = Big { a: 1, b: [2; 11], c: 3 };
    let y = Big { a: 4, b: [5; 11], c: 6 };
    let chosen = intrinsics::select_unpredictable(opaque(true), x, y);
    let other = intrinsics::select_unpredictable(opaque(false), x, y);
    let n = intrinsics::select_unpredictable(opaque(false), opaque(10i16), opaque(-20i16));
    let s = intrinsics::select_unpredictable(opaque(true), String::from("kept"), String::from("forgotten"));
    println!("{} {} {} {} {}", chosen.a + chosen.c as u64, other.b[10], n, s, opaque(7u32).is_power_of_two());
}

fn swaps() {
    let mut a = opaque([1u8, 2, 3]);
    let mut b = opaque([7u8, 8, 9]);
    std::mem::swap(&mut a, &mut b);
    let mut p = opaque((1u64, 2u32, 3u16, 4u8));
    let mut q = opaque((5u64, 6u32, 7u16, 8u8));
    std::mem::swap(&mut p, &mut q);
    let mut x = Big { a: 1, b: [2; 11], c: 3 };
    let mut y = Big { a: 4, b: [5; 11], c: 6 };
    std::mem::swap(&mut x, &mut y);
    let mut v = opaque(vec![[0u64; 16], [1u64; 16]]);
    v.swap(0, 1);
    println!("{:?} {:?} {:?} {} {} {}", a, b, p, q.3, x.a + y.a * 10, v[0][15] * 10 + v[1][0]);
}

fn roots() {
    let a = opaque(2.0f64).sqrt();
    let b = opaque(2.25f32).sqrt();
    let c = opaque(-1.0f64).sqrt();
    println!("{} {} {} {}", a, b, c.is_nan(), opaque(0.0f64).sqrt().is_sign_positive());
}

fn main() {
    rotations();
    funnels();
    extremes();
    choices();
    swaps();
    roots();
    intrinsics::cold_path();
}
