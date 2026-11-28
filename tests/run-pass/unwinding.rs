// expect-stdout: drop inner second
// expect-stdout: drop inner first
// expect-stdout: drop element 0
// expect-stdout: drop element 1
// expect-stdout: drop outer
// expect-stdout: Ok(2)
// expect-stdout: panic: inner failed
// expect-stdout: drop inner second
// expect-stdout: drop inner first
// expect-stdout: drop element 0
// expect-stdout: drop element 1
// expect-stdout: drop outer
// expect-stdout: caught inner failed
// expect-stdout: panic: index out of bounds: the len is 3 but the index is 7
// expect-stdout: drop element
// expect-stdout: caught index out of bounds: the len is 3 but the index is 7
// expect-stdout: panic: object failed
// expect-stdout: drop object
// expect-stdout: caught object failed
// expect-stdout: panic: not a string
// expect-stdout: drop payload
// expect-stdout: caught 42
// expect-stdout: drop after the bomb
// expect-stdout: panic: bomb
// expect-stdout: drop before the bomb
// expect-stdout: caught bomb
// expect-stdout: panic: first
// expect-stdout: drop resumed
// expect-stdout: caught first again
// expect-stdout: panic: in a thread
// expect-stdout: drop thread
// expect-stdout: joined in a thread
// expect-stdout: drop inner second
// expect-stdout: drop inner first
// expect-stdout: drop element 0
// expect-stdout: drop element 1
// expect-stdout: drop outer
// expect-stdout: Ok(2)

// A panic unwinds: the values of every frame it leaves are dropped in the order they would be dropped in anyway, and
// `catch_unwind` stops it and hands over what was thrown.

use std::hint::black_box;
use std::panic;

struct Noisy(&'static str);

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("drop {}", self.0);
    }
}

struct Bomb;

impl Drop for Bomb {
    fn drop(&mut self) {
        panic!("bomb");
    }
}

trait Named {
    fn name(&self) -> &'static str;
}

impl Named for Noisy {
    fn name(&self) -> &'static str {
        self.0
    }
}

#[inline(never)]
fn inner(fail: bool) -> u32 {
    let _first = Noisy("inner first");
    let _second = Noisy("inner second");
    if fail {
        panic!("inner failed");
    }
    1
}

#[inline(never)]
fn outer(fail: bool) -> u32 {
    let _held = Noisy("outer");
    let elements = vec![Noisy("element 0"), Noisy("element 1")];
    let got = inner(fail);
    drop(elements);
    got + 1
}

#[inline(never)]
fn element(values: &[u32], index: usize) -> u32 {
    let _held = Noisy("element");
    values[index]
}

#[inline(never)]
fn through_object(object: Box<dyn Named>) -> u32 {
    panic!("{} failed", object.name());
}

fn main() {
    // The default hook writes to the standard error, where nothing compares what is written.
    panic::set_hook(Box::new(|info| println!("panic: {}", info.payload_as_str().unwrap_or("not a string"))));

    println!("{:?}", panic::catch_unwind(|| outer(black_box(false))));

    let failed = panic::catch_unwind(|| outer(black_box(true))).unwrap_err();
    println!("caught {}", failed.downcast_ref::<&str>().unwrap());

    let failed = panic::catch_unwind(|| element(&[1, 2, 3], black_box(7))).unwrap_err();
    println!("caught {}", failed.downcast_ref::<String>().unwrap());

    // The destructor of a value behind a trait object is found in its vtable.
    let failed = panic::catch_unwind(|| through_object(Box::new(Noisy("object")))).unwrap_err();
    println!("caught {}", failed.downcast_ref::<String>().unwrap());

    let failed = panic::catch_unwind(|| {
        let _held = Noisy("payload");
        panic::panic_any(black_box(42u32))
    })
    .unwrap_err();
    println!("caught {}", failed.downcast_ref::<u32>().unwrap());

    // A destructor that panics outside of a panic unwinds like anything else.
    let failed = panic::catch_unwind(|| {
        let _before = Noisy("before the bomb");
        let _bomb = Bomb;
        let _after = Noisy("after the bomb");
    })
    .unwrap_err();
    println!("caught {}", failed.downcast_ref::<&str>().unwrap());

    // What was caught is thrown again, and no hook hears of it.
    let failed = panic::catch_unwind(|| {
        let _held = Noisy("resumed");
        let first = panic::catch_unwind(|| panic!("first")).unwrap_err();
        panic::resume_unwind(first)
    })
    .unwrap_err();
    println!("caught {} again", failed.downcast_ref::<&str>().unwrap());

    let joined = std::thread::spawn(|| {
        let _held = Noisy("thread");
        panic!("in a thread")
    })
    .join();
    println!("joined {}", joined.unwrap_err().downcast_ref::<&str>().unwrap());

    println!("{:?}", panic::catch_unwind(|| outer(black_box(false))));
}
