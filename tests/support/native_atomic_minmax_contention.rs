//! Directly link native-only ARM64 minimum and maximum helpers into a stock Rust threaded test.
use std::sync::atomic::{AtomicI8, AtomicI16, AtomicI64, AtomicU8, AtomicU16, AtomicU64, Ordering::*};
use std::thread;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn __zrust_atomic_umax_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_umin_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_max_64_acq_rel(ptr: *mut i64, value: u64) -> u64;
    fn __zrust_atomic_min_64_acq_rel(ptr: *mut i64, value: u64) -> u64;
    fn __zrust_atomic_umax_64_release(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_umax_64_acquire(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_max_8_relaxed(ptr: *mut i8, value: u64) -> u64;
    fn __zrust_atomic_min_16_relaxed(ptr: *mut i16, value: u64) -> u64;
    fn __zrust_atomic_umax_16_relaxed(ptr: *mut u16, value: u64) -> u64;
    fn __zrust_atomic_umin_8_relaxed(ptr: *mut u8, value: u64) -> u64;
}

const THREADS: i64 = 4;
const EACH: i64 = 10_000;

/// Threads raise (or lower) one cell with values of their own. What a thread sees may only move one way, the values it
/// replaced are all different, and the last value is the extreme of them all: a lost update breaks one of these.
fn contend(run: impl Fn(i64) -> i64 + Copy + Send + 'static, up: bool, first: i64) {
    let handles: Vec<_> = (0..THREADS).map(|t| thread::spawn(move || {
        let mut replaced = Vec::new();
        let mut last = first;
        for i in 0..EACH {
            let step = i * THREADS + t + 1;
            let value = if up { first + step } else { first - step };
            let old = run(value);
            assert!(if up { old >= last } else { old <= last });
            if if up { old < value } else { old > value } { replaced.push(old); }
            last = old;
        }
        replaced
    })).collect();
    let mut replaced: Vec<i64> = handles.into_iter().flat_map(|h| h.join().unwrap()).collect();
    let count = replaced.len();
    replaced.sort_unstable();
    replaced.dedup();
    assert_eq!(replaced.len(), count);
}

static UNSIGNED: AtomicU64 = AtomicU64::new(0);
static SIGNED: AtomicI64 = AtomicI64::new(0);
static FLAG: AtomicU64 = AtomicU64::new(0);
static PAYLOAD: AtomicU64 = AtomicU64::new(0);

fn handoff(native_release: bool) {
    for round in 1..=128u64 {
        FLAG.store(0, Relaxed);
        PAYLOAD.store(0, Relaxed);
        let producer = thread::spawn(move || {
            PAYLOAD.store(round, Relaxed);
            if native_release {
                assert_eq!(unsafe { __zrust_atomic_umax_64_release(FLAG.as_ptr(), 1) }, 0);
            } else {
                FLAG.store(1, Release);
            }
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let observed = if native_release { FLAG.load(Acquire) }
                else { unsafe { __zrust_atomic_umax_64_acquire(FLAG.as_ptr(), 0) } };
            if observed == 1 { break; }
            assert!(Instant::now() < deadline, "handoff timed out");
            thread::yield_now();
        }
        assert_eq!(PAYLOAD.load(Relaxed), round);
        producer.join().unwrap();
    }
}

fn main() {
    let total = THREADS * EACH;
    contend(|v| unsafe { __zrust_atomic_umax_64_acq_rel(UNSIGNED.as_ptr(), v as u64) as i64 }, true, 0);
    assert_eq!(UNSIGNED.load(SeqCst), total as u64);
    contend(|v| unsafe { __zrust_atomic_umin_64_acq_rel(UNSIGNED.as_ptr(), v as u64) as i64 }, false, total);
    assert_eq!(UNSIGNED.load(SeqCst), 0);
    // Across zero, where an unsigned comparison goes the other way.
    SIGNED.store(-total / 2, SeqCst);
    contend(|v| unsafe { __zrust_atomic_max_64_acq_rel(SIGNED.as_ptr(), v as u64) as i64 }, true, -total / 2);
    assert_eq!(SIGNED.load(SeqCst), total / 2);
    contend(|v| unsafe { __zrust_atomic_min_64_acq_rel(SIGNED.as_ptr(), v as u64) as i64 }, false, total / 2);
    assert_eq!(SIGNED.load(SeqCst), -total / 2);

    // A narrow operand with other bits above it, and the old value zero-extended whatever its sign.
    let byte = AtomicI8::new(-2);
    assert_eq!(unsafe { __zrust_atomic_max_8_relaxed(byte.as_ptr(), 0xffff_ffff_ffff_ff05) }, 0xfe);
    assert_eq!(byte.load(Relaxed), 5);
    let half = AtomicI16::new(3);
    assert_eq!(unsafe { __zrust_atomic_min_16_relaxed(half.as_ptr(), 0x0000_0000_0001_fffe) }, 3);
    assert_eq!(half.load(Relaxed), -2);
    let half = AtomicU16::new(7);
    assert_eq!(unsafe { __zrust_atomic_umax_16_relaxed(half.as_ptr(), 0xffff_ffff_ffff_0006) }, 7);
    assert_eq!(half.load(Relaxed), 7);
    let byte = AtomicU8::new(0x80);
    assert_eq!(unsafe { __zrust_atomic_umin_8_relaxed(byte.as_ptr(), 0xffff_ffff_ffff_ff7f) }, 0x80);
    assert_eq!(byte.load(Relaxed), 0x7f);

    handoff(true);
    handoff(false);
    println!("native atomic minmax contention ok");
}
