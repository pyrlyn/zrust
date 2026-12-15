// A volatile fill of memory, whose length is known only when the program runs: zjit makes single volatile accesses
// (`read_volatile`, `write_volatile`) and refuses this under `ZRUST_BACKEND=zjit` rather than calling `memset`, which
// promises nothing about its accesses.
#![feature(core_intrinsics)]
#![allow(internal_features)]
use std::hint::black_box;

fn main() {
    let mut bytes = [0u8; 16];
    unsafe { std::intrinsics::volatile_set_memory(bytes.as_mut_ptr(), 7, black_box(16)) };
    println!("{}", bytes.iter().map(|&b| b as u32).sum::<u32>());
}
