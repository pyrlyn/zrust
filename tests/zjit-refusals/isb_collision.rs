// The native private helper must not alias a user-provided symbol in the same CGU.
#![feature(stdarch_arm_barrier)]

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn __zrust_internal_isb_sy() -> u64 { 7 }

fn main() {
    assert!(__zrust_internal_isb_sy() == 7);
    unsafe { std::arch::aarch64::__isb(std::arch::aarch64::SY) }
    println!("user symbol ok");
}
