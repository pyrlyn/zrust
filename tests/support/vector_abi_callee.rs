#![crate_type = "lib"]

#[path = "vector_abi_types.rs"]
mod types;
use std::arch::aarch64::*;
use std::mem::transmute;
pub use types::*;

#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_sret(a: u64, v: uint8x16_t, b: u64, w: uint8x16_t) -> Big {
    let (v, w) = (words(v), words(w));
    Big(a ^ v[0], [v[1], w[0]], w[1] ^ b)
}

// How aho-corasick's Teddy searcher takes a vector and gives a match back.
#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_option(v: uint8x16_t, scale: u64) -> Option<(u64, u64)> {
    let v = words(v);
    (v[0] != 0).then(|| (v[0].wrapping_mul(scale), v[1].wrapping_mul(scale)))
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_pair(a: u64, v: uint8x16_t, b: u64) -> (u64, u64) {
    let v = words(v);
    (a ^ v[0], b ^ v[1])
}

// A pair in registers of both kinds, beside a vector that zjit has a type of its own for.
#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_mixed_pair(v: float32x4_t, a: u64, x: f64) -> (u64, f64) {
    let v: [f32; 4] = unsafe { transmute(v) };
    (a ^ v[0].to_bits() as u64 ^ (v[3].to_bits() as u64) << 32, x + v[1] as f64 - v[2] as f64)
}

// The same beside a vector whose lanes zjit has no type for, and with the float first.
#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_opaque_pair(a: u64, v: uint8x16_t, x: f64, w: uint16x4_t) -> (f64, u64) {
    let w: u64 = unsafe { transmute(w) };
    (x * 2.0 + a as f64, words(v)[0] ^ words(v)[1].rotate_left(9) ^ w)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_float_pair(x: f32, v: uint32x2_t, y: f32) -> (f32, f32) {
    let v: [u32; 2] = unsafe { transmute(v) };
    (y - (v[0] >> 16) as f32, x + (v[1] >> 16) as f32)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn vector_small(a: u64, v: uint8x8_t, w: uint32x2_t, x: uint64x1_t, y: uint16x4_t) -> Big {
    let (v, w, x, y): (u64, u64, u64, u64) = unsafe { (transmute(v), transmute(w), transmute(x), transmute(y)) };
    Big(a ^ v, [w, x], y)
}

// Past v7: the float, the 8-byte and the 16-byte vector go on the stack, each aligned to its own size.
#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn vector_stack(a: uint8x16_t, b: uint8x16_t, c: uint8x16_t, d: uint8x16_t, e: uint8x16_t, f: uint8x16_t, g: uint8x16_t, h: uint8x16_t, x: f32, i: uint8x8_t, j: uint8x16_t, last: u64) -> Big {
    let mut digest = 0u64;
    for v in [a, b, c, d, e, f, g, h] {
        let v = words(v);
        digest = digest.rotate_left(7) ^ v[0] ^ v[1].rotate_left(31);
    }
    Big(digest ^ x.to_bits() as u64, [unsafe { transmute(i) }, words(j)[0]], words(j)[1] ^ last)
}
