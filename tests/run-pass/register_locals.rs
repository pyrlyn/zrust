// expect-stdout: 120 120 22136 240 144
// expect-stdout: -50 78 -128 127 true
// expect-stdout: 1.5 499500 24.5
// expect-stdout: [1, 6, 3] 6 4
// expect-stdout: 5050 1 true 9
// zjit: strict

// Locals that zjit keeps in registers rather than frame slots: each value goes through a narrowing store or a load
// that extends it, which a register has to do the same way, or lives across a call and a landing pad.

use std::sync::atomic::{AtomicU32, Ordering};

#[inline(never)]
fn opaque<T>(value: T) -> T {
    std::hint::black_box(value)
}

fn narrowing() {
    let x: u32 = opaque(0x1234_5678);
    let byte = x as u8;
    let signed = x as i8;
    let half = (x as u16) as i16;
    // Shifted in a 64-bit register, the bits above the type have to go.
    let doubled = byte << 1;
    let wrapped = opaque(200u8) << 1;
    println!("{} {} {} {} {}", byte, signed, half, doubled, wrapped);
}

fn signs() {
    let s: i8 = opaque(-100);
    let halved = s >> 1;
    let unsigned = (s as u8) >> 1;
    let mut low = opaque(127i8);
    low = low.wrapping_add(1);
    let back = (low as u8 ^ 0xff) as i8;
    let negative = low < 0;
    println!("{} {} {} {} {}", halved, unsigned, low, back, negative);
}

fn floats() {
    let mut x: f32 = opaque(0.5);
    x += 1.0;
    let mut sum = 0u64;
    let mut i = 0u64;
    while i < 1000 {
        sum += i;
        i += 1;
    }
    let mut y: f64 = opaque(0.0);
    let mut k = 0;
    while k < 7 {
        y += 3.5;
        k += 1;
    }
    println!("{} {} {}", x, sum, y);
}

fn pointers() {
    let mut values = [1u32, 2, 3];
    let p = &mut values[1] as *mut u32;
    unsafe {
        *p += 4;
    }
    let read = unsafe { *p };
    let r = &values[2];
    let deref = *r + 1;
    println!("{:?} {} {}", values, read, deref);
}

static DROPPED: AtomicU32 = AtomicU32::new(0);

struct Guard;

impl Drop for Guard {
    fn drop(&mut self) {
        DROPPED.fetch_add(1, Ordering::Relaxed);
    }
}

// The counters live across calls that unwind into the cleanup that drops the guard.
fn guarded(n: u32) -> u32 {
    let _guard = Guard;
    let mut total = 0;
    let mut i = 0;
    while i <= n {
        total += opaque(i);
        i += 1;
    }
    total
}

fn caught() -> (bool, u32) {
    let before = opaque(4u32);
    let result = std::panic::catch_unwind(|| {
        let x = opaque(3);
        if x == 3 {
            panic!("expected");
        }
        x
    });
    // After the landing pad of `catch_unwind`, the local has to still be there.
    (result.is_err(), before + 5)
}

fn main() {
    narrowing();
    signs();
    floats();
    pointers();
    std::panic::set_hook(Box::new(|_| {}));
    let total = guarded(100);
    let (was_caught, after) = caught();
    println!("{} {} {} {}", total, DROPPED.load(Ordering::Relaxed), was_caught, after);
}
