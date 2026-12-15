//! Directly link native-only ARM64 bitwise helpers into a stock Rust threaded test.
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering::*};
use std::thread;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn __zrust_atomic_xchg_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_xchg_64_release(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_and_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_or_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_xor_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_xor_64_acquire(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_nand_64_acq_rel(ptr: *mut u64, value: u64) -> u64;
    fn __zrust_atomic_nand_8_relaxed(ptr: *mut u8, value: u64) -> u64;
}

static CELL: AtomicU64 = AtomicU64::new(0);
static FLAG: AtomicU64 = AtomicU64::new(0);
static PAYLOAD: AtomicU64 = AtomicU64::new(0);
const THREADS: usize = 4;
const EACH: usize = 10_000;
const TOTAL: u64 = (THREADS * EACH) as u64;

fn exchange() {
    CELL.store(0, SeqCst);
    let handles: Vec<_> = (0..THREADS).map(|t| thread::spawn(move || {
        let mut old = Vec::with_capacity(EACH);
        for i in 0..EACH {
            old.push(unsafe { __zrust_atomic_xchg_64_acq_rel(CELL.as_ptr(), (t * EACH + i + 1) as u64) });
        }
        old
    })).collect();
    let mut olds: Vec<u64> = handles.into_iter().flat_map(|handle| handle.join().unwrap()).collect();
    olds.push(CELL.load(SeqCst));
    olds.sort_unstable();
    assert_eq!(olds, (0..=TOTAL).collect::<Vec<_>>());
}

fn bits(op: u8) {
    const ALL: u64 = (1 << 32) - 1;
    CELL.store(if op == 0 { ALL } else { 0 }, SeqCst);
    let handles: Vec<_> = (0..32).map(|i| thread::spawn(move || {
        let bit = 1u64 << i;
        let old = unsafe { match op {
            0 => __zrust_atomic_and_64_acq_rel(CELL.as_ptr(), !bit),
            1 => __zrust_atomic_or_64_acq_rel(CELL.as_ptr(), bit),
            _ => __zrust_atomic_xor_64_acq_rel(CELL.as_ptr(), bit),
        }};
        assert_eq!(old & bit, if op == 0 { bit } else { 0 });
        old.count_ones()
    })).collect();
    let mut old_counts: Vec<u32> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    old_counts.sort_unstable();
    assert_eq!(old_counts, if op == 0 { (1..=32).collect::<Vec<_>>() } else { (0..32).collect() });
    assert_eq!(CELL.load(SeqCst), if op == 0 { 0 } else { ALL });
}

fn nand() {
    CELL.store(0, SeqCst);
    let handles: Vec<_> = (0..THREADS).map(|_| thread::spawn(|| {
        let mut zeros = 0;
        for _ in 0..EACH {
            let old = unsafe { __zrust_atomic_nand_64_acq_rel(CELL.as_ptr(), u64::MAX) };
            assert!(old == 0 || old == u64::MAX);
            zeros += u64::from(old == 0);
        }
        zeros
    })).collect();
    assert_eq!(handles.into_iter().map(|h| h.join().unwrap()).sum::<u64>(), TOTAL/2);
    assert_eq!(CELL.load(SeqCst), 0);
    let slot = AtomicU8::new(0xff);
    assert_eq!(unsafe { __zrust_atomic_nand_8_relaxed(slot.as_ptr(), 0xffffffffffffff34) }, 0xff);
    assert_eq!(slot.load(Relaxed), 0xcb);
}

fn handoff(native_release: bool) {
    for round in 1..=128u64 {
        FLAG.store(0, Relaxed);
        PAYLOAD.store(0, Relaxed);
        let producer = thread::spawn(move || {
            PAYLOAD.store(round, Relaxed);
            if native_release {
                assert_eq!(unsafe { __zrust_atomic_xchg_64_release(FLAG.as_ptr(), 1) }, 0);
            } else {
                FLAG.store(1, Release);
            }
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let observed = if native_release { FLAG.load(Acquire) }
                else { unsafe { __zrust_atomic_xor_64_acquire(FLAG.as_ptr(), 0) } };
            if observed == 1 { break; }
            assert!(Instant::now() < deadline, "handoff timed out");
            thread::yield_now();
        }
        assert_eq!(PAYLOAD.load(Relaxed), round);
        producer.join().unwrap();
    }
}

fn main() {
    exchange();
    for op in 0..3 { bits(op); }
    nand();
    handoff(true);
    handoff(false);
    println!("native atomic bitwise contention ok");
}
