// expect-stdout: instruction barrier ok
// zjit: strict
#![cfg_attr(target_arch = "aarch64", feature(stdarch_arm_barrier))]

use std::hint::black_box;

#[cfg(target_arch = "aarch64")]
#[unsafe(no_mangle)]
#[inline(never)]
pub fn sync_instruction_stream() {
    // The standard library only exposes the SY variant. This does not modify code
    // or privileged system state; it just executes the instruction barrier.
    unsafe { std::arch::aarch64::__isb(std::arch::aarch64::SY) }
}

fn main() {
    let mut value = black_box(3u64);
    for i in 0..8 {
        value = black_box(value + i);
        #[cfg(target_arch = "aarch64")]
        sync_instruction_stream();
        value = black_box(value * 2);
    }
    assert!(value == 1262);
    println!("instruction barrier ok");
}
