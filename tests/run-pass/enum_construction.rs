// expect-stdout: Warn
// expect-stdout: B
// expect-panic: trying to construct an enum from an invalid value 0x1
// rustc-flags: -Z ub-checks=yes
// zjit: strict

// rustc checks the value an enum is made from by `transmute` and panics with that value, widened to a `u128`, which
// zjit passes in two registers. `log::max_level` is such a transmute.

#[derive(Debug, Clone, Copy)]
#[repr(usize)]
#[allow(dead_code)]
enum Level { Off = 0, Warn = 2 }

#[derive(Debug, Clone, Copy)]
#[repr(u8)]
#[allow(dead_code)]
enum Small { A = 3, B = 7 }

#[inline(never)]
fn level(x: usize) -> Level { unsafe { std::mem::transmute(x) } }

#[inline(never)]
fn small(x: u8) -> Small { unsafe { std::mem::transmute(x) } }

fn main() {
    println!("{:?}", level(std::hint::black_box(2)));
    println!("{:?}", small(std::hint::black_box(7)));
    println!("{:?}", level(std::hint::black_box(1)));
}
