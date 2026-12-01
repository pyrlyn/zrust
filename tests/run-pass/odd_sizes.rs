// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

// Values of 3, 5, 6 and 7 bytes, which the Rust ABI passes and returns as one integer of that size (LLVM's `i24`,
// `i40`, ...) in a register of the next size up.

#![no_std]
#![no_main]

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

/// Six bytes aligned to two: an `i48`.
#[derive(Clone, Copy, PartialEq)]
struct Rgb16 {
    r: u16,
    g: u16,
    b: u16,
}

#[inline(never)]
fn reversed(bytes: [u8; 3]) -> [u8; 3] {
    [bytes[2], bytes[1], bytes[0]]
}

#[inline(never)]
fn grown(bytes: [u8; 3], last: u8) -> [u8; 5] {
    [bytes[0], bytes[1], bytes[2], last, last]
}

#[inline(never)]
fn sum5(bytes: [u8; 5]) -> u32 {
    let mut sum = 0;
    for byte in bytes {
        sum += byte as u32;
    }
    sum
}

#[inline(never)]
fn brighter(color: Rgb16, by: u16) -> Rgb16 {
    Rgb16 { r: color.r + by, g: color.g + by, b: color.b + by }
}

#[inline(never)]
fn seven(first: u8) -> [u8; 7] {
    [first, first + 1, first + 2, first + 3, first + 4, first + 5, 0xff]
}

/// Odd-sized values among other arguments, in registers of every kind.
#[inline(never)]
fn mixed(a: [u8; 3], x: f64, b: [u8; 6], n: u64, c: [u8; 5]) -> u64 {
    a[0] as u64 + x as u64 + b[5] as u64 + n + c[4] as u64
}

/// The same through a function pointer.
#[inline(never)]
fn apply(f: fn([u8; 3]) -> [u8; 3], bytes: [u8; 3]) -> [u8; 3] {
    f(bytes)
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    let one = one as u8;
    let bytes = [one, one + 1, 0xfe];
    if reversed(bytes) != [0xfe, 2, 1] {
        return 1;
    }
    if reversed(reversed(bytes)) != bytes {
        return 2;
    }
    let five = grown(bytes, 0x80);
    if five != [1, 2, 0xfe, 0x80, 0x80] || sum5(five) != 1 + 2 + 0xfe + 0x80 + 0x80 {
        return 3;
    }
    let color = brighter(Rgb16 { r: 1, g: 0x7fff, b: 0xfff0 }, one as u16);
    if color != (Rgb16 { r: 2, g: 0x8000, b: 0xfff1 }) {
        return 4;
    }
    if seven(one + 9) != [10, 11, 12, 13, 14, 15, 0xff] {
        return 5;
    }
    if mixed(bytes, 2.5, [0, 0, 0, 0, 0, 7], 100, [0, 0, 0, 0, 9]) != 1 + 2 + 7 + 100 + 9 {
        return 6;
    }
    if apply(reversed, bytes) != [0xfe, 2, 1] {
        return 7;
    }
    0
}
