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
    println!("wide Rust pair interop ok");
}
