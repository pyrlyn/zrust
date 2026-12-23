// A program with something zjit refuses in several functions, and two such things in one, for the report of every
// refusal (`ZRUST_ZJIT_VERBOSE=2`, docs/ZJIT.md). LLVM compiles the unit, so the program still runs.
use std::hint::black_box;
use std::sync::atomic::{AtomicUsize, Ordering};

static COUNTER: AtomicUsize = AtomicUsize::new(1);

/// An atomic read: the intrinsic `atomic_load`.
#[inline(never)]
fn atomic_read() -> usize {
    COUNTER.load(Ordering::Acquire)
}

/// A pointer moved with wrapping arithmetic: the intrinsic `arith_offset`, in `core`'s `wrapping_offset`.
#[inline(never)]
fn moved(bytes: &[u8; 3], by: isize) -> u8 {
    unsafe { *bytes.as_ptr().wrapping_offset(by) }
}

/// The intrinsic `saturating_add`, in `core`'s `u8::saturating_add`.
#[inline(never)]
fn saturated(a: u8, b: u8) -> u8 {
    a.saturating_add(b)
}

/// Two refusals in one body: floats cast to 128-bit integers, signed and unsigned.
#[inline(never)]
fn two_refusals(x: f64, y: f64) -> (i128, u128) {
    (x as i128, y as u128)
}

/// The bits of a 128-bit integer counted: the intrinsic `ctpop`, which zjit builds for 64 bits at most.
#[inline(never)]
fn ones(x: u128) -> u32 {
    x.count_ones()
}

fn main() {
    let (signed, unsigned) = two_refusals(black_box(-3.5), black_box(7.9));
    let sum = saturated(black_box(200), black_box(100));
    let bits = ones(black_box(u128::MAX - 1));
    println!("{} {} {} {} {} {}", atomic_read(), moved(&black_box([1, 2, 3]), black_box(2)), sum, signed, unsigned, bits);
}
