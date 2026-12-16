#[path = "aggregate_abi_types.rs"]
mod types;
use std::hint::black_box;
pub use types::*;

unsafe extern "C" {
    fn single(a: F1, n: u32, b: D1, c: F2, x: f32) -> F1;
    fn single_double(a: D1, b: F1) -> D1;
    fn two_floats(a: F2, b: F2) -> F2;
}

#[cfg(target_arch = "aarch64")]
mod several {
    use super::*;

    unsafe extern "C" {
        fn homogeneous(a: F3, n: u8, b: D2, x: f32, c: F2) -> D2;
        fn floats_past(a: D4, f: F3, b: D2, x: f64, c: F3, y: f32, z: F1) -> D2;
        fn words_past(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, two: Two, last: u64) -> Two;
        fn words_packed(a: u64, b: Two, c: Two, d: Two, e: u64, f: u8, g: Twelve, h: u16, i: i8, j: F2, k: Two) -> u64;
    }
    unsafe extern "Rust" {
        fn rust_words_past(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, twelve: Twelve, i: u8, last: u64) -> Twelve;
    }

    // Every value differs from the others, so that one read from another's place changes what is printed.
    fn word(n: u64) -> u64 {
        black_box(n).wrapping_mul(0x9e3779b97f4a7c15)
    }

    fn two(n: u64) -> Two {
        Two(word(n), word(n + 100) as u32)
    }

    fn twelve(n: u64) -> Twelve {
        Twelve(word(n) as u32, word(n + 100) as u32, word(n + 200) as u32)
    }

    pub fn run() {
        unsafe {
            println!("{:?}", homogeneous(F3(1.5, 2.25, 3.0), 4, D2(5.5, 6.25), 7.0, F2(8.5, 9.25)));
            let past = black_box(floats_past as unsafe extern "C" fn(D4, F3, D2, f64, F3, f32, F1) -> D2);
            let (a, f, b, c) = (D4(1.0, [2.5, 3.25], 4.0), F3(5.5, 6.25, 7.0), D2(8.5, 9.25), F3(11.5, 12.25, 13.0));
            println!("{:?} {:?}", floats_past(a, f, b, 10.0, c, 14.5, F1(15.25)), past(a, f, b, 10.0, c, 14.5, F1(15.25)));
            println!("{:x?}", words_past(word(1), word(2), word(3), word(4), word(5), word(6), word(7), two(8), word(9)));
            println!("{:x}", words_packed(word(10), two(11), two(12), two(13), word(14), 0xf1, twelve(15), 0xfedc, -3, F2(16.5, 17.25), two(18)));
            println!("{:x?}", rust_words_past(word(19), word(20), word(21), word(22), word(23), word(24), word(25), twelve(26), 0xe7, word(27)));
        }
    }
}

fn main() {
    unsafe {
        println!("{:?}", single(F1(black_box(1.5)), 2, D1(black_box(3.25)), F2(4.5, 5.25), 6.0));
        println!("{:?}", single_double(D1(black_box(7.5)), F1(8.25)));
        println!("{:?}", two_floats(F2(black_box(9.5), 10.25), F2(11.5, black_box(12.75))));
    }
    #[cfg(target_arch = "aarch64")]
    several::run();
}
