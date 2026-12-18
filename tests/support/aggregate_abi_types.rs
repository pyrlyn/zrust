// C structs that rustc passes as several registers of one kind (`cast`), shared by the callee and the caller.

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct F1(pub f32);
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct D1(pub f64);
// Two floating-point registers on AArch64, the two halves of one on x86-64.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct F2(pub f32, pub f32);

#[cfg(target_arch = "aarch64")]
mod several {
    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq)]
    pub struct F3(pub f32, pub f32, pub f32);
    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq)]
    pub struct D2(pub f64, pub f64);
    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq)]
    pub struct D4(pub f64, pub [f64; 2], pub f64);
    // `[2 x i64]`: the second word holds four bytes of the value and four that belong to no one.
    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq)]
    pub struct Twelve(pub u32, pub u32, pub u32);
    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq)]
    pub struct Two(pub u64, pub u32);
}
#[cfg(target_arch = "aarch64")]
pub use several::*;
