// expect-stdout: drop callback
// expect-stdout: panic: failed
// expect-stdout: drop callback
// expect-stdout: panic: panic in a function that cannot unwind
// expect-panic: panic in a function that cannot unwind
// zjit: strict

// A panic that reaches the edge of a function with the C ABI: such a function cannot unwind, so its values are dropped
// and the program is aborted.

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
    if really {
        panic!("failed");
    }
}

#[inline(never)]
extern "C" fn callback(really: bool) {
    let _held = Noisy("callback");
    fail(really);
}

fn main() {
    // The default hook writes to the standard error, where nothing compares what is written.
    panic::set_hook(Box::new(|info| println!("panic: {}", info.payload_as_str().unwrap_or("not a string"))));
    let called: extern "C" fn(bool) = black_box(callback);
    called(false);
    println!("{:?}", panic::catch_unwind(|| called(true)).is_err());
}
