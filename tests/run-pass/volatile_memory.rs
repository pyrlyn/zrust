// expect-stdout: [7, 7, 7, 4] [7, 7, 7, 4] [202, 202, 707, 0]
// expect-stdout: volatile memory ok

// The volatile fills and copies of a length known only at run time. zjit refuses them
// (tests/zjit-refusals/volatile_set_memory.rs), so their unit is LLVM's.

#![feature(core_intrinsics)]
#![allow(internal_features)]

use std::hint::black_box;
use std::intrinsics::{volatile_copy_memory, volatile_copy_nonoverlapping_memory, volatile_set_memory};

fn main() {
    let mut a = [1u8, 2, 3, 4];
    let mut b = [0u8; 4];
    let mut c = [0x0202u16, 0x0707, 0, 0];
    unsafe {
        volatile_set_memory(a.as_mut_ptr(), 7, black_box(3));
        volatile_copy_nonoverlapping_memory(b.as_mut_ptr(), a.as_ptr(), black_box(4));
        // The two overlap, and the count is of values and not of bytes.
        volatile_copy_memory(c.as_mut_ptr().add(1), c.as_ptr(), black_box(2));
    }
    println!("{a:?} {b:?} {c:x?}");
    println!("volatile memory ok");
}
