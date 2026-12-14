// expect-stdout: pairs 4294967297 340282366920938463463374607431768211455 -170141183460469231731687303715884105728 18446744073709551617 1
// expect-stdout: saturating -170141183460469231731687303715884105728 340282366920938463463374607431768211455 170141183460469231731687303715884105727 0 -170141183460469231731687303715884105724
// expect-stdout: bits 1 127 0 128 64 63 64 0 128 1
// expect-stdout: casts -2 2 0 170141183460469231731687303715884105727 -170141183460469231731687303715884105728 0 340282366920938463463374607431768211455 0 16777216 -170141183460469231731687303715884105728
// zjit: strict

// 128-bit integers in Rust ABI scalar pairs with either half wide, and the intrinsics and casts of them that zjit used
// to refuse: saturating arithmetic, leading and trailing zeros, bit reversal, and floats cast to them. Every signature
// fits the six argument registers of x86-64, where zjit still refuses a wide pair on the stack.
use std::hint::black_box;

#[derive(Copy, Clone)]
struct Both(u128, u128);
#[derive(Copy, Clone)]
struct Flagged(bool, u128);
#[derive(Copy, Clone)]
struct Tail(i128, u32);

#[inline(never)]
fn option(x: Option<i128>) -> u128 {
    x.map(|x| x as u128).unwrap_or(1)
}

#[inline(never)]
fn unsigned(y: Option<u128>) -> u128 {
    y.map(|y| y.rotate_left(32)).unwrap_or(2)
}

#[inline(never)]
fn both(before: u64, pair: Both, after: u8) -> u128 {
    pair.0.wrapping_add(pair.1) ^ before as u128 ^ after as u128
}

#[inline(never)]
fn flagged(pair: Flagged) -> i128 {
    if pair.0 { pair.1 as i128 } else { !(pair.1 as i128) }
}

#[inline(never)]
fn tail(pair: Tail, after: Option<i64>) -> u128 {
    (pair.0 as u128).wrapping_add(pair.1 as u128).wrapping_add(after.unwrap_or(0) as u128)
}

#[inline(never)]
fn checked(x: u128, y: u128) -> Option<u128> {
    x.checked_add(y).map(|sum| sum.count_ones() as u128)
}

#[inline(never)]
fn pairs() {
    let one = option(black_box(None)) ^ unsigned(black_box(Some(1)));
    let all = both(black_box(0), black_box(Both(u128::MAX - 7, 7)), black_box(0));
    let min = flagged(black_box(Flagged(false, i128::MAX as u128)));
    let tailed = tail(black_box(Tail(1 << 64, 1)), black_box(None));
    let none = checked(black_box(u128::MAX), black_box(1)).is_none() as u8;
    assert!(checked(black_box(3), black_box(4)) == Some(3));
    assert!(tail(black_box(Tail(-1, 1)), black_box(Some(5))) == 5);
    assert!(flagged(black_box(Flagged(true, 9))) == 9);
    // The same pairs through a function pointer and a closure called through `dyn Fn`.
    let through: fn(u64, Both, u8) -> u128 = black_box(both);
    assert!(through(black_box(1), Both(2, 3 << 64), black_box(4)) == (2 | 3 << 64) ^ 5);
    let offset = black_box(7u128 << 70);
    let shifted: &dyn Fn(Tail) -> u128 = &|pair| tail(pair, Some(3)) ^ offset;
    assert!(black_box(shifted)(Tail(1, 2)) == 6 ^ offset);
    assert!(option(black_box(Some(-9))) == -9i128 as u128);
    println!("pairs {one} {all} {min} {tailed} {none}");
}

#[inline(never)]
fn saturating() {
    let a = black_box(i128::MIN + 5).saturating_sub(black_box(9));
    let b = black_box(u128::MAX - 1).saturating_add(black_box(3));
    let c = black_box(i128::MAX - 1).saturating_add(black_box(i128::MAX));
    let d = black_box(5u128).saturating_sub(black_box(6));
    let e = black_box(i128::MIN + 5).saturating_add(black_box(-1));
    assert!(black_box(i128::MAX).saturating_sub(black_box(-1)) == i128::MAX);
    assert!(black_box(i128::MIN).saturating_add(black_box(i128::MIN)) == i128::MIN);
    assert!(black_box(7u128).saturating_add(black_box(8)) == 15);
    println!("saturating {a} {b} {c} {d} {e}");
}

#[inline(never)]
fn bits() {
    let x = black_box(1u128 << 126);
    let y = black_box(1i128);
    let zero = black_box(0u128);
    println!(
        "bits {} {} {} {} {} {} {} {} {} {}",
        x.leading_zeros(),
        y.leading_zeros(),
        black_box(-1i128).leading_zeros(),
        zero.leading_zeros(),
        black_box(u64::MAX as u128).leading_zeros(),
        black_box(1u128 << 63).trailing_zeros(),
        black_box(1u128 << 64).trailing_zeros(),
        black_box(3i128).trailing_zeros(),
        zero.trailing_zeros(),
        black_box(1u128 << 127).reverse_bits(),
    );
    assert!(black_box(0x0123_4567_89ab_cdefu128).reverse_bits() == 0xf7b3_d591_e6a2_c480u128 << 64);
    assert!(black_box(i128::MIN).reverse_bits() == 1);
    assert!(black_box(1u128 << 100).trailing_zeros() == 100 && black_box(1u128 << 100).leading_zeros() == 27);
    // The narrow counts now share the helpers.
    assert!(black_box(1u8).leading_zeros() == 7 && black_box(0u8).leading_zeros() == 8 && black_box(0u16).trailing_zeros() == 16);
    assert!(black_box(-1i32).leading_zeros() == 0 && black_box(0u64).trailing_zeros() == 64 && black_box(0u64).leading_zeros() == 64);
}

#[inline(never)]
fn casts() {
    let big = black_box(1e40f64);
    println!(
        "casts {} {} {} {} {} {} {} {} {} {}",
        black_box(-2.5f64) as i128,
        black_box(2.9f32) as u128,
        black_box(f64::NAN) as i128,
        big as i128,
        -big as i128,
        black_box(-0.9f64) as u128,
        black_box(f32::INFINITY) as u128,
        black_box(-1.0f64) as u128,
        black_box(16777216.0f32) as i128,
        black_box(-170141183460469231731687303715884105728.0f64) as i128,
    );
    assert!(black_box(f32::NAN) as u128 == 0 && black_box(f64::NEG_INFINITY) as i128 == i128::MIN);
    assert!(black_box(1.8446744073709552e19f64) as u128 == 1 << 64);
    assert!(black_box(-9.223372036854775808e18f64) as i128 == i64::MIN as i128);
    // Just below 2^128 and 2^127, still in range.
    assert!(black_box(3.4028235e38f32) as u128 == 340282346638528859811704183484516925440);
    assert!(black_box(1.7014118346046921e38f64) as i128 == 170141183460469212842221372237303250944);
}

fn main() {
    pairs();
    saturating();
    bits();
    casts();
}
