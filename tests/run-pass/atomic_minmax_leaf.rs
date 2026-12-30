// expect-stdout: atomic minmax leaf ok
// zjit: strict

use std::hint::black_box;
use std::sync::atomic::{
    AtomicI8, AtomicI16, AtomicI32, AtomicI64, AtomicU8, AtomicU16, AtomicU32, AtomicU64, Ordering::*,
};

// Every pair of the values at which a signed, an unsigned or a too wide comparison would differ.
macro_rules! check {
    ($atomic:ident, $int:ident) => {{
        let values = [$int::MIN, $int::MIN + 1, !0, 0, 1, 42, $int::MAX / 2 + 1, $int::MAX - 1, $int::MAX];
        for old in values {
            for operand in values {
                for order in [Relaxed, Acquire, Release, AcqRel, SeqCst] {
                    let x = $atomic::new(black_box(old));
                    assert!(x.fetch_max(black_box(operand), order) == old);
                    assert!(x.load(Relaxed) == if old > operand { old } else { operand });
                    x.store(old, Relaxed);
                    assert!(x.fetch_min(black_box(operand), order) == old);
                    assert!(x.load(Relaxed) == if old < operand { old } else { operand });
                }
            }
        }
    }};
}

fn main() {
    check!(AtomicU8, u8);
    check!(AtomicU16, u16);
    check!(AtomicU32, u32);
    check!(AtomicU64, u64);
    check!(AtomicI8, i8);
    check!(AtomicI16, i16);
    check!(AtomicI32, i32);
    check!(AtomicI64, i64);
    println!("atomic minmax leaf ok");
}
