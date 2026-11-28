// expect-stdout: 15 23135
// expect-stdout: 122 0
// expect-stdout: 5 42
// expect-stdout: 3 1 2
// expect-stdout: 16
// expect-stdout: 1
// expect-stdout: 110
// expect-stdout: 6
// expect-stdout: 115 115
// expect-stdout: [2, 2, 2, 3, 2, 2, 2, 2]
// expect-stdout: Some(1)
// expect-stdout: panic: nothing built
// expect-stdout: true [6, 6, 6, 3, 6, 6, 6, 6]
// expect-stdout: 0 -1
// expect-stdout: [11, 12, 13, 14, 15] [1, 2, 3, 4, 5]
// expect-stdout: 8
// expect-stdout: 11 22 kept
// expect-stdout: 5 0
// expect-stdout: 17 12
// expect-stdout: leaving with 3

#![feature(ffi_const, ffi_pure)]

// What the attributes of functions, arguments and statics let LLVM assume. Every function here is kept out of line,
// so that an optimized build has to go by what its declaration promises.

use std::ffi::{c_char, c_int};
use std::num::NonZeroU32;

unsafe extern "C" {
    #[unsafe(ffi_const)]
    fn abs(value: c_int) -> c_int;
    #[unsafe(ffi_pure)]
    fn strlen(text: *const c_char) -> usize;
}

#[inline]
fn hinted(x: u32) -> u32 {
    x.wrapping_mul(3)
}

#[inline(always)]
fn always(x: u32) -> u32 {
    x ^ 0x5a5a
}

#[cold]
#[inline(never)]
fn chilly(flag: bool, c: char) -> u32 {
    if flag { c as u32 } else { 0 }
}

#[optimize(size)]
#[inline(never)]
fn small(values: &[u32]) -> u32 {
    values.iter().fold(0, |sum, value| sum.wrapping_add(*value))
}

#[optimize(none)]
fn unoptimized(x: u32) -> u32 {
    x + 1
}

#[inline(never)]
fn diverges(code: u32) -> ! {
    println!("leaving with {code}");
    std::process::exit(0)
}

// Two exclusive references never point at the same memory, so the first write may be kept across the second.
#[inline(never)]
fn exclusive(a: &mut u32, b: &mut u32) -> u32 {
    *a = 1;
    *b = 2;
    *a + *b
}

#[inline(never)]
fn shared(x: &u32, bytes: &[u8], words: &[u64], text: &str) -> u64 {
    *x as u64 + bytes.len() as u64 + words.iter().sum::<u64>() + text.len() as u64
}

#[inline(never)]
fn optional(byte: Option<&u8>, count: NonZeroU32, boxed: Box<u32>) -> u32 {
    byte.map_or(7, |byte| *byte as u32).wrapping_add(count.get()).wrapping_add(*boxed)
}

#[derive(Clone, Copy)]
struct Big {
    words: [u64; 8],
}

// The argument is the callee's to write: a caller that goes on using its own value has to have kept a copy.
#[inline(never)]
fn consumes(mut big: Big) -> u64 {
    big.words[0] += 100;
    big.words[7] = 0;
    big.words.iter().sum()
}

#[inline(never)]
fn builds(seed: u64) -> Big {
    let mut big = Big { words: [seed; 8] };
    big.words[3] = 3;
    big
}

#[inline(never)]
fn fails_while_building(seed: u64) -> Big {
    let mut big = Big { words: [seed; 8] };
    if seed == 9 {
        panic!("nothing built");
    }
    big.words[1] = 1;
    big
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Wide {
    words: [u64; 5],
}

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn narrow(a: u8, b: i8, c: u16, d: i16, flag: bool) -> i8 {
    let sum = a as i32 + b as i32 + c as i32 + d as i32;
    if flag { (sum % 100) as i8 } else { -1 }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn widen(mut wide: Wide, by: u64) -> Wide {
    for word in &mut wide.words {
        *word += by;
    }
    wide
}

#[cfg_attr(target_arch = "aarch64", target_feature(enable = "neon"))]
#[cfg_attr(target_arch = "x86_64", target_feature(enable = "sse4.2"))]
#[inline(never)]
unsafe fn featured(x: u64) -> u64 {
    x.rotate_left(7).count_ones() as u64
}

#[cfg_attr(target_os = "macos", unsafe(link_section = "__TEXT,__zrust,regular,pure_instructions"))]
#[cfg_attr(not(target_os = "macos"), unsafe(link_section = ".text.zrust"))]
#[inline(never)]
fn placed() -> u32 {
    11
}

#[cfg_attr(target_os = "macos", unsafe(link_section = "__DATA,__zrust"))]
#[cfg_attr(not(target_os = "macos"), unsafe(link_section = ".data.zrust"))]
static PLACED: u32 = 22;

#[used]
static KEPT: [u8; 4] = *b"kept";

#[repr(align(64))]
struct Aligned(u8);

static ALIGNED: Aligned = Aligned(5);

fn main() {
    // The default hook writes to the standard error, where nothing compares what is written.
    std::panic::set_hook(Box::new(|info| println!("panic: {}", info.payload_as_str().unwrap_or("not a string"))));

    println!("{} {}", hinted(5), always(5));
    println!("{} {}", chilly(true, 'z'), chilly(false, 'z'));
    println!("{} {}", small(&[1, 2, 3, u32::MAX]), unoptimized(41));

    let (mut a, mut b) = (10, 20);
    println!("{} {a} {b}", exclusive(&mut a, &mut b));
    println!("{}", shared(&a, b"bytes", &[1, 2, 3], "text"));
    println!("{}", shared(&a, &[], &[], ""));
    let byte = 9;
    println!("{}", optional(Some(&byte), NonZeroU32::new(1).unwrap(), Box::new(100)));
    println!("{}", optional(None, NonZeroU32::MAX, Box::new(0)));

    let big = builds(2);
    println!("{} {}", consumes(big), consumes(big));
    println!("{:?}", big.words);
    println!("{:?}", std::panic::catch_unwind(|| fails_while_building(4).words[1]).ok());
    let mut kept = builds(6);
    let failed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| kept = fails_while_building(9)));
    println!("{} {:?}", failed.is_err(), kept.words);

    println!("{} {}", narrow(200, -100, 60000, -30000, true), narrow(1, 2, 3, 4, false));
    let wide = Wide { words: [1, 2, 3, 4, 5] };
    println!("{:?} {:?}", widen(wide, 10).words, wide.words);

    println!("{}", unsafe { featured(0xf0f0) });
    println!("{} {} {}", placed(), PLACED, std::str::from_utf8(&KEPT).unwrap());
    println!("{} {}", ALIGNED.0, &raw const ALIGNED as usize % 64);
    println!("{} {}", unsafe { abs(-17) }, unsafe { strlen(b"twelve bytes\0".as_ptr() as *const c_char) });

    diverges(3);
}
