// expect-stdout: 1 0 1 0 1 0 | 0 1 1 0 0 1 | 0 1 0 1 1 0
// expect-stdout: 1 0 1 0 0 1 | 0 1 0 1 0 1
// expect-stdout: true false true
// expect-stdout: 4 overflow overflow overflow overflow overflow overflow 6
// expect-stdout: 254 overflow -128 overflow 65025 overflow
// expect-stdout: 3 out of bounds 10
// rustc-flags: -C overflow-checks=on
// zjit: strict

// Branches on a comparison or on the overflow flag of a checked operator, which zjit makes without the boolean in
// between: every condition code, signed and unsigned, narrow and wide, both ways a `switchInt` or an `assert` goes.

use std::panic::catch_unwind;

#[inline(never)]
fn opaque<T>(value: T) -> T {
    std::hint::black_box(value)
}

fn bit(c: bool) -> u8 {
    if c { 1 } else { 0 }
}

#[inline(never)]
fn compares_i32(x: i32, y: i32) -> [u8; 6] {
    [bit(x == y), bit(x != y), bit(x <= y), bit(x > y), bit(x >= y), bit(x < y)]
}

#[inline(never)]
fn compares_u8(x: u8, y: u8) -> [u8; 6] {
    let mut out = [0; 6];
    if x < y {
        out[0] = 1;
    }
    if x > y {
        out[1] = 1;
    }
    if x <= y {
        out[2] = 1;
    }
    if x >= y {
        out[3] = 1;
    }
    if x == y {
        out[4] = 1;
    }
    if x != y {
        out[5] = 1;
    }
    out
}

fn show(a: [u8; 6]) -> String {
    a.iter().map(|v| v.to_string()).collect::<Vec<_>>().join(" ")
}

fn checked<T: std::fmt::Display>(f: impl FnOnce() -> T + std::panic::UnwindSafe) -> String {
    match catch_unwind(f) {
        Ok(v) => v.to_string(),
        Err(_) => "overflow".to_string(),
    }
}

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let (a, b) = (opaque(-5i32), opaque(-5i32));
    let most_negative = opaque(i32::MIN);
    println!("{} | {} | {}", show(compares_i32(a, b)), show(compares_i32(a, opaque(7))), show(compares_i32(-1, most_negative)));
    // 200 is above 100 as a `u8`: the comparison is unsigned.
    println!("{} | {}", show(compares_u8(opaque(3), opaque(9))), show(compares_u8(opaque(200), opaque(100))));
    let p = &a as *const i32;
    let q = &b as *const i32;
    println!("{} {} {}", p == p, p == q, opaque(true) != opaque(false));

    let big = opaque(u64::MAX);
    let small = opaque(i64::MIN);
    println!(
        "{} {} {} {} {} {} {} {}",
        checked(|| opaque(2u64) + opaque(2)),
        checked(move || big + 1),
        checked(move || opaque(0u64) - 1),
        checked(move || small - 1),
        checked(move || opaque(i64::MAX) + 1),
        checked(move || big * 2),
        checked(move || small * -1),
        checked(|| opaque(2i64) * 3),
    );
    println!(
        "{} {} {} {} {} {}",
        checked(|| opaque(127u8) * 2),
        checked(|| opaque(255u8) + 1),
        checked(|| opaque(-127i8) - 1),
        checked(|| opaque(-128i8) - 1),
        checked(|| opaque(255u16) * 255),
        checked(|| opaque(i16::MIN) / -1),
    );
    let v = [1, 2, 3];
    let len = opaque(v.len());
    let i = opaque(2usize);
    println!("{} {} {}", v[i], checked(move || v[len]).replace("overflow", "out of bounds"), (0..opaque(5)).sum::<i32>());
}
