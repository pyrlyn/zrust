//! Directly link the generated helper object to a stock Rust harness; exercise old-value and ordering semantics.
use std::sync::atomic::{AtomicU64, Ordering::*};
use std::thread;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn __zrust_atomic_cxchg_64_acq_rel_acquire(ptr: *mut u64, expected: u64, new: u64) -> u64;
    fn __zrust_atomic_cxchgweak_64_relaxed_relaxed(ptr: *mut u64, expected: u64, new: u64) -> u64;
    fn __zrust_atomic_cxchg_64_release_relaxed(ptr: *mut u64, expected: u64, new: u64) -> u64;
    fn __zrust_atomic_cxchg_64_relaxed_acquire(ptr: *mut u64, expected: u64, new: u64) -> u64;
    fn __zrust_atomic_cxchgweak_8_relaxed_seq_cst(ptr: *mut u8, expected: u64, new: u64) -> u64;
}

static COUNT: AtomicU64 = AtomicU64::new(0);
static FLAG: AtomicU64 = AtomicU64::new(0);
static PAYLOAD: AtomicU64 = AtomicU64::new(0);
const THREADS: usize = 4;
const EACH: usize = 10_000;
const TOTAL: u64 = (THREADS * EACH) as u64;

fn contention(weak: bool) {
    COUNT.store(0, SeqCst);
    let handles: Vec<_> = (0..THREADS).map(|_| thread::spawn(move || {
        let mut old = Vec::with_capacity(EACH);
        for _ in 0..EACH {
            let deadline = Instant::now() + Duration::from_secs(5);
            let mut expected = COUNT.load(Relaxed);
            loop {
                let observed = unsafe {
                    if weak { __zrust_atomic_cxchgweak_64_relaxed_relaxed(COUNT.as_ptr(), expected, expected + 1) }
                    else { __zrust_atomic_cxchg_64_acq_rel_acquire(COUNT.as_ptr(), expected, expected + 1) }
                };
                if observed == expected {
                    old.push(observed);
                    break;
                }
                expected = observed;
                assert!(Instant::now() < deadline, "CAS retry timed out");
            }
        }
        old
    })).collect();
    let mut olds: Vec<u64> = handles.into_iter().flat_map(|handle| handle.join().unwrap()).collect();
    olds.sort_unstable();
    assert_eq!(olds, (0..TOTAL).collect::<Vec<_>>());
    assert_eq!(COUNT.load(SeqCst), TOTAL);
}

fn narrow_abi() {
    // Exercise raw ABI upper bits regardless of how Rust's lowering happens to extend signed values.
    let slot = std::sync::atomic::AtomicU8::new(0xff);
    unsafe {
        assert_eq!(__zrust_atomic_cxchgweak_8_relaxed_seq_cst(slot.as_ptr(), u64::MAX, 0x1234), 0xff);
        assert_eq!(slot.load(Relaxed), 0x34);
        assert_eq!(__zrust_atomic_cxchgweak_8_relaxed_seq_cst(slot.as_ptr(), 0x1233, 0), 0x34);
        assert_eq!(slot.load(Relaxed), 0x34);
    }
}

fn handoff(native_release: bool) {
    for round in 1..=128u64 {
        FLAG.store(0, Relaxed);
        PAYLOAD.store(0, Relaxed);
        let producer = thread::spawn(move || {
            PAYLOAD.store(round, Relaxed);
            if native_release {
                assert_eq!(unsafe { __zrust_atomic_cxchg_64_release_relaxed(FLAG.as_ptr(), 0, 1) }, 0);
            } else {
                FLAG.store(1, Release);
            }
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let observed = if native_release {
                FLAG.load(Acquire)
            } else {
                // Deliberately fail: acquire on the indicated failure path must observe the payload.
                unsafe { __zrust_atomic_cxchg_64_relaxed_acquire(FLAG.as_ptr(), 2, 3) }
            };
            if observed == 1 { break; }
            assert!(Instant::now() < deadline, "handoff timed out");
            thread::yield_now();
        }
        assert_eq!(PAYLOAD.load(Relaxed), round);
        assert_eq!(FLAG.load(Relaxed), 1);
        producer.join().unwrap();
    }
}

fn main() {
    narrow_abi();
    contention(false);
    contention(true);
    handoff(true);
    handoff(false);
    println!("native atomic cas contention ok");
}
