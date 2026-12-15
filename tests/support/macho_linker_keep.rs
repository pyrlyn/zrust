#![no_std]
#![feature(used_with_arg)]

// Only the first two request linker retention. The compiler-used and ordinary
// definitions may stay in an object but must not acquire N_NO_DEAD_STRIP.
#[used(linker)]
#[unsafe(no_mangle)]
pub static ZRUST_KEEP_LINKER: u64 = 0x1020304050607080;

#[used(linker)]
#[unsafe(no_mangle)]
pub static ZRUST_KEEP_POINTER: extern "C" fn() -> u64 = ZRUST_KEEP_DEP;

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn ZRUST_KEEP_DEP() -> u64 { 42 }

#[used(compiler)]
#[unsafe(no_mangle)]
pub static ZRUST_KEEP_COMPILER: u64 = 0x1122334455667788;

#[unsafe(no_mangle)]
pub static ZRUST_KEEP_ORDINARY: u64 = 0xaabbccddeeff0011;
