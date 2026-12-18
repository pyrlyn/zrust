use std::hint::black_box;

#[path = "wide_pair_abi_types.rs"]
mod types;
pub use types::*;

unsafe extern "Rust" {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    fn split_pair(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, pair: (u16, i16), byte: u8, tail: u64) -> u64;
    fn pair_odd(before: u64, id: SigId, after: u64) -> u64;
    fn pair_sret(before: u64, id: SigId) -> SigId;
    fn pair_both(before: u64, pair: Both) -> u128;
    fn pair_flagged(before: u64, flagged: Flagged) -> u128;
    fn pair_tail(tail: Tail, scale: i64) -> Option<i128>;
    fn pair_option(after: Option<i128>, scale: i64) -> Option<i128>;
    fn pair_stack(a: &str, b: &str, c: &str, line: Option<u32>, flag: Flag, small: Option<i8>, mixed: Mixed, tail: u8) -> u64;
    fn cast_stack(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, rgb: Rgb, two: [u8; 2], halves: [u16; 2], six: [u8; 6], again: Rgb, tail: u8, seven: [u8; 7]) -> u64;
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
mod wide_stack {
    use super::*;

    unsafe extern "Rust" {
        fn wide_left_over(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, wide: u128, after: u64) -> u128;
        fn wide_past_float(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, x: f32, words: [&str; 1], pair: (u64, u64), more: (u64, u64), last: (u64, u64), wide: u128, y: f32, again: u128) -> u128;
        fn wide_pairs(a: u64, b: u64, c: u64, id: SigId, tail: Tail, both: Both, flagged: Flagged, last: u8) -> Both;
        fn wide_floats(before: u64, weighted: Weighted, scaled: Scaled, again: Weighted, more: Weighted, tail: u64) -> u128;
    }
    unsafe extern "C" {
        fn wide_past_byte(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64, byte: u8, wide: i128, small: i16, again: u128) -> u128;
    }

    // Every value differs from the others, so that one read from another's place changes the digest.
    pub fn check(w: u128, n: u64) {
        let (x, y, z) = (w.rotate_left(17), !w, w.rotate_right(45));
        let got = unsafe { wide_left_over(n, 2, 3, 4, 5, 6, 7, x, 9) };
        assert_eq!(got, wide_digest(&[n as u128, 2, 3, 4, 5, 6, 7, x, 9]));
        let got = unsafe { wide_past_byte(n, 2, 3, 4, 5, 6, 7, 8, 0xab, x as i128, -3, y) };
        assert_eq!(got, wide_digest(&[(n ^ 2 ^ 3 ^ 4 ^ 5 ^ 6 ^ 7 ^ 8) as u128, 0xab, x, -3i16 as u128, y]));
        let got = unsafe { wide_past_float(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 0.5, ["nine"], (n, 11), (12, 13), (14, 15), x, -1.5, y) };
        assert_eq!(got, wide_digest(&[36f64.to_bits() as u128, 0.5f32.to_bits() as u128, 4, (n ^ 12 ^ 14) as u128, 11 ^ 13 ^ 15, x, (-1.5f32).to_bits() as u128, y]));
        let got = unsafe { wide_pairs(n, 2, 3, SigId { signal: -5, action: ActionId(x) }, Tail(y as i128, 0x8000_0001), Both(z, x ^ 1), Flagged(true, y ^ 2), 0xcd) };
        assert_eq!(got.0, wide_digest(&[(n ^ 2 ^ 3) as u128, -5i32 as u128, x, y, 0x8000_0001]));
        assert_eq!(got.1, wide_digest(&[z, x ^ 1, 1, y ^ 2, 0xcd]));
        let got = unsafe { wide_floats(n, Weighted(1.5, x), Scaled(y as i128, -2.5), Weighted(3.5, z), Weighted(-4.5, x ^ 1), 77) };
        assert_eq!(got, wide_digest(&[n as u128, 1.5f64.to_bits() as u128, x, y, (-2.5f32).to_bits() as u128, 3.5f64.to_bits() as u128, z, (-4.5f64).to_bits() as u128, x ^ 1, 77]));
    }
}

fn main() {
    let lo = black_box(0x1234_abcd_1234_abcd_u64);
    let hi = black_box(0x9876_fedc_8765_4321_u64);
    let sig = black_box(-987654321_i32);
    let before = black_box(0xaabbccddeeff0011_u64);
    let after = black_box(0x1122334455667788_u64);
    let id = SigId { signal: sig, action: ActionId((hi as u128) << 64 | lo as u128) };
    let expected = before.rotate_left(3) ^ lo.rotate_left(7) ^ hi.rotate_right(13) ^ sig as i64 as u64 ^ after.rotate_right(9);
    assert!(unsafe { pair_odd(before, id, after) } == expected);
    let result = unsafe { pair_sret(before, id) };
    assert!(result.signal == sig.wrapping_add(1));
    assert!(result.action.0 == id.action.0 ^ before as u128);
    let wide = id.action.0;
    let (x, y) = (black_box(wide.rotate_left(17)), black_box(!wide));
    assert!(unsafe { pair_both(before, Both(x, y)) } == x.rotate_left(5) ^ y.rotate_right(11) ^ before as u128);
    for flag in [false, true] {
        let flagged = Flagged(black_box(flag), black_box(wide ^ 3));
        assert!(unsafe { pair_flagged(before, flagged) } == before as u128 ^ if flag { wide ^ 3 } else { !(wide ^ 3) });
    }
    let tail = Tail(black_box(-(wide as i128 >> 3)), black_box(sig as u32));
    let scale = black_box(sig as i64);
    assert!(unsafe { pair_tail(tail, scale) } == Some(tail.0.wrapping_mul(scale as i128) ^ tail.1 as i128));
    assert!(unsafe { pair_tail(tail, black_box(0)) }.is_none());
    let after = black_box(wide.rotate_right(29) as i128);
    assert!(unsafe { pair_option(Some(after), scale) } == Some(after.wrapping_mul(scale as i128)));
    assert!(unsafe { pair_option(black_box(None), scale) }.is_none());
    let words = black_box(["alpha", "beta", "gamma"]);
    for (line, flag, small, mixed, tail) in [
        (Some(4_000_000_001), Flag(true, 0xfedc), Some(-7), Mixed(-2.5, 0x8000_0001), 0xff),
        (None, Flag(false, 1), None, Mixed(f64::MAX, 0), 0),
    ] {
        let expected = stack_digest(words[0], words[1], words[2], line, flag, small, mixed, tail);
        let got = unsafe { pair_stack(words[0], words[1], words[2], black_box(line), black_box(flag), black_box(small), black_box(mixed), black_box(tail)) };
        assert!(got == expected);
    }
    for seed in [0x0102_0304_0506_0708_u64, u64::MAX] {
        let s = black_box(seed).to_le_bytes();
        let (rgb, two, halves) = (Rgb(s[0], s[1], s[2]), [s[3], !s[4]], [seed as u16, (seed >> 48) as u16]);
        let (six, again, seven) = ([s[5], s[6], s[7], s[0], s[1], s[2]], Rgb(!s[0], s[7], s[3]), [s[6], s[5], s[4], s[3], s[2], s[1], !s[7]]);
        let expected = cast_digest(1, 2, 3, 4, 5, 6, seed, rgb, two, halves, six, again, s[2] ^ 0x5a, seven);
        let got = unsafe { cast_stack(1, 2, 3, 4, 5, 6, seed, black_box(rgb), black_box(two), black_box(halves), black_box(six), black_box(again), black_box(s[2] ^ 0x5a), black_box(seven)) };
        assert!(got == expected);
    }
    // x7 holds the first half. The second starts the stack area, followed by a byte and padding.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        let got = unsafe { split_pair(1, 2, 3, 4, 5, 6, 7, black_box((0xfedc, -17)), 0xab, hi) };
        assert_eq!(got, 0xfedc ^ ((-17i64 as u64) << 16) ^ (0xabu64 << 32) ^ hi);
    }
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    wide_stack::check(black_box(wide), before);
    println!("wide Rust pair interop ok");
}
