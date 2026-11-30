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

/// Three bytes passed in one register: a `cast` pass mode of a 3-byte unit.
#[inline(never)]
fn reversed(bytes: [u8; 3]) -> [u8; 3] {
    [bytes[2], bytes[1], bytes[0]]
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
    println!("{} {:?} {} {} {} {}", atomic_read(), reversed(black_box([1, 2, 3])), sum, signed, unsigned, bits);
}
