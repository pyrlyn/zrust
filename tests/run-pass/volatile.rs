// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries

// Volatile reads and writes of a scalar and of a value that lives in memory, aligned and not.

#![no_std]
#![no_main]
#![feature(core_intrinsics)]
#![allow(internal_features)]

use core::panic::PanicInfo;
use core::ptr::{read_volatile, write_volatile};
unsafe extern "C" { fn abort() -> !; }
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! { unsafe { abort() } }
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

#[derive(Clone, Copy, PartialEq)]
struct Rgb { r: u8, g: u8, b: u8 }

#[inline(never)]
fn scalar(p: *mut u32) -> u32 {
    unsafe {
        write_volatile(p, read_volatile(p) + 1);
        read_volatile(p)
    }
}

#[inline(never)]
fn aggregate(p: *mut Rgb) -> Rgb {
    unsafe {
        let mut c = read_volatile(p);
        c.g = 20;
        write_volatile(p, c);
        read_volatile(p)
    }
}

#[inline(never)]
fn unaligned(bytes: &mut [u8; 9]) -> u64 {
    let p = unsafe { bytes.as_mut_ptr().add(1) } as *mut u64;
    unsafe {
        core::intrinsics::unaligned_volatile_store(p, 0x0807_0605_0403_0201);
        core::intrinsics::unaligned_volatile_load(p)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _: *const *const u8) -> i32 {
    let mut n = 41 + one as u32 - 1;
    if scalar(&mut n) != 42 || n != 42 { return 1; }
    let mut c = Rgb { r: 1, g: 2, b: 3 };
    if aggregate(&mut c) != (Rgb { r: 1, g: 20, b: 3 }) || c.g != 20 { return 2; }
    let mut bytes = [0u8; 9];
    if unaligned(&mut bytes) != 0x0807_0605_0403_0201 || bytes[0] != 0 || bytes[1] != 1 || bytes[8] != 8 { return 3; }
    0
}
