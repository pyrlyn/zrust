// expect-stdout: panic: first
// expect-stdout: panic: second
// expect-stdout: panic: panic in a destructor during cleanup
// expect-panic: panic in a destructor during cleanup
// zjit: strict

// A destructor that panics while a panic unwinds: there is no going on from that, and the program is aborted.

use std::hint::black_box;
use std::panic;

struct Bomb {
    armed: bool,
}

impl Drop for Bomb {
    fn drop(&mut self) {
        if self.armed {
            panic!("second");
        }
    }
}

#[inline(never)]
fn fail(really: bool) {
    let _bomb = Bomb { armed: really };
    if really {
        panic!("first");
    }
}

fn main() {
    // The default hook writes to the standard error, where nothing compares what is written.
    panic::set_hook(Box::new(|info| println!("panic: {}", info.payload_as_str().unwrap_or("not a string"))));
    fail(black_box(false));
    println!("{:?}", panic::catch_unwind(|| fail(black_box(true))).is_err());
}
