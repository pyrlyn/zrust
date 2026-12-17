// expect-stdout: 23 [9, 2, 3, 4]
// expect-stdout: shared 23 4
// expect-stdout: reborrow ok
// zjit: strict

// A reborrow of a user type copies its bits: as the same type while it stays exclusive, as the type `coerce_shared`
// names when it becomes shared. One value is a pointer, the other a pointer and a length.

#![feature(reborrow)]

use std::marker::{CoerceShared, Reborrow};

#[derive(Clone, Copy)]
struct ThinRef<'a>(&'a u32);
#[derive(Reborrow, CoerceShared)]
#[coerce_shared(ThinRef<'a>)]
struct Thin<'a>(&'a mut u32);

#[derive(Clone, Copy)]
struct WideRef<'a>(&'a [u32]);
#[derive(Reborrow, CoerceShared)]
#[coerce_shared(WideRef<'a>)]
struct Wide<'a>(&'a mut [u32]);

#[inline(never)]
fn thin(it: Thin<'_>) {
    *it.0 += 10;
}

#[inline(never)]
fn wide(it: Wide<'_>) {
    it.0[0] += 4;
}

#[inline(never)]
fn thin_ref(it: ThinRef<'_>) -> u32 {
    *it.0
}

#[inline(never)]
fn wide_ref(it: WideRef<'_>) -> usize {
    it.0.len()
}

fn main() {
    let (mut number, mut numbers) = (3, [1, 2, 3, 4]);
    let one = Thin(&mut number);
    let many = Wide(&mut numbers);
    // Each is used twice and neither is `Copy`: the calls reborrow.
    thin(one);
    thin(one);
    wide(many);
    wide(many);
    let shared = (thin_ref(one), wide_ref(many));
    println!("{number} {numbers:?}");
    println!("shared {} {}", shared.0, shared.1);
    println!("reborrow ok");
}
