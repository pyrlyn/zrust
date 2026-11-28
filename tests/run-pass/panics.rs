// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries -C overflow-checks=on -C debug-assertions=off

#![no_std]
#![no_main]

// Panics: every one has to reach the panic handler with the message and the location stock rustc gives it.
//
// A panic ends the process, so each one happens in a child process of its own. The handler compares what it is
// given with what the code said to expect just before it panicked, and the exit code of the child is the verdict.
//
// Debug assertions are off because `core::fmt` checks its own preconditions with them on, through an intrinsic
// (`ctpop`) zrust does not have yet. The overflow checks the cases below need are asked for by name.

use core::fmt::{self, Write};
use core::panic::PanicInfo;

unsafe extern "C" {
    fn exit(code: i32) -> !;
    fn fork() -> i32;
    fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
}

struct Expected {
    message: &'static str,
    line: u32,
}

static mut EXPECTED: Expected = Expected { message: "", line: 0 };

fn expect(message: &'static str, line: u32) {
    unsafe {
        EXPECTED = Expected { message, line };
    }
}

struct Buffer {
    bytes: [u8; 96],
    len: usize,
}

impl Write for Buffer {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        let text = text.as_bytes();
        let mut index = 0;
        while index < text.len() {
            if self.len == self.bytes.len() {
                return Err(fmt::Error);
            }
            self.bytes[self.len] = text[index];
            self.len += 1;
            index += 1;
        }
        Ok(())
    }
}

fn same(buffer: &Buffer, text: &str) -> bool {
    let text = text.as_bytes();
    if buffer.len != text.len() {
        return false;
    }
    let mut index = 0;
    while index < text.len() {
        if buffer.bytes[index] != text[index] {
            return false;
        }
        index += 1;
    }
    true
}

#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
    let expected = unsafe { &*&raw const EXPECTED };
    let mut buffer = Buffer { bytes: [0; 96], len: 0 };
    let written = write!(buffer, "{}", info.message()).is_ok();
    let located = match info.location() {
        Some(location) => location.line() == expected.line,
        None => false,
    };
    let code = if !located {
        3
    } else if !written || !same(&buffer, expected.message) {
        4
    } else {
        0
    };
    unsafe { exit(code) }
}

// libcore is compiled to unwind, and on Linux its unwind tables name this function even where panics abort. `std`
// defines it; a `no_std` program that reaches libcore's panic functions has to.
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

/// Whether `case` panics the way it said it would.
#[inline(never)]
fn dies(case: fn(u32) -> u32, one: u32) -> bool {
    unsafe {
        let child = fork();
        if child == 0 {
            case(one);
            // It did not panic at all.
            exit(2);
        }
        let mut status = -1;
        child > 0 && waitpid(child, &mut status, 0) == child && status == 0
    }
}

#[inline(never)]
fn bounds(one: u32) -> u32 {
    let values = [one, 2, 3];
    expect("index out of bounds: the len is 3 but the index is 5", line!() + 1);
    values[one as usize + 4]
}

#[inline(never)]
fn slice_bounds(one: u32) -> u32 {
    let values: &[u32] = &[one, 2];
    expect("index out of bounds: the len is 2 but the index is 2", line!() + 1);
    values[one as usize + 1]
}

#[inline(never)]
fn add(one: u32) -> u32 {
    expect("attempt to add with overflow", line!() + 1);
    one + u32::MAX
}

#[inline(never)]
fn subtract(one: u32) -> u32 {
    expect("attempt to subtract with overflow", line!() + 1);
    one - 2
}

#[inline(never)]
fn multiply(one: u32) -> u32 {
    expect("attempt to multiply with overflow", line!() + 1);
    (one as i64 * i64::MAX * 2) as u32
}

#[inline(never)]
fn negate(one: u32) -> u32 {
    expect("attempt to negate with overflow", line!() + 1);
    (-(i32::MIN + 1 - one as i32)) as u32
}

#[inline(never)]
fn shift(one: u32) -> u32 {
    expect("attempt to shift left with overflow", line!() + 1);
    one << (one + 31)
}

#[inline(never)]
fn divide(one: u32) -> u32 {
    expect("attempt to divide by zero", line!() + 1);
    7 / (one - 1)
}

#[inline(never)]
fn remainder(one: u32) -> u32 {
    expect("attempt to calculate the remainder with a divisor of zero", line!() + 1);
    7 % (one - 1)
}

#[inline(never)]
fn divide_overflow(one: u32) -> u32 {
    expect("attempt to divide with overflow", line!() + 1);
    (i32::MIN / -(one as i32)) as u32
}

#[inline(never)]
fn explicit(one: u32) -> u32 {
    if one == 1 {
        expect("stop", line!() + 1);
        panic!("stop");
    }
    one
}

#[inline(never)]
fn formatted(one: u32) -> u32 {
    if one == 1 {
        expect("stop at 1 of 255", line!() + 1);
        panic!("stop at {} of {}", one, u8::MAX);
    }
    one
}

// The location of a panic in a function that tracks its caller is the place the function is called from.
#[inline(never)]
fn unwrapped(one: u32) -> u32 {
    let value = if one == 1 { None } else { Some(one) };
    expect("called `Option::unwrap()` on a `None` value", line!() + 1);
    value.unwrap()
}

#[inline(never)]
fn expected(one: u32) -> u32 {
    let value: Result<u32, u8> = if one == 1 { Err(7) } else { Ok(one) };
    expect("no number: 7", line!() + 1);
    value.expect("no number")
}

#[track_caller]
#[inline(never)]
fn must(value: Option<u32>) -> u32 {
    value.unwrap()
}

#[track_caller]
#[inline(never)]
fn element(values: &[u32], index: usize) -> u32 {
    values[index]
}

#[track_caller]
#[inline(never)]
fn through(values: &[u32], index: usize) -> u32 {
    element(values, index) + 1
}

#[inline(never)]
fn tracked(one: u32) -> u32 {
    expect("called `Option::unwrap()` on a `None` value", line!() + 1);
    must(if one == 1 { None } else { Some(one) })
}

#[inline(never)]
fn tracked_assertion(one: u32) -> u32 {
    expect("index out of bounds: the len is 1 but the index is 1", line!() + 1);
    element(&[one], one as usize)
}

#[inline(never)]
fn tracked_twice(one: u32) -> u32 {
    expect("index out of bounds: the len is 1 but the index is 3", line!() + 1);
    through(&[one], one as usize + 2)
}

// A function pointer cannot pass a location, so what it points at is a shim, and the location is the function.
const POINTED_AT: u32 = line!() + 3;
#[track_caller]
#[inline(never)]
fn pointed_at(value: Option<u32>) -> u32 {
    value.unwrap()
}

#[inline(never)]
fn pointed(one: u32) -> u32 {
    let function: fn(Option<u32>) -> u32 = pointed_at;
    expect("called `Option::unwrap()` on a `None` value", POINTED_AT);
    function(if one == 1 { None } else { Some(one) })
}

trait Source {
    #[track_caller]
    fn take(&self, index: usize) -> u32;
}

impl Source for [u32; 2] {
    fn take(&self, index: usize) -> u32 {
        self[index]
    }
}

#[inline(never)]
fn object(one: u32) -> u32 {
    let source: &dyn Source = &[one, 2];
    expect("index out of bounds: the len is 2 but the index is 3", line!() + 1);
    source.take(one as usize + 2)
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    let one = one as u32;
    let cases: [fn(u32) -> u32; 20] = [
        bounds,
        slice_bounds,
        add,
        subtract,
        multiply,
        negate,
        shift,
        divide,
        remainder,
        divide_overflow,
        explicit,
        formatted,
        unwrapped,
        expected,
        tracked,
        tracked_assertion,
        tracked_twice,
        pointed,
        object,
        // The last one does not panic, and is not taken for one that does.
        explicit,
    ];
    let mut index = 0;
    while index < cases.len() - 1 {
        if !dies(cases[index], one) {
            return index as i32 + 1;
        }
        index += 1;
    }
    if dies(cases[index], one + 1) {
        return 100;
    }
    0
}
