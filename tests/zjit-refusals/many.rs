// A program with something zjit refuses in several functions, and two such things in one, for the report of every
// refusal (`ZRUST_ZJIT_VERBOSE=2`, docs/ZJIT.md). LLVM compiles the unit, so the program still runs.
use std::hint::black_box;

unsafe extern "C" {
    fn abs(x: i32) -> i32;
    fn snprintf(buffer: *mut u8, size: usize, format: *const u8, ...) -> i32;
}

/// A call of a C-variadic function. `abs` keeps the unit's C calls company.
#[inline(never)]
fn printed(x: i32) -> i32 {
    let mut buffer = [0u8; 8];
    unsafe { snprintf(buffer.as_mut_ptr(), buffer.len(), b"%.0f\0".as_ptr(), abs(x) as f64) }
}

/// A static in a section of its own, which zjit does not place.
#[cfg_attr(target_os = "macos", link_section = "__DATA,__zrust")]
#[cfg_attr(not(target_os = "macos"), link_section = ".data.zrust")]
static SECTIONED: u32 = 5;


/// Two refusals in one body: floats cast to 128-bit integers, signed and unsigned.
/// (The line and the columns of this function's body are part of what the test expects.)
#[inline(never)]
fn two_refusals(x: f64, y: f64) -> (i128, u128) {
    // The casts are the first two statements of the body, on line 29.
    //
    (x as i128, y as u128)
}

/// The now-supported intrinsic `bswap`, in `core`'s `u32::swap_bytes`, alongside the refusals.
#[inline(never)]
fn swapped(a: u32) -> u32 {
    a.swap_bytes()
}

/// Trailing zeros of a 128-bit integer: `cttz` is still limited to 64 bits (unlike `ctpop`).
#[inline(never)]
fn zeros(x: u128) -> u32 {
    x.trailing_zeros()
}

fn main() {
    let (signed, unsigned) = two_refusals(black_box(-3.5), black_box(7.9));
    let sum = swapped(black_box(0x0102_0304));
    let bits = zeros(black_box(u128::MAX - 1));
    println!("{} {} {} {} {} {}", printed(black_box(-12)), black_box(SECTIONED), sum, signed, unsigned, bits);
}
