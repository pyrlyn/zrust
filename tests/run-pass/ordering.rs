// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries

#![no_std]
#![no_main]

use core::panic::PanicInfo;

unsafe extern "C" {
    fn abort() -> !;
}

// A check that panics is a failed test, not one that hangs.
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    unsafe { abort() }
}

// libcore is compiled to unwind, and on Linux its unwind tables name this function even where panics abort. `std`
// defines it; a `no_std` program that reaches libcore's panic functions has to.
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

// The three-way comparison and what the standard library builds on it.

use core::cmp::Ordering;

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Rank {
    Low,
    Middle,
    High,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct Version {
    major: u16,
    minor: u16,
    patch: i8,
}

#[inline(never)]
fn signed(left: i32, right: i32) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn unsigned(left: u32, right: u32) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn bytes(left: i8, right: i8) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn wide(left: i128, right: i128) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn wide_unsigned(left: u128, right: u128) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn sizes(left: usize, right: usize) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn letters(left: char, right: char) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn shorts(left: u16, right: u16) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn number(ordering: Ordering) -> i32 {
    match ordering {
        Ordering::Less => -1,
        Ordering::Equal => 0,
        Ordering::Greater => 1,
    }
}

#[inline(never)]
fn partial(left: u64, right: u64) -> Option<Ordering> {
    left.partial_cmp(&right)
}

#[inline(never)]
fn lexical(left: &[u32], right: &[u32]) -> Ordering {
    let mut index = 0;
    while index < left.len() && index < right.len() {
        match left[index].cmp(&right[index]) {
            Ordering::Equal => index += 1,
            decided => return decided,
        }
    }
    left.len().cmp(&right.len())
}

#[inline(never)]
fn sort(values: &mut [(u32, i8)]) {
    let mut sorted = 1;
    while sorted < values.len() {
        let mut index = sorted;
        while index > 0 && values[index - 1].cmp(&values[index]) == Ordering::Greater {
            let moved = values[index];
            values[index] = values[index - 1];
            values[index - 1] = moved;
            index -= 1;
        }
        sorted += 1;
    }
}

#[inline(never)]
fn same(left: &[(u32, i8)], right: &[(u32, i8)]) -> bool {
    let mut index = 0;
    while index < left.len() && index < right.len() {
        if left[index] != right[index] {
            return false;
        }
        index += 1;
    }
    left.len() == right.len()
}

#[inline(never)]
fn ranks(left: Rank, right: Rank) -> Ordering {
    left.cmp(&right)
}

#[inline(never)]
fn newer(left: Version, right: Version) -> Version {
    if left >= right { left } else { right }
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    if number(signed(-one, one)) != -1 || number(signed(one, one)) != 0 || number(signed(one, -one)) != 1 {
        return 1;
    }
    let big = one as u32 + 0xffff_fff0;
    if unsigned(one as u32, big) != Ordering::Less || unsigned(big, one as u32) != Ordering::Greater || unsigned(big, big) != Ordering::Equal {
        return 2;
    }
    if bytes(-128, one as i8) != Ordering::Less || bytes(one as i8, -128) != Ordering::Greater {
        return 3;
    }
    let huge = (one as i128) << 100;
    if wide(-huge, huge) != Ordering::Less || wide(huge, huge - 1) != Ordering::Greater || wide(huge, huge) != Ordering::Equal {
        return 4;
    }
    if wide_unsigned(huge as u128, (-huge) as u128) != Ordering::Less || wide_unsigned(u128::MAX, one as u128) != Ordering::Greater {
        return 5;
    }
    if sizes(one as usize, usize::MAX) != Ordering::Less || sizes(usize::MAX, usize::MAX) != Ordering::Equal {
        return 6;
    }
    if letters('a', 'b') != Ordering::Less || letters('\u{10ffff}', 'z') != Ordering::Greater {
        return 7;
    }
    if shorts(one as u16, 0xffff) != Ordering::Less || shorts(0x8000, 0x8000) != Ordering::Equal || shorts(0x8000, one as u16) != Ordering::Greater {
        return 8;
    }
    if signed(one, 2) as i32 != -1 || signed(one, 2).reverse() != Ordering::Greater || signed(one, one).then(Ordering::Less) != Ordering::Less {
        return 9;
    }
    if !signed(one, 2).is_lt() || signed(one, 2).is_ge() || !signed(one, one).is_le() || signed(2, one).is_eq() {
        return 10;
    }
    if partial(one as u64, 2) != Some(Ordering::Less) || partial(3, one as u64) != Some(Ordering::Greater) {
        return 11;
    }
    let short = [one as u32, 2];
    let long = [one as u32, 2, 3];
    if lexical(&short, &long) != Ordering::Less || lexical(&long, &short) != Ordering::Greater || lexical(&[2], &long) != Ordering::Greater || lexical(&long, &long) != Ordering::Equal {
        return 12;
    }
    let mut values = [(3, 1), (one as u32, 5), (3, -1), (2, 0), (one as u32, -5)];
    sort(&mut values);
    if !same(&values, &[(1, -5), (1, 5), (2, 0), (3, -1), (3, 1)]) {
        return 13;
    }
    if ranks(Rank::Low, Rank::High) != Ordering::Less || ranks(Rank::Middle, Rank::Middle) != Ordering::Equal || Rank::High <= Rank::Middle {
        return 14;
    }
    let old = Version { major: one as u16, minor: 4, patch: -1 };
    let new = Version { major: one as u16, minor: 4, patch: 2 };
    if newer(old, new) != new || newer(new, old) != new || old.cmp(&new) != Ordering::Less {
        return 15;
    }
    if signed(one, 2) >= signed(2, one) || signed(one, 2).cmp(&Ordering::Equal) != Ordering::Less || signed(2, one) <= signed(one, one) {
        return 16;
    }
    0
}
