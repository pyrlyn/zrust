// Saturating arithmetic of 128-bit integers, which zjit lowers inline for 64 bits at most: a refusal under
// `ZRUST_BACKEND=zjit` (it used to blame the ZRMIR), LLVM's by default. Found by `scripts/difftest.py --program 2:143`.
use std::hint::black_box;

fn main() {
    println!("{}", black_box(i128::MIN + 5).saturating_sub(black_box(9)));
    println!("{}", black_box(u128::MAX - 1).saturating_add(black_box(3)));
}
