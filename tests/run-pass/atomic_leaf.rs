// expect-stdout: atomic leaf ok
// zjit: strict

#![feature(core_intrinsics)]
#![allow(internal_features)]

use std::hint::black_box;
use std::intrinsics::{atomic_load, atomic_store, AtomicOrdering};
use std::sync::atomic::{compiler_fence, fence, AtomicU8, AtomicI16, AtomicU32, AtomicI64, AtomicPtr, Ordering::*};

fn main() {
    let x = AtomicU8::new(black_box(0xa5));
    assert!(x.load(Relaxed) == 0xa5);
    x.store(0xff, Relaxed);
    assert!(x.load(Acquire) == 0xff);
    x.store(0x80, Release);
    assert!(x.load(SeqCst) == 0x80);
    x.store(0x42, SeqCst);
    assert!(x.load(Relaxed) == 0x42);

    let y = AtomicI16::new(black_box(-123));
    assert!(y.load(Relaxed) == -123);
    y.store(-32768, Relaxed);
    assert!(y.load(Acquire) == -32768);
    y.store(-17, Release);
    assert!(y.load(SeqCst) == -17);
    y.store(32767, SeqCst);
    assert!(y.load(Relaxed) == 32767);

    let z = AtomicU32::new(black_box(0x8000_1234));
    assert!(z.load(Relaxed) == 0x8000_1234);
    z.store(0xaabb_ccdd, Relaxed);
    assert!(z.load(Acquire) == 0xaabb_ccdd);
    z.store(0xffff_ffff, Release);
    assert!(z.load(SeqCst) == 0xffff_ffff);
    z.store(0x1020_3040, SeqCst);
    assert!(z.load(Relaxed) == 0x1020_3040);

    let w = AtomicI64::new(black_box(-123456789));
    assert!(w.load(Relaxed) == -123456789);
    w.store(i64::MIN, Relaxed);
    assert!(w.load(Acquire) == i64::MIN);
    w.store(-1, Release);
    assert!(w.load(SeqCst) == -1);
    w.store(i64::MAX, SeqCst);
    assert!(w.load(Relaxed) == i64::MAX);

    let mut left = 11u32;
    let mut right = 22u32;
    let left_ptr = &raw mut left;
    let right_ptr = &raw mut right;
    let p = AtomicPtr::new(left_ptr);
    assert!(p.load(Relaxed) == left_ptr);
    p.store(right_ptr, Release);
    assert!(p.load(Acquire) == right_ptr);

    // A naturally aligned local, touched only by these volatile atomic accesses.
    let mut storage = 0x1234u16;
    let at = &raw mut storage;
    unsafe {
        atomic_store::<u16, { AtomicOrdering::Release }, true>(at, 0xfedc);
        assert!(atomic_load::<u16, { AtomicOrdering::Acquire }, true>(at) == 0xfedc);
    }

    fence(Acquire);
    fence(Release);
    fence(AcqRel);
    fence(SeqCst);
    compiler_fence(Acquire);
    compiler_fence(Release);
    compiler_fence(AcqRel);
    compiler_fence(SeqCst);
    println!("atomic leaf ok");
}
