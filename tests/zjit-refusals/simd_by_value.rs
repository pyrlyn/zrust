// A byte-lane SIMD vector passed by value, which zjit still refuses with the name of its type: a build sends the code generator a
// placeholder for each type's name, and the shim has to put the name back into the report.
#![feature(portable_simd)]
use std::simd::Simd;

#[inline(never)]
fn double(v: Simd<u8, 16>) -> Simd<u8, 16> {
    v + v
}

fn main() {
    assert_eq!(double(Simd::splat(3)).to_array(), [6; 16]);
}
