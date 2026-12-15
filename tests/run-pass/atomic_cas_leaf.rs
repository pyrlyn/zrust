// expect-stdout: atomic cas leaf ok
// zjit: strict

use std::hint::black_box;
use std::sync::atomic::{
    AtomicI8, AtomicI16, AtomicI32, AtomicI64, AtomicU8, AtomicU16, AtomicU32, AtomicU64,
    AtomicPtr, Ordering::*,
};

macro_rules! check {
    ($ty:ident, $old:expr, $new:expr, $wrong:expr) => {{
        for success in [Relaxed, Acquire, Release, AcqRel, SeqCst] {
            for failure in [Relaxed, Acquire, SeqCst] {
                let x = $ty::new(black_box($old));
                assert!(x.compare_exchange(black_box($wrong), $new, success, failure) == Err($old));
                assert!(x.load(Relaxed) == $old);
                assert!(x.compare_exchange(black_box($old), $new, success, failure) == Ok($old));
                assert!(x.load(Relaxed) == $new);
                assert!(x.compare_exchange_weak(black_box($wrong), $old, success, failure) == Err($new));
                // Stock Rust may return a spurious failure; the ZRust helper implements strong semantics.
                let mut done = false;
                for _ in 0..1000 {
                    if x.compare_exchange_weak(black_box($new), $old, success, failure) == Ok($new) {
                        done = true;
                        break;
                    }
                }
                assert!(done);
                assert!(x.load(Relaxed) == $old);
            }
        }
    }};
}

fn main() {
    check!(AtomicU8, u8::MAX, 17, 3);
    check!(AtomicI8, -1, -128, 12);
    check!(AtomicU16, u16::MAX, 17, 3);
    check!(AtomicI16, -1, -32768, 12);
    check!(AtomicU32, u32::MAX, 17, 3);
    check!(AtomicI32, -1, i32::MIN, 12);
    check!(AtomicU64, u64::MAX, 17, 3);
    check!(AtomicI64, -1, i64::MIN, 12);

    let mut a = 1;
    let mut b = 2;
    let a = &mut a as *mut i32;
    let b = &mut b as *mut i32;
    let p = AtomicPtr::new(black_box(a));
    assert!(p.compare_exchange(b, b, AcqRel, Acquire) == Err(a));
    assert!(p.compare_exchange(a, b, SeqCst, SeqCst) == Ok(a));
    assert!(p.load(Acquire) == b);
    println!("atomic cas leaf ok");
}
