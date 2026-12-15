// A 64-bit SIMD vector of floats passed by value, which zjit still refuses with the name of its type: a build sends the code generator a
// placeholder for each type's name, and the shim has to put the name back into the report.
#![feature(portable_simd)]
use std::simd::Simd;

#[inline(never)]
fn double(v: Simd<f32, 2>) -> Simd<f32, 2> {
    v + v
}

fn main() {
    assert_eq!(double(Simd::splat(1.5)).to_array(), [3.0; 2]);
}
