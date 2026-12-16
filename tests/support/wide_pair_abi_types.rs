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

// A 128-bit integer past the argument registers of Apple's AArch64: whole on the stack at a multiple of 16, with the
// register left over unused; and one beside a float, each half in registers of its own kind.
#[derive(Copy, Clone)]
pub struct Weighted(pub f64, pub u128);
#[derive(Copy, Clone)]
pub struct Scaled(pub i128, pub f32);

pub fn wide_digest(parts: &[u128]) -> u128 {
    parts.iter().fold(0x6c62272e07bb014262b821756295c58d, |h: u128, part| (h ^ part).wrapping_mul(0x1000000000000000000013b).rotate_left(41))
}

// Aggregates of at most 8 bytes, which the Rust ABI casts to one integer of their size (`i24`, `i16`, `i32`, `i48`,
// `i56`). Past the argument registers Apple's AArch64 gives each the slot of that integer rounded up to a power of two
// (`[u16; 2]` a 4-aligned one, more than its own alignment), packed with the narrow scalar after them.
#[derive(Copy, Clone)]
pub struct Rgb(pub u8, pub u8, pub u8);

pub fn cast_digest(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, rgb: Rgb, two: [u8; 2], halves: [u16; 2], six: [u8; 6], again: Rgb, tail: u8, seven: [u8; 7]) -> u64 {
    let mut h = a ^ b.rotate_left(1) ^ c.rotate_left(2) ^ d.rotate_left(3) ^ e.rotate_left(4) ^ f.rotate_left(5) ^ g.rotate_left(6);
    let bytes = [rgb.0, rgb.1, rgb.2].into_iter().chain(two).chain(halves.into_iter().flat_map(u16::to_le_bytes)).chain(six).chain([again.0, again.1, again.2, tail]).chain(seven);
    for byte in bytes {
        h = (h ^ byte as u64).wrapping_mul(0x100000001b3);
    }
    h
}
