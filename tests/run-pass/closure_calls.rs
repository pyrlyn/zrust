// expect-exit: 42
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

#![no_std]
#![no_main]

use core::panic::PanicInfo;

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    loop {}
}

// libcore is compiled to unwind, and on Linux its unwind tables name this function even where panics abort. `std`
// defines it; a `no_std` program that reaches libcore's panic functions has to.
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

// Too big for registers, so a closure holds it and takes it in memory.
struct Wide {
    a: u64,
    b: u64,
    c: u64,
}

fn apply<F: Fn(i32) -> i32>(f: F, n: i32) -> i32 {
    f(n)
}

fn call_twice<F: FnMut()>(f: &mut F) {
    f();
    f();
}

fn consume<F: FnOnce() -> u64>(f: F) -> u64 {
    f()
}

fn through_object(f: &dyn Fn(i32, i32) -> i32) -> i32 {
    f(3, 4)
}

fn with_wide<F: Fn(Wide, u8) -> u64>(f: F) -> u64 {
    f(Wide { a: 5, b: 6, c: 7 }, 1)
}

fn double(n: i32) -> i32 {
    n * 2
}

fn add(a: i32, b: i32) -> i32 {
    a + b
}

#[unsafe(no_mangle)]
pub extern "C" fn main() -> i32 {
    let offset = 10;
    if apply(|n| n + offset, 1) != 11 {
        return 1;
    }
    // A function is called as a closure is: with its arguments in one tuple.
    if apply(double, 4) != 8 {
        return 2;
    }
    let mut count = 0;
    call_twice(&mut || count += 1);
    if count != 2 {
        return 3;
    }
    let wide = Wide { a: 7, b: 8, c: 9 };
    if consume(move || wide.a + wide.b + wide.c) != 24 {
        return 4;
    }
    let scale = 2;
    if through_object(&|a, b| (a + b) * scale) != 14 {
        return 5;
    }
    if with_wide(|wide, extra| wide.a + wide.b + wide.c + extra as u64) != 19 {
        return 6;
    }
    let pointer: fn(i32, i32) -> i32 = add;
    if through_object(&pointer) != 7 {
        return 7;
    }
    // A closure that captures nothing is a function.
    let plain: fn(i32) -> i32 = |n| n - 1;
    if plain(1) != 0 {
        return 8;
    }
    let mut total = 0;
    let adder: &mut dyn FnMut(i32) = &mut |n| total += n;
    adder(20);
    adder(22);
    total
}
