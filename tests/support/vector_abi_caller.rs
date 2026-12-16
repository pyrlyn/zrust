#![feature(simd_ffi)]

#[path = "vector_abi_types.rs"]
mod types;
use std::arch::aarch64::*;
use std::hint::black_box;
use std::mem::transmute;
pub use types::*;

unsafe extern "Rust" {
    fn vector_sret(a: u64, v: uint8x16_t, b: u64, w: uint8x16_t) -> Big;
    fn vector_option(v: uint8x16_t, scale: u64) -> Option<(u64, u64)>;
    fn vector_pair(a: u64, v: uint8x16_t, b: u64) -> (u64, u64);
    fn vector_mixed_pair(v: float32x4_t, a: u64, x: f64) -> (u64, f64);
    fn vector_opaque_pair(a: u64, v: uint8x16_t, x: f64, w: uint16x4_t) -> (f64, u64);
    fn vector_float_pair(x: f32, v: uint32x2_t, y: f32) -> (f32, f32);
    fn vector_small(a: u64, v: uint8x8_t, w: uint32x2_t, x: uint64x1_t, y: uint16x4_t) -> Big;
}
unsafe extern "C" {
    fn vector_stack(a: uint8x16_t, b: uint8x16_t, c: uint8x16_t, d: uint8x16_t, e: uint8x16_t, f: uint8x16_t, g: uint8x16_t, h: uint8x16_t, x: f32, i: uint8x8_t, j: uint8x16_t, last: u64) -> Big;
}

// Every value differs from the others, so that one read from another's place changes what is printed.
fn half(n: u64) -> u64 {
    black_box(n).wrapping_mul(0x9e3779b97f4a7c15)
}

fn full(n: u64) -> uint8x16_t {
    unsafe { transmute([half(n), half(n + 100)]) }
}

fn main() {
    unsafe {
        println!("{:x?}", vector_sret(1, full(2), 3, full(4)));
        println!("{:x?} {:?}", vector_option(full(5), 7), vector_option(full(0), 7));
        println!("{:x?}", vector_pair(8, full(9), 10));
        println!("{:?}", vector_mixed_pair(transmute(black_box([1.5f32, -2.25, 3.75, 4.5])), 11, 0.125));
        println!("{:x?}", vector_opaque_pair(31, full(32), 33.5, transmute(half(34))));
        println!("{:?}", vector_float_pair(35.5, transmute(half(36)), 37.25));
        println!("{:x?}", vector_small(12, transmute(half(13)), transmute(half(14)), transmute(half(15)), transmute(half(16))));
        println!("{:x?}", vector_stack(full(17), full(18), full(19), full(20), full(21), full(22), full(23), full(24), 25.5, transmute(half(26)), full(27), 28));
        let through: fn(uint8x16_t, u64) -> Option<(u64, u64)> = black_box(|v, scale| vector_option(v, scale));
        println!("{:x?}", through(full(29), 30));
    }
}
