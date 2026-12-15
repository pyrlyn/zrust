//! Linked by stock rustc directly against a native-only generated helper object, not a mixed ZRust crate.
//! Uses the same helper ABI as the ZRust lowering. No dependency on an LLVM-generated helper implementation.
use std::sync::atomic::{AtomicU64, Ordering::*};
use std::thread;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn __zrust_atomic_xadd_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_xsub_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_xadd_64_release(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_xadd_64_acquire(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_load_64_acquire(ptr: *const u64) -> u64;
}

static COUNT: AtomicU64 = AtomicU64::new(0);
static FLAG: AtomicU64 = AtomicU64::new(0);
static PAYLOAD: AtomicU64 = AtomicU64::new(0);
const THREADS: usize = 4;
const EACH: usize = 10_000;
const TOTAL: u64 = (THREADS * EACH) as u64;

fn contention(add: bool) {
    COUNT.store(if add { 0 } else { TOTAL }, SeqCst);
    let handles: Vec<_> = (0..THREADS).map(|_| thread::spawn(move || {
        let mut old = Vec::with_capacity(EACH);
        for _ in 0..EACH {
            // Naturally aligned atomic storage; all concurrent accesses are atomic and use the same width.
            old.push(unsafe {
                if add { __zrust_atomic_xadd_64_acq_rel(COUNT.as_ptr(), 1) }
                else { __zrust_atomic_xsub_64_acq_rel(COUNT.as_ptr(), 1) }
            });
        }
        old
    })).collect();
    let mut olds: Vec<u64> = handles.into_iter().flat_map(|handle| handle.join().unwrap()).collect();
    olds.sort_unstable();
    assert_eq!(olds.len(), TOTAL as usize);
    for (i, old) in olds.into_iter().enumerate() {
        assert_eq!(old, i as u64 + if add { 0 } else { 1 });
    }
    assert_eq!(COUNT.load(SeqCst), if add { TOTAL } else { 0 });
}

fn handoff(native_release: bool) {
    // Repeated message passing between native helpers and ordinary stock Rust atomics, with an acquire
    // RMW in one direction and acquire load in the other. This exercises ordering but is not a formal model proof.
    for round in 1..=128u64 {
        FLAG.store(0, Relaxed);
        PAYLOAD.store(0, Relaxed);
        let producer = thread::spawn(move || {
            PAYLOAD.store(round, Relaxed);
            if native_release {
                assert_eq!(unsafe { __zrust_atomic_xadd_64_release(FLAG.as_ptr(), 1) }, 0);
            } else {
                FLAG.store(1, Release);
            }
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let observed = if native_release {
                unsafe { __zrust_atomic_load_64_acquire(FLAG.as_ptr()) }
            } else {
                unsafe { __zrust_atomic_xadd_64_acquire(FLAG.as_ptr(), 0) }
            };
            if observed == 1 { break; }
            assert!(Instant::now() < deadline, "handoff timed out");
            thread::yield_now();
        }
        assert_eq!(PAYLOAD.load(Relaxed), round);
        producer.join().unwrap();
    }
}

fn main() {
    contention(true);
    contention(false);
    handoff(true);
    handoff(false);
    println!("native atomic rmw contention ok");
}
