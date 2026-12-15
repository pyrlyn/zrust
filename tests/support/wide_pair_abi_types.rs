// The types both sides of the wide pair interop agree on, compiled into each.
#[derive(Copy, Clone)]
pub struct ActionId(pub u128);
#[derive(Copy, Clone)]
pub struct SigId { pub signal: i32, pub action: ActionId }
// Pairs with the wide half first, with two wide halves, and with a one-bit narrow half.
#[derive(Copy, Clone)]
pub struct Both(pub u128, pub u128);
#[derive(Copy, Clone)]
pub struct Tail(pub i128, pub u32);
#[derive(Copy, Clone)]
pub struct Flagged(pub bool, pub u128);
// Pairs whose halves go on the stack once the integer registers are taken, narrow halves included: Apple's AArch64
// packs each half at its own natural size and alignment.
#[derive(Copy, Clone)]
pub struct Flag(pub bool, pub u16);
#[derive(Copy, Clone)]
pub struct Mixed(pub f64, pub u32);

pub fn stack_digest(a: &str, b: &str, c: &str, line: Option<u32>, flag: Flag, small: Option<i8>, mixed: Mixed, tail: u8) -> u64 {
    let mut h = 0xcbf29ce484222325u64;
    for part in [a, b, c] {
        for byte in part.bytes() { h = (h ^ byte as u64).wrapping_mul(0x100000001b3); }
        h = h.rotate_left(5) ^ part.len() as u64;
    }
    h ^= line.map_or(7, |line| line as u64 * 31);
    h = h.rotate_left(9) ^ (flag.0 as u64) << 20 ^ flag.1 as u64;
    h = h.rotate_left(11) ^ small.map_or(3, |small| small as i64 as u64);
    h = h.rotate_left(13) ^ mixed.0.to_bits() ^ (mixed.1 as u64) << 1;
    h.rotate_left(3) ^ tail as u64
}
