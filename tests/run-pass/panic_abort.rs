// expect-stdout: drop fail
// expect-stdout: Ok(1)
// expect-stdout: panic: failed
// expect-panic: failed
// rustc-flags: -C panic=abort
// zjit: strict

// A program that asks for panics to abort, linked with a standard library that unwinds: `catch_unwind` runs what it is
// given, and a panic ends the program before anything is dropped or caught.

use std::hint::black_box;
use std::panic;

struct Noisy(&'static str);

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("drop {}", self.0);
    }
}

#[inline(never)]
fn fail(really: bool) -> u32 {
    let _held = Noisy("fail");
    if really {
        panic!("failed");
    }
    1
}

fn main() {
    // The default hook writes to the standard error, where nothing compares what is written.
    panic::set_hook(Box::new(|info| println!("panic: {}", info.payload_as_str().unwrap_or("not a string"))));
    println!("{:?}", panic::catch_unwind(|| fail(black_box(false))));
    println!("{:?}", panic::catch_unwind(|| fail(black_box(true))));
}
