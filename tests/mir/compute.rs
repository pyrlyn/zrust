//! A loop in the leaf gives each dispatch useful work.
#[inline(never)]
extern "C" fn step(mut x: i32) -> i32 {
    let mut n = 0;
    while n < 64 {
        x = (x * 33) ^ n;
        n += 1;
    }
    x + 17
}

fn main() {
    let mut x = 25;
    let mut i = 0;
    while i < 20001 {
        x = step(x);
        i += 1;
    }
    std::process::exit(x & 255);
}
