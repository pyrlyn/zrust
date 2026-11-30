// rustc-flags: -C codegen-units=16
// expect-stdout: zjit to llvm 1 2
// expect-stdout: llvm to zjit 3 4
// A 128-bit integer passed after an odd number of integer registers, between a unit zjit compiles and one it refuses
// (so LLVM compiles it), in both directions. AAPCS64 would skip a register to start it on an even one; Apple's
// AArch64 does not, and both sides must agree with what rustc does.

use std::hint::black_box as bb;

mod llvm_side {
    /// `swap_bytes` makes zjit refuse this module's unit, so LLVM compiles everything in it.
    #[inline(never)]
    pub fn callee(tag: &mut u32, v: u128) -> u32 {
        *tag = tag.swap_bytes().swap_bytes();
        ((v >> 64) as u32) * 10 + (v as u32) + *tag - *tag
    }

    #[inline(never)]
    pub fn caller(v: u128) -> u32 {
        let mut tag = std::hint::black_box(7u32).swap_bytes();
        super::zjit_side::callee(&mut tag, v)
    }
}

mod zjit_side {
    #[inline(never)]
    pub fn callee(_tag: &mut u32, v: u128) -> u32 {
        ((v >> 64) as u32) * 10 + v as u32
    }

    #[inline(never)]
    pub fn caller(v: u128) -> u32 {
        let mut tag = 7u32;
        super::llvm_side::callee(&mut tag, v)
    }
}

fn main() {
    let a = zjit_side::caller(bb((1u128 << 64) | 2));
    println!("zjit to llvm {} {}", a / 10, a % 10);
    let b = llvm_side::caller(bb((3u128 << 64) | 4));
    println!("llvm to zjit {} {}", b / 10, b % 10);
}
