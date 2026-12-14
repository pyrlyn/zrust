// Native thread-locals in JIT mode (docs/ZJIT.md, "JIT mode"): built without `-Z tls-model=emulated`, so each is a
// Mach-O TLV the runner places. Every thread starts from the initial values (initialized and zero-fill), and a value's
// destructor runs when its thread ends, before `join` returns.

use std::cell::{Cell, RefCell};

struct Noisy(u64);

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("drop {}", self.0);
    }
}

thread_local! {
    static COUNT: Cell<u64> = const { Cell::new(7) };
    static BIG: RefCell<[u64; 512]> = const { RefCell::new([3; 512]) };
    static ZERO: Cell<u64> = const { Cell::new(0) };
    static NOISY: RefCell<Option<Noisy>> = const { RefCell::new(None) };
}

#[inline(never)]
fn work(i: u64) -> u64 {
    COUNT.with(|c| c.set(c.get() + i));
    ZERO.with(|z| z.set(z.get() + 1));
    BIG.with(|b| b.borrow()[511]) + COUNT.with(Cell::get) + ZERO.with(Cell::get)
}

fn main() {
    for i in 1..=3 {
        let sum = std::thread::spawn(move || {
            NOISY.with(|n| *n.borrow_mut() = Some(Noisy(i)));
            work(i)
        })
        .join()
        .unwrap();
        println!("thread {i}: {sum}");
    }
    println!("main: {}", work(10));
}
