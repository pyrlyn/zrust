// zjit: strict
// expect-stdout: u8 255 0 8 5
// expect-stdout: i8 127 -128 -128 127
// expect-stdout: i16 32767 -32768 u16 65535
// expect-stdout: i32 2147483647 -2147483648 -2 u32 4294967295 0
// expect-stdout: i64 9223372036854775807 -9223372036854775808 -2 u64 18446744073709551615 0 7
// expect-stdout: usize 18446744073709551615 isize -9223372036854775808
// Saturating arithmetic of every width zjit has registers for, at and past both bounds.

use std::hint::black_box as bb;

fn main() {
    println!("u8 {} {} {} {}", bb(250u8).saturating_add(bb(10)), bb(5u8).saturating_sub(bb(9)), bb(7u8).saturating_add(bb(1)), bb(9u8).saturating_sub(bb(4)));
    println!("i8 {} {} {} {}", bb(120i8).saturating_add(bb(10)), bb(-120i8).saturating_add(bb(-10)), bb(-120i8).saturating_sub(bb(10)), bb(120i8).saturating_sub(bb(-10)));
    println!("i16 {} {} u16 {}", bb(i16::MAX).saturating_add(bb(1)), bb(i16::MIN).saturating_sub(bb(1)), bb(65535u16).saturating_add(bb(2)));
    println!("i32 {} {} {} u32 {} {}", bb(i32::MAX).saturating_add(bb(5)), bb(i32::MIN).saturating_add(bb(-5)), bb(3i32).saturating_sub(bb(5)), bb(u32::MAX).saturating_add(bb(1)), bb(1u32).saturating_sub(bb(2)));
    println!("i64 {} {} {} u64 {} {} {}", bb(i64::MAX).saturating_add(bb(1)), bb(i64::MIN).saturating_sub(bb(1)), bb(-4i64).saturating_add(bb(2)), bb(u64::MAX).saturating_add(bb(9)), bb(0u64).saturating_sub(bb(1)), bb(10u64).saturating_sub(bb(3)));
    println!("usize {} isize {}", bb(usize::MAX - 1).saturating_add(bb(5)), bb(isize::MIN + 1).saturating_sub(bb(5)));
}
