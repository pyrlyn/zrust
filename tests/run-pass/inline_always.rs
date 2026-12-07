// expect-stdout: 5050 0 21
// expect-stdout: 12345678 9abcdef0
// expect-stdout: Big { a: 8, b: [11, 12, 13, 14, 15], c: 3 }
// expect-stdout: 4 true (0, true) (3, true)
// expect-stdout: 5 8 10 3628800
// expect-stdout: 2 true 200
// expect-stdout: 21 18
// rustc-flags: -C debuginfo=2
// zjit: strict
#![feature(stmt_expr_attributes)]

// Calls of `#[inline(always)]` functions, whose bodies zjit lowers in place: loops and branches in the callee, results
// in a register, in two (a pair kept in two registers too), in memory and of no size, arguments moved, borrowed and spread from a closure's tuple,
// callees that call each other or themselves, a panic that unwinds out of a callee through the caller's cleanup, and
// a callee of a generic function from `core`.

use std::cell::Cell;
use std::panic::catch_unwind;

#[inline(never)]
fn opaque<T>(value: T) -> T {
    std::hint::black_box(value)
}

#[inline(always)]
fn triangle(n: u32) -> u32 {
    let mut sum = 0;
    let mut i = 0;
    while i <= n {
        sum += i;
        i += 1;
    }
    sum
}

#[inline(always)]
fn split(x: u64) -> (u32, u32) {
    ((x >> 32) as u32, x as u32)
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Big {
    a: u64,
    b: [u16; 5],
    c: i8,
}

#[inline(always)]
fn bump(mut big: Big, by: u16) -> Big {
    for slot in big.b.iter_mut() {
        *slot += by;
    }
    big.a += 1;
    big.c = -big.c;
    big
}

// A pair in and out, which zjit may keep in two registers on either side.
#[inline(always)]
fn carry(pair: (u32, bool), x: u32) -> (u32, bool) {
    let (value, overflowed) = pair.0.overflowing_add(x);
    (value, overflowed || pair.1)
}

#[inline(always)]
fn nothing(counter: &Cell<u32>) {
    counter.set(counter.get() + 1);
}

#[inline(always)]
fn outer(x: i32) -> i32 {
    inner(x) * 2
}

#[inline(always)]
fn inner(x: i32) -> i32 {
    if x < 0 { -x } else { x + 1 }
}

// Recursion: one level is lowered in place, the rest are calls.
#[inline(always)]
fn factorial(n: u64) -> u64 {
    if n <= 1 { 1 } else { n * factorial(n - 1) }
}

#[inline(always)]
fn checked_index(values: &[u8], at: usize) -> u8 {
    values[at]
}

struct Guard<'a>(&'a Cell<u32>);

impl Drop for Guard<'_> {
    fn drop(&mut self) {
        self.0.set(self.0.get() + 100);
    }
}

fn unwinds(dropped: &Cell<u32>, at: usize) -> u8 {
    let _guard = Guard(dropped);
    let values = [1u8, 2, 3];
    checked_index(&values, opaque(at))
}

fn apply<F: Fn(u32, u32) -> u32>(f: F, x: u32) -> u32 {
    f(x, x + 1)
}

fn main() {
    println!("{} {} {}", triangle(opaque(100)), triangle(opaque(0)), triangle(triangle(opaque(3))));
    let (hi, lo) = split(opaque(0x1234_5678_9abc_def0));
    println!("{:x} {:x}", hi, lo);
    let big = bump(opaque(Big { a: 7, b: [1, 2, 3, 4, 5], c: -3 }), opaque(10));
    println!("{:?}", big);
    let (wrapped, overflowed) = opaque(250u8).overflowing_add(opaque(10));
    let chained = carry(carry((opaque(u32::MAX - 1), false), 1), opaque(1));
    println!("{} {} {:?} {:?}", wrapped, overflowed, chained, carry((opaque(1), true), 2));
    let counter = Cell::new(0);
    for _ in 0..opaque(5) {
        nothing(&counter);
    }
    println!("{} {} {} {}", counter.get(), outer(opaque(-4)), outer(opaque(4)), factorial(opaque(10)));

    std::panic::set_hook(Box::new(|_| {}));
    let dropped = Cell::new(0);
    let fine = unwinds(&dropped, 1);
    let failed = catch_unwind(std::panic::AssertUnwindSafe(|| unwinds(&dropped, opaque(7)))).is_err();
    println!("{} {} {}", fine, failed, dropped.get());

    let scale = opaque(3);
    let closure = #[inline(always)]
    |x: u32, y: u32| x * scale + y;
    println!("{} {}", apply(closure, opaque(5)), (opaque(1u64)..opaque(4)).map(|x| x.wrapping_mul(3)).sum::<u64>());
}
