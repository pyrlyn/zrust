// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

#![no_std]
#![no_main]

use core::panic::PanicInfo;
unsafe extern "C" { fn abort() -> !; }
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! { unsafe { abort() } }
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

#[inline(never)]
fn middle(a: [u32; 4]) -> u32 {
    let [head, xs @ .., tail] = a;
    head * 1000 + xs[0] * 100 + xs[1] * 10 + tail
}

#[inline(never)]
fn borrowed(a: &mut [u8; 4]) -> bool {
    let [head, middle @ .., tail] = a;
    middle[0] = 11;
    middle[1] = 22;
    *head == 7 && *tail == 9
}

#[inline(never)]
fn empty(a: [u16; 2]) -> usize {
    let [_, empty @ .., _] = a;
    empty.len()
}

/// `rest` is a `&[u32; 3]`: the array type of the subslice appears only behind the reference, so no local of the body
/// has it and the module names it only because the shim interns the projection's own type.
#[inline(never)]
fn behind_reference(a: &[u32; 4]) -> u32 {
    let [_, rest @ ..] = a;
    rest[0] * 100 + rest[2] * 10 + rest.len() as u32
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _: *const *const u8) -> i32 {
    if middle([one as u32, 2, 3, 4]) != 1234 { return 1; }
    let mut data = [7, 8, 0, 9];
    if !borrowed(&mut data) || data[0] != 7 || data[1] != 11 || data[2] != 22 || data[3] != 9 { return 2; }
    if empty([1, 2]) != 0 { return 3; }
    if behind_reference(&[1, 2, 3, 4]) != 243 { return 4; }
    0
}
