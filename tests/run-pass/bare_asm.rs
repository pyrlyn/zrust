// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

// Inline assembly whose template is only comments, as zmij hides values from the optimiser with: every output takes
// the value of its input, whichever code generator compiles it.

#![no_std]
#![no_main]

use core::arch::asm;
use core::panic::PanicInfo;
unsafe extern "C" { fn abort() -> !; }
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! { unsafe { abort() } }
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

#[inline(never)]
fn barrier(mut x: u64) -> u64 {
    unsafe { asm!("/*{0}*/", inout(reg) x) };
    x + 1
}

/// Each output is the other operand's place, so the inputs have to be read before either output is written.
#[inline(never)]
fn crossed(a: u64, b: u64) -> (u64, u64) {
    let (mut x, mut y) = (a, b);
    unsafe { asm!("/* {0} {1} */", inout(reg) x => y, inout(reg) y => x) };
    (x, y)
}

#[inline(never)]
fn input_only(p: *const u8) -> usize {
    unsafe { asm!("  /*{0}*/  /* and another */", in(reg) p, options(nostack)) };
    p as usize & 1
}

#[cfg(target_arch = "aarch64")]
#[inline(never)]
fn vector(lanes: [u32; 4]) -> [u32; 4] {
    use core::arch::aarch64::uint32x4_t;
    let mut v: uint32x4_t = unsafe { core::mem::transmute(lanes) };
    unsafe { asm!("/*{:v}*/", inout(vreg) v) };
    unsafe { core::mem::transmute(v) }
}

#[cfg(not(target_arch = "aarch64"))]
fn vector(lanes: [u32; 4]) -> [u32; 4] { lanes }

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _: *const *const u8) -> i32 {
    if barrier(one as u64 + 40) != 42 { return 1; }
    if crossed(1, 2) != (2, 1) { return 2; }
    let byte = 0u8;
    let _ = input_only(&byte);
    if vector([one as u32, 2, 3, 4]) != [1, 2, 3, 4] { return 3; }
    0
}
