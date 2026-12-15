// expect-stdout: atomic bitwise leaf ok
// zjit: strict

use std::hint::black_box;
use std::sync::atomic::{
    AtomicI8, AtomicI16, AtomicI32, AtomicI64, AtomicU8, AtomicU16, AtomicU32, AtomicU64,
    AtomicPtr, Ordering::*,
};

macro_rules! check {
    ($ty:ident, $old:expr, $mask:expr, $new:expr) => {{
        for order in [Relaxed, Acquire, Release, AcqRel, SeqCst] {
            let x = $ty::new(black_box($old));
            assert!(x.swap(black_box($new), order) == $old);
            assert!(x.load(Relaxed) == $new);
            x.store($old, Relaxed);
            assert!(x.fetch_and(black_box($mask), order) == $old);
            assert!(x.load(Relaxed) == ($old & $mask));
            x.store($old, Relaxed);
            assert!(x.fetch_or(black_box($mask), order) == $old);
            assert!(x.load(Relaxed) == ($old | $mask));
            x.store($old, Relaxed);
            assert!(x.fetch_xor(black_box($mask), order) == $old);
            assert!(x.load(Relaxed) == ($old ^ $mask));
            x.store($old, Relaxed);
            assert!(x.fetch_nand(black_box($mask), order) == $old);
            assert!(x.load(Relaxed) == !($old & $mask));
        }
    }};
}

fn main() {
    check!(AtomicU8, 0xe5u8, 0xaau8, 0u8);
    check!(AtomicU16, 0xfe05u16, 0xaau16, 0u16);
    check!(AtomicU32, 0xfe000005u32, 0xaau32, 0u32);
    check!(AtomicU64, 0xfe00000000000005u64, 0xaau64, 0u64);
    check!(AtomicI8, -27i8, -86i8, 0i8);
    check!(AtomicI16, -27i16, -86i16, 0i16);
    check!(AtomicI32, -27i32, -86i32, 0i32);
    check!(AtomicI64, -27i64, -86i64, 0i64);
    let mut a = 1;
    let mut b = 2;
    let a = &mut a as *mut i32;
    let b = &mut b as *mut i32;
    let p = AtomicPtr::new(black_box(a));
    assert!(p.swap(black_box(b), AcqRel) == a);
    assert!(p.load(Acquire) == b);
    println!("atomic bitwise leaf ok");
}
