use std::hint::black_box;
#[inline(never)]
fn mix(x: u64) -> u64 { x.reverse_bits() ^ (x as u32).reverse_bits() as u64 ^ (x as u16).reverse_bits() as u64 ^ (x as u8).reverse_bits() as u64 }
fn main() {
    let n: u64 = black_box(20_000_000);
    let mut acc = 0u64;
    let mut x = 0x9e37_79b9_7f4a_7c15u64;
    for _ in 0..n { x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); acc = acc.wrapping_add(mix(x)); }
    println!("{acc:x}");
}
