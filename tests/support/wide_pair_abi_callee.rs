#![crate_type = "lib"]

#[path = "wide_pair_abi_types.rs"]
mod types;
pub use types::*;

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_odd(before: u64, id: SigId, after: u64) -> u64 {
    before.rotate_left(3) ^ (id.action.0 as u64).rotate_left(7) ^ ((id.action.0 >> 64) as u64).rotate_right(13)
        ^ id.signal as i64 as u64 ^ after.rotate_right(9)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_sret(before: u64, id: SigId) -> SigId {
    SigId { signal: id.signal.wrapping_add(1), action: ActionId(id.action.0 ^ before as u128) }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_both(before: u64, pair: Both) -> u128 {
    pair.0.rotate_left(5) ^ pair.1.rotate_right(11) ^ before as u128
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_flagged(before: u64, flagged: Flagged) -> u128 {
    before as u128 ^ if flagged.0 { flagged.1 } else { !flagged.1 }
}

// Each signature with a 128-bit half fits the six argument registers of x86-64, where zjit still refuses a wide
// pair on the stack.
#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_tail(tail: Tail, scale: i64) -> Option<i128> {
    if scale == 0 { None } else { Some(tail.0.wrapping_mul(scale as i128) ^ tail.1 as i128) }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_stack(a: &str, b: &str, c: &str, line: Option<u32>, flag: Flag, small: Option<i8>, mixed: Mixed, tail: u8) -> u64 {
    stack_digest(a, b, c, line, flag, small, mixed, tail)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn cast_stack(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, rgb: Rgb, two: [u8; 2], halves: [u16; 2], six: [u8; 6], again: Rgb, tail: u8, seven: [u8; 7]) -> u64 {
    cast_digest(a, b, c, d, e, f, g, rgb, two, halves, six, again, tail, seven)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_option(after: Option<i128>, scale: i64) -> Option<i128> {
    after.map(|after| after.wrapping_mul(scale as i128))
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
#[unsafe(no_mangle)]
#[inline(never)]
pub fn split_pair(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, pair: (u16, i16), byte: u8, tail: u64) -> u64 {
    a ^ b ^ c ^ d ^ e ^ f ^ g ^ pair.0 as u64 ^ ((pair.1 as i64 as u64) << 16) ^ ((byte as u64) << 32) ^ tail
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
mod wide_stack {
    use super::*;

    #[unsafe(no_mangle)]
    #[inline(never)]
    pub fn wide_left_over(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, wide: u128, after: u64) -> u128 {
        wide_digest(&[a as u128, b as u128, c as u128, d as u128, e as u128, f as u128, g as u128, wide, after as u128])
    }

    #[unsafe(no_mangle)]
    #[inline(never)]
    pub extern "C" fn wide_past_byte(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64, byte: u8, wide: i128, small: i16, again: u128) -> u128 {
        wide_digest(&[(a ^ b ^ c ^ d ^ e ^ f ^ g ^ h) as u128, byte as u128, wide as u128, small as u128, again])
    }

    #[unsafe(no_mangle)]
    #[inline(never)]
    pub fn wide_past_float(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, x: f32, words: [&str; 1], pair: (u64, u64), more: (u64, u64), last: (u64, u64), wide: u128, y: f32, again: u128) -> u128 {
        wide_digest(&[(a + b + c + d + e + f + g + h).to_bits() as u128, x.to_bits() as u128, words[0].len() as u128, (pair.0 ^ more.0 ^ last.0) as u128, (pair.1 ^ more.1 ^ last.1) as u128, wide, y.to_bits() as u128, again])
    }

    #[unsafe(no_mangle)]
    #[inline(never)]
    pub fn wide_pairs(a: u64, b: u64, c: u64, id: SigId, tail: Tail, both: Both, flagged: Flagged, last: u8) -> Both {
        Both(
            wide_digest(&[(a ^ b ^ c) as u128, id.signal as u128, id.action.0, tail.0 as u128, tail.1 as u128]),
            wide_digest(&[both.0, both.1, flagged.0 as u128, flagged.1, last as u128]),
        )
    }

    #[unsafe(no_mangle)]
    #[inline(never)]
    pub fn wide_floats(before: u64, weighted: Weighted, scaled: Scaled, again: Weighted, more: Weighted, tail: u64) -> u128 {
        wide_digest(&[before as u128, weighted.0.to_bits() as u128, weighted.1, scaled.0 as u128, scaled.1.to_bits() as u128, again.0.to_bits() as u128, again.1, more.0.to_bits() as u128, more.1, tail as u128])
    }
}
