// expect-stdout: wide tag and popcount ok
// zjit: strict

use std::hint::black_box;

#[unsafe(no_mangle)]
#[inline(never)]
pub fn opt_u(value: u128, some: bool) -> u128 {
    let option = if some { Some(value) } else { None };
    match black_box(&option) {
        Some(n) => *n,
        None => u128::MAX,
    }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn opt_i(value: i128, some: bool) -> i128 {
    let option = if some { Some(value) } else { None };
    match black_box(&option) {
        Some(n) => *n,
        None => i128::MAX,
    }
}

#[inline(never)]
fn check(value: u128, count: u32) {
    let value = black_box(value);
    assert!(opt_u(value, black_box(true)) == value);
    assert!(opt_u(value, black_box(false)) == u128::MAX);
    assert!(opt_i(value as i128, black_box(true)) == value as i128);
    assert!(opt_i(value as i128, black_box(false)) == i128::MAX);
    assert!(value.count_ones() == count);
    assert!((value as i128).count_ones() == count);
}

fn main() {
    check(0, 0);
    check(1, 1);
    check(1 << 64, 1);
    check(1 << 127, 1);
    check(u128::MAX, 128);
    check(0x0123456789abcdef_fedcba9876543210, 64);
    check(0xffffffffffffffff_0000000000000000, 64);
    check(0x0000000000000000_ffffffffffffffff, 64);
    println!("wide tag and popcount ok");
}
