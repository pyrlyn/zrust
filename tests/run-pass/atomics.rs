// expect-stdout: load 7 store 9 swap 9 11
// expect-stdout: add 11 sub 16 and 13 nand 5 or -2 xor -1
// expect-stdout: max -3 4 min 4 -9 umax 200 3 umin 255 3
// expect-stdout: cas Ok(3) Err(4) weak true 77
// expect-stdout: widths 255 65535 4294967295 18446744073709551615
// expect-stdout: ptr true bool true false
// expect-stdout: threads 80000
// zjit: strict

// Every atomic intrinsic zjit turns into a call of a helper (docs/ZJIT.md, "Atomics"), at every width, with the
// orderings and the signedness that matter: what was there before, signed and unsigned minima and maxima, both
// outcomes of a compare-exchange, and a counter several threads add to at once.
use std::hint::black_box;
use std::sync::atomic::{
    fence, compiler_fence, AtomicBool, AtomicI16, AtomicI32, AtomicI64, AtomicI8, AtomicPtr, AtomicU16, AtomicU32,
    AtomicU64, AtomicU8, AtomicUsize, Ordering::*,
};
use std::sync::Arc;

static COUNTER: AtomicUsize = AtomicUsize::new(0);
const THREADS: usize = 4;
const ADDS: usize = 10_000;

fn main() {
    let a = AtomicI32::new(black_box(7));
    let loaded = a.load(Acquire);
    a.store(9, Release);
    let stored = a.load(SeqCst);
    let swapped = a.swap(11, AcqRel);
    println!("load {} store {} swap {} {}", loaded, stored, swapped, a.load(Relaxed));

    let x = AtomicI8::new(11);
    let add = x.fetch_add(5, SeqCst);
    let sub = x.fetch_sub(3, Relaxed);
    let and = x.fetch_and(0b0111, Acquire);
    let nand = x.fetch_nand(0b0011, Release);
    let or = x.fetch_or(0b0001, AcqRel);
    let xor = x.fetch_xor(0b0011, SeqCst);
    println!("add {} sub {} and {} nand {} or {} xor {}", add, sub, and, nand, or, xor);

    let s = AtomicI16::new(-3);
    let max = s.fetch_max(4, SeqCst);
    let after_max = s.load(Relaxed);
    let min = s.fetch_min(-9, SeqCst);
    let u = AtomicU8::new(200);
    let umax = u.fetch_max(255, SeqCst);
    let umin = u.fetch_min(3, SeqCst);
    println!("max {} {} min {} {} umax {} {} umin {} {}", max, after_max, min, s.load(Relaxed), umax, u.load(Relaxed), umin, u.load(Relaxed));

    let c = AtomicU64::new(3);
    let first = c.compare_exchange(3, 4, AcqRel, Acquire);
    let second = c.compare_exchange(3, 5, SeqCst, Relaxed);
    let mut weak = false;
    let w = AtomicI64::new(-1);
    while !weak {
        weak = w.compare_exchange_weak(-1, 77, AcqRel, Relaxed).is_ok();
    }
    println!("cas {:?} {:?} weak {} {}", first, second, weak, w.load(Relaxed));

    fence(SeqCst);
    compiler_fence(AcqRel);
    let b8 = AtomicU8::new(0);
    b8.fetch_sub(1, Relaxed);
    let b16 = AtomicU16::new(0);
    b16.fetch_sub(1, Relaxed);
    let b32 = AtomicU32::new(0);
    b32.fetch_sub(1, Relaxed);
    let b64 = AtomicU64::new(0);
    b64.fetch_sub(1, Relaxed);
    println!("widths {} {} {} {}", b8.load(Relaxed), b16.load(Relaxed), b32.load(Relaxed), b64.load(Relaxed));

    let mut target = 5u32;
    let p = AtomicPtr::new(std::ptr::null_mut());
    p.store(&mut target, Release);
    let same = p.load(Acquire) == &mut target as *mut u32;
    let flag = AtomicBool::new(false);
    let was = flag.swap(true, SeqCst);
    println!("ptr {} bool {} {}", same, flag.load(SeqCst), was);

    let shared = Arc::new(AtomicUsize::new(0));
    let handles: Vec<_> = (0..THREADS)
        .map(|_| {
            let shared = Arc::clone(&shared);
            std::thread::spawn(move || {
                for _ in 0..ADDS {
                    shared.fetch_add(1, Relaxed);
                    COUNTER.fetch_add(1, Relaxed);
                }
            })
        })
        .collect();
    for handle in handles {
        handle.join().unwrap();
    }
    println!("threads {}", shared.load(SeqCst) + COUNTER.load(SeqCst));
}
