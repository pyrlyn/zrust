// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

// Volatile reads and writes of scalars, of a pair, and of values that live in memory (small and larger than an inline
// copy), aligned and not.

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

#[inline(never)]
fn kinds(flag: *mut bool, x: *mut f64, pair: *mut (u32, u16)) -> bool {
    unsafe {
        write_volatile(flag, !read_volatile(flag));
        write_volatile(x, read_volatile(x) * 2.0);
        let (a, b) = read_volatile(pair);
        write_volatile(pair, (b as u32, a as u16));
        read_volatile(flag)
    }
}

#[inline(never)]
fn wide(p: *mut [u64; 25]) -> u64 {
    unsafe {
        let mut a = read_volatile(p);
        a[24] = a[0] + a[23];
        write_volatile(p, a);
        // A 128-bit integer, in memory as two halves, through an address aligned to 8 bytes only.
        read_volatile(p)[24] + core::intrinsics::unaligned_volatile_load(p as *const u128) as u64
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
    let (mut flag, mut x, mut pair) = (false, 1.25f64, (7u32, 9u16));
    if !kinds(&mut flag, &mut x, &mut pair) || !flag || x != 2.5 || pair != (9, 7) { return 4; }
    let mut big = [0u64; 25];
    for (i, v) in big.iter_mut().enumerate() { *v = i as u64 + one as u64; }
    if wide(&mut big) != 25 + 1 || big[24] != 25 { return 5; }
    let mut w: u128 = 1 << 100 | one as u128;
    unsafe { write_volatile(&mut w, read_volatile(&w) + 1) };
    if w != 1 << 100 | 2 { return 6; }
    0
}
