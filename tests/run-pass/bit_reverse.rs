// expect-stdout: 80 1e 0 ff 1
// expect-stdout: 8000 2c48 6a 1 -32768
// expect-stdout: 80000000 1e6a2c48 3 f0f0f0f0 -2147483648
// expect-stdout: 8000000000000000 f7b3d591e6a2c48 1 -9223372036854775808 8000000000000000
// expect-stdout: 255 7 -1
// zjit: strict
// `reverse_bits` of every integer width up to 64 bits, which zjit builds from shifts and masks (`bitReverse` in
// src/codegen/zjit/body.zig), signed and unsigned, at the edges. Found missing by the generated-program differential
// tests (scripts/difftest.py), where it kept units on LLVM.
use std::hint::black_box as b;

#[inline(never)]
fn r8(x: u8) -> u8 {
    x.reverse_bits()
}

#[inline(never)]
fn r16(x: u16) -> u16 {
    x.reverse_bits()
}

#[inline(never)]
fn r32(x: u32) -> u32 {
    x.reverse_bits()
}

#[inline(never)]
fn r64(x: u64) -> u64 {
    x.reverse_bits()
}

fn main() {
    println!("{:x} {:x} {:x} {:x} {:x}", r8(b(1)), r8(b(0x78)), r8(b(0)), r8(b(0xff)), r8(b(0x80)));
    println!("{:x} {:x} {:x} {:x} {}", r16(b(1)), r16(b(0x1234)), r16(b(0x5600)), r16(b(0x8000)), b(1i16).reverse_bits());
    println!("{:x} {:x} {:x} {:x} {}", r32(b(1)), r32(b(0x12345678)), r32(b(0xc000_0000)), r32(b(0x0f0f_0f0f)), b(1i32).reverse_bits());
    println!("{:x} {:x} {:x} {} {:x}", r64(b(1)), r64(b(0x1234_5678_9abc_def0)), r64(b(1 << 63)), b(1i64).reverse_bits(), b(1usize).reverse_bits());
    println!("{} {} {}", b(-1i8).reverse_bits() as u8, b(-32i8).reverse_bits(), b(-1isize).reverse_bits());
}
