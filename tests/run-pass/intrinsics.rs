// expect-stdout: 3 28 5 0 128
// expect-stdout: 4 27 8
// expect-stdout: 78563412 12 1e6a2c48
// expect-stdout: [1, 1, 2, 3, 5] [7, 7, 7, 5]
// expect-stdout: true false Less
// expect-stdout: true false true false
// expect-stdout: 3 -3
// expect-stdout: 12 4 5 1 16 8 6
// expect-stdout: 7 9 5 4 5 1 -1 10
// expect-stdout: 200 9 2 -5
// expect-stdout: Ok(2) Err(3) 3 true
// expect-stdout: 30 20
// expect-stdout: 7 -7 2 4294967295

// What the integers, the pointers, the slices and the atomics of the standard library ask the code generator for by
// name: rustc has no body for these.

#![feature(core_intrinsics)]
#![allow(internal_features)]

use std::num::NonZero;
use std::sync::atomic::{AtomicI32, AtomicPtr, AtomicU32, AtomicU8, Ordering, compiler_fence, fence};

#[inline(never)]
fn opaque<T>(value: T) -> T {
    std::hint::black_box(value)
}

trait Shape {
    fn area(&self) -> u64;
}

struct Square(u64, u64);

impl Shape for Square {
    fn area(&self) -> u64 {
        self.0 * self.1
    }
}

fn bits() {
    let x = opaque(0b1000u32);
    println!("{} {} {} {} {}", x.trailing_zeros(), x.leading_zeros(), opaque(0x1fu8).count_ones(), opaque(1u64).trailing_zeros(), opaque(0u128).leading_zeros());
    let n = opaque(NonZero::new(0x10u32).unwrap());
    println!("{} {} {}", n.trailing_zeros(), n.leading_zeros(), opaque(0u8).leading_zeros());
    println!("{:x} {:x} {:x}", opaque(0x12345678u32).swap_bytes(), opaque(0x12u8).swap_bytes(), opaque(0x12345678u32).reverse_bits());
}

fn memory() {
    let mut numbers = opaque([1, 2, 3, 5, 8]);
    // The two overlap, which only `copy` allows.
    unsafe { std::ptr::copy(numbers.as_ptr(), numbers.as_mut_ptr().add(1), 4) };
    let mut bytes = opaque([1u8, 2, 3, 5]);
    unsafe { std::ptr::write_bytes(bytes.as_mut_ptr(), 7, 3) };
    println!("{numbers:?} {bytes:?}");

    let left = opaque(*b"zrust");
    println!("{} {} {:?}", left[..] == opaque(*b"zrust")[..], left[..] == opaque(*b"zrusu")[..], left[..].cmp(&opaque(*b"zrusu")[..]));

    // Arrays are compared whole: a small one as a number, a large one byte by byte.
    let small = opaque([1u8, 2, 3]);
    let large = opaque([7u64; 5]);
    println!("{} {} {} {}", small == opaque([1, 2, 3]), small == opaque([1, 2, 4]), large == opaque([7; 5]), large == opaque([7, 7, 7, 7, 8]));

    let words = opaque([0u32; 8]);
    let first = words.as_ptr();
    let fourth = unsafe { first.add(3) };
    println!("{} {}", unsafe { fourth.offset_from(first) }, unsafe { first.offset_from(fourth) });
}

fn sizes() {
    let slice: &[u32] = &opaque([1u32, 2, 3]);
    let text: &str = opaque("zrust");
    let shape: &dyn Shape = &Square(opaque(2), 3);
    println!(
        "{} {} {} {} {} {} {}",
        size_of_val(slice),
        align_of_val(slice),
        size_of_val(text),
        align_of_val(text),
        size_of_val(shape),
        align_of_val(shape),
        shape.area()
    );
}

fn atomics() {
    let counter = AtomicU32::new(opaque(5));
    counter.store(7, Ordering::Release);
    let swapped = counter.swap(9, Ordering::AcqRel);
    let subtracted = counter.fetch_sub(4, Ordering::Relaxed);
    let anded = counter.fetch_and(0b110, Ordering::SeqCst);
    let ored = counter.fetch_or(0b001, Ordering::SeqCst);
    let xored = counter.fetch_xor(0b100, Ordering::SeqCst);
    let nanded = counter.fetch_nand(0b100, Ordering::SeqCst);
    // Every bit is set by now, so the sum wraps around.
    let added = counter.fetch_add(11, Ordering::SeqCst) as i32;
    println!("{swapped} {subtracted} {anded} {ored} {xored} {nanded} {added} {}", counter.load(Ordering::Acquire));

    // 200 is the larger one only as a number without a sign, and -3 the smaller one only as a number with one.
    let unsigned = AtomicU8::new(opaque(200));
    let signed = AtomicI32::new(opaque(-3));
    unsigned.fetch_max(9, Ordering::Relaxed);
    let larger = unsigned.load(Ordering::Relaxed);
    unsigned.fetch_min(9, Ordering::Relaxed);
    signed.fetch_max(2, Ordering::Relaxed);
    let raised = signed.load(Ordering::Relaxed);
    signed.fetch_min(-5, Ordering::Relaxed);
    println!("{larger} {} {raised} {}", unsigned.load(Ordering::Relaxed), signed.load(Ordering::Relaxed));

    let value = AtomicU32::new(opaque(2));
    let taken = value.compare_exchange(2, 3, Ordering::SeqCst, Ordering::Relaxed);
    let refused = value.compare_exchange(2, 4, Ordering::AcqRel, Ordering::Acquire);
    // A weak exchange may fail for no reason, so it is asked until it has not.
    let mut seen = value.load(Ordering::Relaxed);
    while let Err(now) = value.compare_exchange_weak(seen, seen + 1, Ordering::SeqCst, Ordering::Relaxed) {
        seen = now;
    }
    fence(Ordering::SeqCst);
    compiler_fence(Ordering::Release);
    println!("{taken:?} {refused:?} {seen} {}", value.load(Ordering::Relaxed) == 4);

    let mut pair = opaque([10u32, 20, 30]);
    let pointer = AtomicPtr::new(pair.as_mut_ptr());
    // Arithmetic on a pointer takes a number and gives a pointer back.
    pointer.fetch_byte_add(8, Ordering::Relaxed);
    let third = pointer.swap(unsafe { pair.as_mut_ptr().add(1) }, Ordering::Relaxed);
    println!("{} {}", unsafe { *third }, unsafe { *pointer.load(Ordering::Relaxed) });
}

/// `exact_div` is the division of slices' lengths by the size of their elements (`ptr_offset_from` in `core`, the
/// `as_chunks` family): signed and unsigned, 64 and 32 bits.
#[inline(never)]
fn exact() {
    use std::intrinsics::exact_div;
    let (a, b): (i64, u32) = (opaque(-21), opaque(u32::MAX));
    println!("{} {} {} {}", unsafe { exact_div(opaque(21i64), 3) }, unsafe { exact_div(a, 3) }, unsafe { exact_div(opaque(12u64), 4) } - 1, unsafe { exact_div(b, 1) });
}

fn main() {
    bits();
    memory();
    sizes();
    atomics();
    exact();
}
