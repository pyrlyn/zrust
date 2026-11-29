// expect-stdout: 255 0 -128 100
// expect-stdout: 4096 true
// expect-stdout: [0, -1, 0, -1] 10 [10, 2, 14, 4] 30 [4, 3, 2, 1] [7, 7, 7, 7] [1.0, 2.0, 3.0, 4.0]
// expect-stdout: 9
// expect-stdout: answer=42 pi=3.14
// expect-stdout: Err(7) [Some(1), Some(2)]
// expect-stdout: true false true
// expect-stdout: 3 16 8 5
// expect-stdout: 0
// expect-stdout: Ready(15)
// expect-stdout: 6
// rustc-flags: --edition 2024

// What tokio's test build asks of the code generator besides the programs before it: saturating arithmetic, SIMD
// vectors and LLVM intrinsics, a call of a C-variadic function, a constructor of another crate used as a function,
// comparisons of wide pointers, the size of a struct that ends with an unsized field and a trait object that other
// fields come before, `mem::zeroed`, an async function, and a call of a boxed `FnOnce`.

#![feature(portable_simd, ptr_mask)]

use std::fmt::Debug;
use std::future::Future;
use std::hint::black_box;
use std::path::Path;
use std::pin::pin;
use std::simd::cmp::SimdPartialEq;
use std::simd::num::SimdInt;
#[cfg(not(target_arch = "aarch64"))]
use std::simd::num::SimdUint;
use std::simd::{Select, Simd, simd_swizzle};
use std::task::{Context, Poll, Waker};

unsafe extern "C" {
    fn snprintf(buffer: *mut u8, size: usize, format: *const u8, ...) -> i32;
}

struct Tail<T: ?Sized> {
    head: u8,
    tail: T,
}

async fn add(a: u32, b: u32) -> u32 {
    std::future::ready(()).await;
    a + b
}

async fn sum(values: Vec<u32>) -> u32 {
    let mut total = 0;
    for value in values {
        total = add(total, value).await;
    }
    total
}

#[cfg(target_arch = "aarch64")]
fn largest(bytes: [u8; 16]) -> u8 {
    // An LLVM intrinsic, called through `core::arch`.
    unsafe { std::arch::aarch64::vmaxvq_u8(std::mem::transmute::<[u8; 16], std::arch::aarch64::uint8x16_t>(bytes)) }
}

#[cfg(not(target_arch = "aarch64"))]
fn largest(bytes: [u8; 16]) -> u8 {
    Simd::from_array(bytes).reduce_max()
}

// The comparisons of wide pointers below compare what the pointers carry too, which is the point.
#[allow(ambiguous_wide_pointer_comparisons)]
fn main() {
    let big: u8 = black_box(250);
    let small: i8 = black_box(-100);
    println!("{} {} {} {}", big.saturating_add(10), 3u8.saturating_sub(black_box(9)), small.saturating_sub(100), small.saturating_add(-100).saturating_add(black_box(-28)).saturating_sub(-128).saturating_add(100));

    let pointer = black_box(0x1234usize) as *const u8;
    let masked = pointer.mask(!0xfff);
    println!("{} {}", masked as usize, masked.wrapping_add(0x234) == pointer);

    let a = Simd::from_array([1i32, 2, 3, 4]);
    let b = Simd::from_array(black_box([5i32, 2, 7, 4]));
    let equal = a.simd_eq(b);
    let picked = equal.select(a, b * Simd::splat(2));
    let reversed = simd_swizzle!(a, [3, 2, 1, 0]);
    let floats: Simd<f32, 4> = a.cast();
    println!(
        "{:?} {} {:?} {} {:?} {:?} {:?}",
        equal.to_simd().to_array(),
        equal.to_bitmask(),
        picked.to_array(),
        picked.reduce_sum(),
        reversed.to_array(),
        Simd::<i32, 4>::splat(black_box(7)).to_array(),
        floats.to_array()
    );
    println!("{}", largest(black_box([3, 9, 1, 0, 2, 8, 4, 7, 6, 5, 1, 2, 3, 4, 5, 6])));

    let mut buffer = [0u8; 32];
    let written = unsafe { snprintf(buffer.as_mut_ptr(), buffer.len(), c"answer=%d pi=%.2f".as_ptr().cast(), black_box(42i32), black_box(3.14159f64)) };
    println!("{}", std::str::from_utf8(&buffer[..written as usize]).unwrap());

    let constructor: fn(u8) -> Result<(), u8> = Err;
    let options: Vec<Option<u8>> = black_box(vec![1, 2]).into_iter().map(Some).collect();
    println!("{:?} {:?}", constructor(black_box(7)), options);

    let text: &str = black_box("hello");
    let same: *const str = text;
    let shorter: *const str = &text[..4];
    println!("{} {} {}", std::ptr::eq(same, text), same == shorter, shorter < same);

    let path = Path::new(black_box("abc"));
    let boxed: Box<Tail<dyn Debug>> = Box::new(Tail { head: black_box(5), tail: black_box(9u64) });
    let slice: &Tail<[u16]> = &Tail { head: 1, tail: [1, 2, 3] };
    println!("{} {} {} {}", std::mem::size_of_val(path), std::mem::size_of_val(&*boxed), std::mem::size_of_val(slice), boxed.head);
    assert_eq!(format!("{:?}", &boxed.tail), "9");

    let zeroed: u64 = unsafe { std::mem::zeroed() };
    println!("{}", black_box(zeroed));

    let mut future = pin!(sum(black_box(vec![1, 2, 3, 4, 5])));
    let mut context = Context::from_waker(Waker::noop());
    let polled: Poll<u32> = future.as_mut().poll(&mut context);
    println!("{:?}", polled);

    let call: Box<dyn FnOnce(u32) -> u32> = Box::new(move |x| x + black_box(1));
    println!("{}", call(5));
}
