// expect-stdout: drop fail
// expect-stdout: panic: failed
// expect-stdout: drop fail
// expect-stdout: drop main
// expect-exit: 101
// zjit: strict

// A panic nothing catches unwinds out of `main`: the values on the way are dropped, and the program fails with the exit
// code the runtime has for that.

use std::hint::black_box;
use std::panic;

struct Noisy(&'static str);

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("drop {}", self.0);
    }
}

#[inline(never)]
fn fail(really: bool) {
    let _held = Noisy("fail");
    if really {
        panic!("failed");
    }
}

fn main() {
    // The default hook writes to the standard error, where nothing compares what is written.
    panic::set_hook(Box::new(|info| println!("panic: {}", info.payload_as_str().unwrap_or("not a string"))));
    let _held = Noisy("main");
    fail(black_box(false));
    fail(black_box(true));
    println!("not reached");
}
