// A cast of a float to a 128-bit integer, which zjit refuses: an error under `ZRUST_BACKEND=zjit`, LLVM's by default.
use std::hint::black_box;

fn main() {
    println!("{}", black_box(-2.5f64) as i128);
}
