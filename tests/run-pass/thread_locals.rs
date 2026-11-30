// expect-stdout: 5
// expect-stdout: 8
// expect-stdout: zrust
// expect-stdout: zjit
// expect-stdout: 0
// expect-stdout: 3
// zjit: strict

// Thread-local statics: initial values with and without pointers in them, and their addresses.
use std::cell::Cell;

thread_local! {
    static COUNT: Cell<u32> = const { Cell::new(5) };
    static NAME: Cell<&'static str> = const { Cell::new("zrust") };
    static ZEROED: Cell<u64> = const { Cell::new(0) };
}

fn bump(by: u32) -> u32 {
    COUNT.with(|count| {
        count.set(count.get() + by);
        count.get()
    })
}

fn main() {
    println!("{}", COUNT.get());
    println!("{}", bump(3));
    println!("{}", NAME.get());
    NAME.set("zjit");
    println!("{}", NAME.get());
    println!("{}", ZEROED.get());
    ZEROED.with(|zeroed| zeroed.set(zeroed.get() + 3));
    println!("{}", ZEROED.get());
}
