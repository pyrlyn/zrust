// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

#![no_std]
#![no_main]
// Most fields here exist only to be dropped.
#![allow(dead_code)]

use core::panic::PanicInfo;

unsafe extern "C" {
    fn abort() -> !;
}

// A check that panics is a failed test, not one that hangs.
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    unsafe { abort() }
}

// libcore is compiled to unwind, and on Linux its unwind tables name this function even where panics abort. `std`
// defines it; a `no_std` program that reaches libcore's panic functions has to.
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

// Values with destructors: when they run, in which order, and when they do not.

use core::mem::ManuallyDrop;
use core::ptr;

// What the destructors have run so far, one decimal digit each.
static mut LOG: u32 = 0;

#[inline(never)]
fn note(digit: u32) {
    unsafe {
        LOG = LOG * 10 + digit;
    }
}

fn taken() -> u32 {
    unsafe {
        let log = LOG;
        LOG = 0;
        log
    }
}

struct Noisy(u32);

impl Drop for Noisy {
    fn drop(&mut self) {
        note(self.0);
    }
}

struct Pair {
    first: Noisy,
    second: Noisy,
}

struct Outer {
    inner: Noisy,
}

impl Drop for Outer {
    fn drop(&mut self) {
        note(7);
    }
}

enum Either {
    Left(Noisy),
    Right(Noisy, Noisy),
    Neither,
}

struct Stack<T> {
    items: [Option<T>; 2],
}

#[inline(never)]
fn consume(_value: Noisy) {
    note(9);
}

#[inline(never)]
fn scope() {
    let _first = Noisy(1);
    let _second = Noisy(2);
}

#[inline(never)]
fn flagged(give_away: bool) {
    let value = Noisy(4);
    if give_away {
        consume(value);
    }
    note(5);
}

#[inline(never)]
fn early(stop: bool) -> u32 {
    let _first = Noisy(1);
    if stop {
        return 0;
    }
    let _second = Noisy(2);
    1
}

#[inline(never)]
fn either(which: u32) -> Either {
    match which {
        0 => Either::Left(Noisy(1)),
        1 => Either::Right(Noisy(2), Noisy(3)),
        _ => Either::Neither,
    }
}

#[inline(never)]
fn make(digit: u32) -> Noisy {
    Noisy(digit)
}

#[inline(never)]
fn replaced() {
    let mut value = make(1);
    note(value.0 + 7);
    value = make(2);
    note(8);
    let _ = &value;
}

#[inline(never)]
fn partly() {
    let pair = Pair { first: Noisy(1), second: Noisy(2) };
    let first = pair.first;
    note(5);
    let _ = &first;
}

#[inline(never)]
fn looped(times: u32) {
    let mut index = 0;
    while index < times {
        let _each = Noisy(index + 1);
        index += 1;
    }
}

#[inline(never)]
fn option(some: bool) -> Option<Noisy> {
    if some { Some(Noisy(6)) } else { None }
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    let one = one as u32;

    scope();
    if taken() != 21 {
        return 1;
    }
    consume(Noisy(3));
    if taken() != 93 {
        return 2;
    }
    flagged(one == 1);
    if taken() != 945 {
        return 3;
    }
    flagged(one == 2);
    if taken() != 54 {
        return 4;
    }
    if early(one == 1) != 0 || taken() != 1 || early(one == 2) != 1 || taken() != 21 {
        return 5;
    }

    // Fields go in the order they are declared in, after the destructor of the value they are in.
    drop(Pair { first: Noisy(one), second: Noisy(2) });
    if taken() != 12 {
        return 6;
    }
    drop(Outer { inner: Noisy(one) });
    if taken() != 71 {
        return 7;
    }

    drop(either(one - 1));
    if taken() != 1 {
        return 8;
    }
    drop(either(one));
    if taken() != 23 {
        return 9;
    }
    drop(either(one + 1));
    if taken() != 0 {
        return 10;
    }

    drop(option(one == 1));
    if taken() != 6 {
        return 11;
    }
    drop(option(one == 2));
    let mut slot = option(one == 1);
    let inside = slot.take();
    drop(slot);
    if taken() != 0 {
        return 12;
    }
    drop(inside);
    if taken() != 6 {
        return 13;
    }

    drop([Noisy(one), Noisy(2), Noisy(3)]);
    if taken() != 123 {
        return 14;
    }
    drop((Noisy(one), 5u32, Noisy(2)));
    if taken() != 12 {
        return 15;
    }
    drop(Stack { items: [Some(Noisy(one)), None] });
    drop(Stack::<u32> { items: [Some(one), None] });
    if taken() != 1 {
        return 16;
    }

    replaced();
    if taken() != 8182 {
        return 17;
    }
    partly();
    if taken() != 512 {
        return 18;
    }
    looped(one + 2);
    if taken() != 123 {
        return 19;
    }

    // Two values of one name are two values: both live to the end of the scope, the later one goes first.
    {
        let value = make(1);
        let _ = &value;
        let value = make(2);
        let _ = &value;
    }
    if taken() != 21 {
        return 20;
    }

    // Values whose destructors are held back: nothing is dropped where these go out of use.
    let _unused = ManuallyDrop::new(Noisy(6));
    let mut kept = ManuallyDrop::new([Noisy(one), Noisy(2)]);
    if taken() != 0 {
        return 21;
    }
    // The destructor of a slice, whose pointer carries the number of elements.
    let elements: *mut [Noisy] = &mut *kept as *mut [Noisy; 2];
    unsafe {
        ptr::drop_in_place(elements);
    }
    if taken() != 12 {
        return 22;
    }
    0
}
