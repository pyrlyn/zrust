#![crate_type = "lib"]

#[path = "aggregate_abi_types.rs"]
mod types;
pub use types::*;

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn single(a: F1, n: u32, b: D1, c: F2, x: f32) -> F1 {
    F1(a.0 * 2.0 + b.0 as f32 * 3.0 + c.0 * 5.0 + c.1 * 7.0 + x * 11.0 + n as f32)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn single_double(a: D1, b: F1) -> D1 {
    D1(a.0 - b.0 as f64)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn two_floats(a: F2, b: F2) -> F2 {
    F2(a.0 - b.1, a.1 - b.0)
}

#[cfg(target_arch = "aarch64")]
mod several {
    use super::*;

    #[unsafe(no_mangle)]
    #[inline(never)]
    pub extern "C" fn homogeneous(a: F3, n: u8, b: D2, x: f32, c: F2) -> D2 {
        D2((a.0 - a.1 * 2.0 + a.2 * 4.0) as f64 + n as f64, b.0 - b.1 * 2.0 + x as f64 + (c.0 - c.1) as f64)
    }

    // `b` finds one register left and goes on the stack whole; `x` may not take that register after it.
    #[unsafe(no_mangle)]
    #[inline(never)]
    pub extern "C" fn floats_past(a: D4, f: F3, b: D2, x: f64, c: F3, y: f32, z: F1) -> D2 {
        D2(
            a.0 + a.1[0] * 2.0 + a.1[1] * 4.0 + a.2 * 8.0 + (f.0 + f.1 * 2.0 + f.2 * 4.0) as f64,
            b.0 + b.1 * 2.0 + x * 4.0 + (c.0 + c.1 * 2.0 + c.2 * 4.0 + y * 8.0 + z.0 * 16.0) as f64,
        )
    }

    // The same with words: x7 stays unused, and `last` follows the struct on the stack.
    #[unsafe(no_mangle)]
    #[inline(never)]
    pub extern "C" fn words_past(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, two: Two, last: u64) -> Two {
        Two(a ^ b ^ c ^ d ^ e ^ f ^ g ^ two.0, two.1 ^ last as u32)
    }

    // Narrow arguments are packed around a struct of several words on Apple's stack.
    #[unsafe(no_mangle)]
    #[inline(never)]
    pub extern "C" fn words_packed(a: u64, b: Two, c: Two, d: Two, e: u64, f: u8, g: Twelve, h: u16, i: i8, j: F2, k: Two) -> u64 {
        let mut digest = a ^ e.rotate_left(1);
        for two in [b, c, d, k] {
            digest = digest.rotate_left(7) ^ two.0 ^ (two.1 as u64).rotate_left(40);
        }
        for n in [f as u64, g.0 as u64, g.1 as u64, g.2 as u64, h as u64, i as u64, j.0.to_bits() as u64, j.1.to_bits() as u64] {
            digest = digest.rotate_left(11) ^ n;
        }
        digest
    }

    // The Rust ABI passes a struct of two words that is no scalar pair the same way.
    #[unsafe(no_mangle)]
    #[inline(never)]
    pub fn rust_words_past(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, twelve: Twelve, i: u8, last: u64) -> Twelve {
        Twelve((a ^ b ^ c ^ d) as u32 ^ twelve.0, (e ^ f ^ g) as u32 ^ twelve.1, twelve.2 ^ i as u32 ^ last as u32)
    }
}
