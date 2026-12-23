// expect-stdout: left 48 48 -128
// expect-stdout: right 1 1 -1
// expect-stdout: wrapped 6
// expect-stdout: too far true true
// zjit: strict

// The amount of a shift may be of any integer type, a 128-bit one included, whatever the type it shifts.
use std::hint::black_box;

fn left(x: u32, by: u128) -> u32 {
    x << by
}

fn left_signed(x: i64, by: i128) -> i64 {
    x << by
}

fn left_narrow(x: i8, by: u128) -> i8 {
    x << by
}

fn right(x: u64, by: i128) -> u64 {
    x >> by
}

fn right_narrow(x: u16, by: u128) -> u16 {
    x >> by
}

fn right_signed(x: i32, by: u128) -> i32 {
    x >> by
}

fn main() {
    let (a, b) = (left(black_box(3), black_box(4)), left_signed(black_box(3), black_box(4)));
    println!("left {a} {b} {}", left_narrow(black_box(1), black_box(7)));
    let (a, b) = (right(black_box(1 << 63), black_box(63)), right_narrow(black_box(1 << 15), black_box(15)));
    println!("right {a} {b} {}", right_signed(black_box(-5), black_box(31)));
    println!("wrapped {}", black_box(3u32).wrapping_shl(black_box(33)));
    // Too far by the high half of the amount alone, which only a check of all of it sees.
    let far = black_box(1u128 << 64);
    println!("too far {} {}", far >= 32, black_box(-1i128) < 0);
}
