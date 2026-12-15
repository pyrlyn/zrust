use std::hint::black_box;
#[derive(Copy, Clone)]
struct ActionId(u128);
#[derive(Copy, Clone)]
struct SigId { signal: i32, action: ActionId }
#[inline(never)]
fn spill(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, id: SigId) -> u64 {
    a ^ b ^ c ^ d ^ e ^ f ^ (id.action.0 as u64) ^ ((id.action.0 >> 64) as u64) ^ id.signal as i64 as u64
}
fn main() {
    let id = SigId { signal: -1, action: ActionId((2u128 << 64) | 3) };
    assert!(spill(black_box(1), 2, 3, 4, 5, 6, id) == (1^2^3^4^5^6^2^3^u64::MAX));
    println!("wide pair stack control ok");
}
