#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]
use core::intrinsics::simd::{simd_splat, simd_and, simd_or, simd_xor};
use std::{hint::black_box, mem::transmute, simd::Simd};

// Keep the test vectors in memory; no helper depends on new SIMD comparison,
// lane extraction, shuffle, or reduction support.
macro_rules! shape {
    ($name:ident, $check:ident, $lane:ty, $n:literal) => {
        #[inline(never)]
        fn $name(raw: $lane, a: &[$lane;$n], b: &[$lane;$n], out: &mut [[$lane;$n];4]) {
            let a: Simd<$lane,$n> = unsafe { transmute(*a) };
            let b: Simd<$lane,$n> = unsafe { transmute(*b) };
            let splat: Simd<$lane,$n> = unsafe { simd_splat(raw) };
            let and: Simd<$lane,$n> = unsafe { simd_and(a,b) };
            let or: Simd<$lane,$n> = unsafe { simd_or(a,b) };
            let xor: Simd<$lane,$n> = unsafe { simd_xor(splat,or) };
            *out = unsafe { [transmute(splat),transmute(and),transmute(or),transmute(xor)] };
        }
        fn $check() {
            #[repr(C)]
            struct Buffer { before:u64, values:[[$lane;$n];4], after:u64 }
            let mut buf=Buffer{before:0x0123456789abcdef,values:[[0;$n];4],after:0xfedcba9876543210};
            for raw in [0u64,1,0x80,0xff,0x8000,0xffff,0x87654321,0xfedcba9876543210,u64::MAX] {
                let raw=black_box(raw as $lane);
                let mut a=[0 as $lane;$n]; let mut b=[0 as $lane;$n];
                for i in 0..$n { a[i]=(0xfedcba9876543210u64.wrapping_sub(i as u64*13)) as $lane;
                    b[i]=(0x123456789abcdef0u64.wrapping_add(i as u64*29)) as $lane; }
                $name(raw,&a,&b,&mut buf.values);
                for i in 0..$n {
                    assert!(buf.values[0][i]==raw);
                    assert!(buf.values[1][i]==a[i]&b[i]);
                    assert!(buf.values[2][i]==a[i]|b[i]);
                    assert!(buf.values[3][i]==raw^(a[i]|b[i]));
                }
                assert!(buf.before==0x0123456789abcdef&&buf.after==0xfedcba9876543210);
            }
        }
    }
}
shape!(d8, check_d8, u8, 8);
shape!(d1, check_d1, u64, 1);
shape!(q8, check_q8, u8, 16);
shape!(q16, check_q16, u16, 8);
shape!(i8, check_i8, i8, 8);
shape!(i16, check_i16, i8, 16);
shape!(q32, check_q32, u32, 4);
shape!(q64, check_q64, u64, 2);

// Compare raw integer lanes; true is all one bits in the signed result lane,
// false is zero. No reduction/bitmask or extraction is used by this oracle.
macro_rules! eq_shape {
    ($name:ident, $check:ident, $lane:ty, $mask:ty, $n:literal) => {
        #[inline(never)]
        fn $name(a: &[$lane;$n], b: &[$lane;$n], out: &mut [$mask;$n]) {
            let a: Simd<$lane,$n> = unsafe { transmute(*a) };
            let b: Simd<$lane,$n> = unsafe { transmute(*b) };
            let mask: Simd<$mask,$n> = unsafe { core::intrinsics::simd::simd_eq(a,b) };
            *out=unsafe{transmute(mask)};
        }
        fn $check() {
            #[repr(C)] struct Buffer { before:u64, mask:[$mask;$n], after:u64 }
            let mut buf=Buffer{before:0x123456789abcdef0,mask:[0;$n],after:0xfedcba9876543210};
            for pos in 0..($n+2) {
                let mut a=[0 as $lane;$n]; let mut b=[0 as $lane;$n];
                for i in 0..$n {
                    a[i]=black_box((0xfedcba9876543210u64.wrapping_sub(i as u64*13)) as $lane);
                    b[i]=if pos==$n { !a[i] } else if i==pos { a[i]^((1u64<<(core::mem::size_of::<$lane>()*8-1)) as $lane) } else { a[i] };
                }
                $name(&a,&b,&mut buf.mask);
                for i in 0..$n {assert!(buf.mask[i]==if a[i]==b[i] {-1} else {0});}
                assert!(buf.before==0x123456789abcdef0&&buf.after==0xfedcba9876543210);
            }
        }
    }
}
eq_shape!(eq_d8, check_eq_d8, u8, i8, 8);
eq_shape!(eq_d1, check_eq_d1, u64, i64, 1);
eq_shape!(eq_q8, check_eq_q8, u8, i8, 16);
eq_shape!(eq_q16, check_eq_q16, u16, i16, 8);
eq_shape!(eq_sd8, check_eq_sd8, i8, i8, 8);
eq_shape!(eq_sq8, check_eq_sq8, i8, i8, 16);
eq_shape!(eq_sq16, check_eq_sq16, i16, i16, 8);
eq_shape!(eq_sd1, check_eq_sd1, i64, i64, 1);

// Rust's intrinsic requires valid masks (0 or -1). Noncanonical sign-bit
// truth is independently tested in ZJIT's C oracle, not through Rust UB.
macro_rules! reduction_shape {
    ($name:ident, $check:ident, $lane:ty, $n:literal) => {
        #[inline(never)]
        fn $name(a: &[$lane;$n]) -> bool {
            let mask: Simd<$lane,$n> = unsafe{transmute(*a)};
            unsafe{core::intrinsics::simd::simd_reduce_all(mask)}
        }
        fn $check() {
            for i in 0..($n+2) {
                let mut a=[-1 as $lane;$n];
                if i<$n {a[i]=0;} else if i==$n {a=[0;$n];}
                let a=black_box(a);
                assert!($name(&a)==(i==$n+1));
            }
        }
    }
}
reduction_shape!(reduce_d8, check_reduce_d8, i8, 8);
reduction_shape!(reduce_d1, check_reduce_d1, i64, 1);
reduction_shape!(reduce_q8, check_reduce_q8, i8, 16);
reduction_shape!(reduce_q16, check_reduce_q16, i16, 8);

#[cfg(with_reduce_shape)]
#[inline(never)]
fn unsupported_reduce_shape(a: [i32;4]) -> bool {
    let mask: Simd<i32,4> = unsafe{transmute(a)};
    unsafe{core::intrinsics::simd::simd_reduce_all(mask)}
}
#[cfg(with_reduce_any)]
#[inline(never)]
fn unsupported_reduce_any(a: [i8;8]) -> bool {
    let mask: Simd<i8,8> = unsafe{transmute(a)};
    unsafe{core::intrinsics::simd::simd_reduce_any(mask)}
}

#[cfg(with_eq)]
#[inline(never)]
fn unsupported_eq(a: [u32;4], b: [u32;4]) -> [i32;4] {
    let a: Simd<u32,4> = unsafe{transmute(a)};
    let b: Simd<u32,4> = unsafe{transmute(b)};
    let out: Simd<i32,4> = unsafe{core::intrinsics::simd::simd_eq(a,b)};
    unsafe{transmute(out)}
}
#[cfg(with_ne)]
#[inline(never)]
fn unsupported_ne(a: [u8;8], b: [u8;8]) -> [i8;8] {
    let a: Simd<u8,8> = unsafe{transmute(a)};
    let b: Simd<u8,8> = unsafe{transmute(b)};
    let out: Simd<i8,8> = unsafe{core::intrinsics::simd::simd_ne(a,b)};
    unsafe{transmute(out)}
}

fn main() {
    check_d8(); check_d1(); check_q8(); check_q16();
    check_i8(); check_i16(); check_q32(); check_q64();
    check_eq_d8();check_eq_d1();check_eq_q8();check_eq_q16();
    check_eq_sd8();check_eq_sq8();check_eq_sq16();check_eq_sd1();
    check_reduce_d8();check_reduce_d1();check_reduce_q8();check_reduce_q16();
    #[cfg(with_reduce_shape)] assert!(!unsupported_reduce_shape([-1,0,-1,-1]));
    #[cfg(with_reduce_any)] assert!(unsupported_reduce_any([0,0,-1,0,0,0,0,0]));
    #[cfg(with_eq)] assert!(unsupported_eq([1,2,3,4],[1,0,3,0])==[-1,0,-1,0]);
    #[cfg(with_ne)] assert!(unsupported_ne([1,2,3,4,5,6,7,8],[1,0,3,0,5,0,7,0])==[0,-1,0,-1,0,-1,0,-1]);
    println!("darwin vector ops ok");
}
