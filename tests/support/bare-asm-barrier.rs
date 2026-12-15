#![no_std]

use core::arch::asm;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn barrier_without_operands(ptr: *mut u64) {
    unsafe {
        ptr.write(11);
        asm!("/* compiler barrier */");
        ptr.write(22);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn barrier_with_output(mut x: u64) -> u64 {
    unsafe { asm!("/*{0}*/", inout(reg) x) };
    x
}
