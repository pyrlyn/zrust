// zjit: strict
// expect-stdout: boxed 1 aligned true
// expect-stdout: drop 2 aligned true
// expect-stdout: kept 4
// expect-stdout: drop 3 aligned true
// expect-stdout: caught true
// expect-stdout: drop 1 aligned true
// Locals aligned to more than a frame slot is (128 bytes, as tokio's cache-padded types) live across calls that
// unwind: their address is computed where it is used, not kept in a register that a landing pad would read.

use std::hint::black_box;
use std::panic;

#[repr(align(128))]
struct Padded([u64; 4]);

impl Drop for Padded {
    fn drop(&mut self) {
        println!("drop {} aligned {}", self.0[0], (self as *const Padded as usize) % 128 == 0);
    }
}

#[inline(never)]
fn boxed(value: Padded) -> Box<Padded> {
    Box::new(value)
}

#[inline(never)]
fn may_panic(n: u64) -> u64 {
    if black_box(n) == 3 {
        panic!("three");
    }
    n
}

#[inline(never)]
fn kept(n: u64) -> u64 {
    let padded = Padded([n; 4]);
    may_panic(n) + padded.0[1]
}

fn main() {
    let b = boxed(Padded([1; 4]));
    println!("boxed {} aligned {}", b.0[0], (&*b as *const Padded as usize) % 128 == 0);
    println!("kept {}", kept(2));
    panic::set_hook(Box::new(|_| {}));
    println!("caught {}", panic::catch_unwind(|| kept(3)).is_err());
}
