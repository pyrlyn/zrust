// expect-stdout: SIMD byte splat memory ok
// zjit: strict

#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd)]

use std::hint::black_box;
use std::simd::u8x16;

// Keep the vector local. Neither parameter nor return has a vector ABI.
#[unsafe(no_mangle)]
#[inline(never)]
pub fn splat_local(value: u8, out: &mut [u8; 16]) {
    let vector: u8x16 = unsafe { core::intrinsics::simd::simd_splat(value) };
    *out = unsafe { std::mem::transmute(vector) };
}

#[repr(C)]
struct Buffer {
    before: u64,
    bytes: [u8; 16],
    after: u64,
}

fn main() {
    let mut buffer = Buffer {
        before: 0x0123456789abcdef,
        bytes: [0xff; 16],
        after: 0xfedcba9876543210,
    };
    for value in 0..=u8::MAX {
        let value = black_box(value);
        splat_local(value, &mut buffer.bytes);
        for lane in 0..16 {
            assert!(buffer.bytes[lane] == value);
        }
        assert!(buffer.before == 0x0123456789abcdef);
        assert!(buffer.after == 0xfedcba9876543210);
    }
    println!("SIMD byte splat memory ok");
}
