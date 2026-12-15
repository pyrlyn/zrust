// expect-stdout: wide niche ok
// zjit: strict

// Enums whose tag is a niche of a 128-bit integer: the variant is read from both halves of the tag and stored into
// both. `Option<NonZero<u128>>` is the one the standard library makes; the others put the niche where only the upper
// half tells it apart and give it several variants.

#![allow(incomplete_features, internal_features)]
#![feature(pattern_types)]

use std::hint::black_box;
use std::mem::transmute;
use std::num::NonZero;
use std::pat::pattern_type;

/// Never 0, 1 or 2: three values for the variants without a field.
#[derive(Clone, Copy)]
struct FromThree(pattern_type!(u128 is 3..));

/// Never one of the two largest values, which differ from a valid one in the upper half as well.
#[derive(Clone, Copy)]
struct BelowTop(pattern_type!(u128 is 0..=0xffff_ffff_ffff_ffff_ffff_ffff_ffff_fffd));

#[derive(Clone, Copy)]
enum Low {
    A,
    B,
    C,
    Held(FromThree),
}

#[derive(Clone, Copy)]
enum High {
    Held(BelowTop),
    Y,
    Z,
}

#[inline(never)]
fn non_zero(value: u128) -> Option<NonZero<u128>> {
    NonZero::new(value)
}

#[inline(never)]
fn signed(value: i128) -> Result<NonZero<i128>, u8> {
    match NonZero::new(value) {
        Some(value) => Ok(value),
        None => Err(7),
    }
}

#[inline(never)]
fn value_of(held: Option<NonZero<u128>>) -> u128 {
    match held {
        Some(value) => value.get(),
        None => 0,
    }
}

#[inline(never)]
fn low(which: u8, value: u128) -> Low {
    match which {
        0 => Low::A,
        1 => Low::B,
        2 => Low::C,
        _ => Low::Held(FromThree(unsafe { transmute(value) })),
    }
}

#[inline(never)]
fn which_low(low: Low) -> (u8, u128) {
    match low {
        Low::A => (0, 0),
        Low::B => (1, 0),
        Low::C => (2, 0),
        Low::Held(value) => (3, unsafe { transmute(value.0) }),
    }
}

#[inline(never)]
fn high(which: u8, value: u128) -> High {
    match which {
        0 => High::Held(BelowTop(unsafe { transmute(value) })),
        1 => High::Y,
        _ => High::Z,
    }
}

#[inline(never)]
fn which_high(high: High) -> (u8, u128) {
    match high {
        High::Held(value) => (0, unsafe { transmute(value.0) }),
        High::Y => (1, 0),
        High::Z => (2, 0),
    }
}

fn main() {
    // Values whose lower half alone would read as another variant, and ones next to the niches.
    let values: [u128; 8] = [
        3,
        4,
        1 << 64,
        (1 << 64) + 1,
        (1 << 64) + 2,
        u128::MAX - 2,
        (u128::MAX - 2) & !(u64::MAX as u128),
        0x0123_4567_89ab_cdef_fedc_ba98_7654_3210,
    ];
    assert!(non_zero(black_box(0)).is_none());
    assert!(value_of(black_box(None)) == 0);
    assert!(signed(black_box(0)).is_err());
    for value in values {
        let value = black_box(value);
        assert!(value_of(non_zero(value)) == value);
        assert!(non_zero(value).is_some());
        match signed(value as i128) {
            Ok(held) => assert!(held.get() == value as i128),
            Err(_) => panic!("a value that is not 0 was read as 0"),
        }

        assert!(which_low(low(3, value)) == (3, value));
        assert!(which_high(high(0, value)) == (0, value));
    }
    for which in 0..3u8 {
        let which = black_box(which);
        assert!(which_low(low(which, 99)) == (which, 0));
    }
    assert!(which_high(high(black_box(1), 99)) == (1, 0));
    assert!(which_high(high(black_box(2), 99)) == (2, 0));
    println!("wide niche ok");
}
