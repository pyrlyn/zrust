// expect-stdout: atomic rmw leaf ok
// zjit: strict

use std::hint::black_box;
use std::sync::atomic::{AtomicI8, AtomicI16, AtomicI32, AtomicI64, AtomicU8, AtomicU16, AtomicU32, AtomicU64, Ordering::*};

// All five orderings, signed and unsigned wraparound, and the old-value contract of fetch_add/sub.
macro_rules! check {
    ($ty:ident, $max:expr, $min:expr) => {{
        for order in [Relaxed, Acquire, Release, AcqRel, SeqCst] {
            let x = $ty::new(black_box($max));
            assert!(x.fetch_add(black_box(1), order) == $max);
            assert!(x.load(Relaxed) == $min);
            assert!(x.fetch_sub(black_box(1), order) == $min);
            assert!(x.load(Relaxed) == $max);
        }
    }};
}

fn main() {
    check!(AtomicU8, u8::MAX, 0);
    check!(AtomicI8, i8::MAX, i8::MIN);
    check!(AtomicU16, u16::MAX, 0);
    check!(AtomicI16, i16::MAX, i16::MIN);
    check!(AtomicU32, u32::MAX, 0);
    check!(AtomicI32, i32::MAX, i32::MIN);
    check!(AtomicU64, u64::MAX, 0);
    check!(AtomicI64, i64::MAX, i64::MIN);

    // Narrow signed operands have sign-extended ABI registers; only the access width participates.
    let x = AtomicI16::new(black_box(-12));
    assert!(x.fetch_add(black_box(-9), AcqRel) == -12);
    assert!(x.fetch_sub(black_box(-1), Release) == -21);
    assert!(x.load(Acquire) == -20);
    let wide = AtomicU64::new(black_box(42));
    assert!(wide.load(Acquire) == 42); // for the standalone helper contention fixture, too
    println!("atomic rmw leaf ok");
}
