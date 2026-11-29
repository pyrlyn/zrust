// expect-stdout: floats: all checks passed
// zjit: strict
// rustc-flags: -C panic=abort -C default-linker-libraries

// Floating-point arithmetic, comparisons and conversions in both widths. The debug build goes through zjit alone,
// which is where its float instructions are checked: each check that fails exits with its own number.

#![no_std]
#![no_main]

use core::hint::black_box;
use core::panic::PanicInfo;

unsafe extern "C" {
    fn abort() -> !;
    fn write(descriptor: i32, bytes: *const u8, count: usize) -> isize;
}

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    unsafe { abort() }
}

#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

#[inline(never)]
fn hypot_squared(x: f64, y: f64) -> f64 {
    x * x + y * y
}

#[inline(never)]
fn mean(values: &[f32; 4]) -> f32 {
    let mut sum = 0.0f32;
    let mut index = 0;
    while index < values.len() {
        sum += values[index];
        index += 1;
    }
    sum / values.len() as f32
}

#[inline(never)]
fn clamp(x: f64, low: f64, high: f64) -> f64 {
    if x < low {
        low
    } else if x > high {
        high
    } else {
        x
    }
}

#[inline(never)]
fn many(a: f64, b: f32, c: i64, d: f64, e: f32, f: u8) -> f64 {
    a - b as f64 + c as f64 * d + e as f64 + f as f64
}

#[unsafe(no_mangle)]
pub extern "C" fn main(_one: i32, _arguments: *const *const u8) -> i32 {
    let three: f64 = black_box(3.0);
    let four: f64 = black_box(4.0);
    if hypot_squared(three, four) != 25.0 {
        return 1;
    }
    if mean(&[black_box(1.5), 2.5, 3.5, 4.5]) != 3.0 {
        return 2;
    }
    if clamp(black_box(7.25), 0.0, 5.0) != 5.0 || clamp(black_box(-1.0), 0.0, 5.0) != 0.0 {
        return 3;
    }
    let nan: f64 = black_box(f64::NAN);
    if nan == nan || !(nan != nan) || nan < 1.0 || nan >= 1.0 {
        return 4;
    }
    // `as` saturates, and takes NaN to zero.
    if black_box(1e20f64) as i32 != i32::MAX || black_box(-1e20f64) as i64 != i64::MIN || nan as u32 != 0 {
        return 5;
    }
    if black_box(-3.75f32) as i32 != -3 || black_box(-3.75f64) as u8 != 0 || black_box(300.5f64) as u8 != 255 {
        return 6;
    }
    if black_box(18_000_000_000_000_000_000.0f64) as u64 != 18_000_000_000_000_000_000 {
        return 7;
    }
    if black_box(u64::MAX) as f64 != 18_446_744_073_709_551_616.0 || black_box(-5i8) as f32 != -5.0 {
        return 8;
    }
    if -black_box(2.5f64) != -2.5 || -black_box(0.0f32) != -0.0 || (-black_box(0.0f32)).to_bits() != 0x8000_0000 {
        return 9;
    }
    if black_box(7.5f64) % 2.0 != 1.5 || black_box(-7.5f32) % 2.0 != -1.5 {
        return 10;
    }
    if black_box(1.0f32) as f64 / 3.0 == (1.0f32 / 3.0) as f64 || (black_box(0.1f64) as f32) != 0.1f32 {
        return 11;
    }
    if many(black_box(10.0), 0.5, -2, 1.25, 0.25, 7) != 14.25 {
        return 12;
    }
    if f64::from_bits(black_box(0x4009_21fb_5444_2d18)) != core::f64::consts::PI || black_box(1.0f32).to_bits() != 0x3f80_0000 {
        return 13;
    }
    let message = "floats: all checks passed\n";
    if unsafe { write(1, message.as_ptr(), message.len()) } != message.len() as isize {
        return 14;
    }
    0
}
