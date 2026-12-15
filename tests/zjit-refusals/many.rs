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


/// Two refusals in one body: pointers cast to 128-bit integers, signed and unsigned.
/// (The line and the columns of this function's body are part of what the test expects.)
#[inline(never)]
fn two_refusals(x: &u8, y: &u8) -> (i128, u128) {
    // The casts are the first two statements of the body, on line 29.
    //
    (x as *const u8 as i128, y as *const u8 as u128)
}

/// The now-supported intrinsic `bswap`, in `core`'s `u32::swap_bytes`, alongside the refusals.
#[inline(never)]
fn swapped(a: u32) -> u32 {
    a.swap_bytes()
}

/// A 128-bit integer cast to a pointer.
#[inline(never)]
fn pointer(address: u128) -> *const u8 {
    address as *const u8
}

fn main() {
    let (here, there) = (black_box(1u8), black_box(2u8));
    let (signed, unsigned) = two_refusals(&here, &there);
    let sum = swapped(black_box(0x0102_0304));
    let same = pointer(black_box(unsigned)) == &there as *const u8;
    println!("{} {} {} {} {}", printed(black_box(-12)), black_box(SECTIONED), sum, (signed != 0) as u8, same as u8);
}
