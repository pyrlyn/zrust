#![crate_type = "lib"]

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

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_odd(before: u64, id: SigId, after: u64) -> u64 {
    before.rotate_left(3) ^ (id.action.0 as u64).rotate_left(7) ^ ((id.action.0 >> 64) as u64).rotate_right(13)
        ^ id.signal as i64 as u64 ^ after.rotate_right(9)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_sret(before: u64, id: SigId) -> SigId {
    SigId { signal: id.signal.wrapping_add(1), action: ActionId(id.action.0 ^ before as u128) }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_both(before: u64, pair: Both, flagged: Flagged) -> u128 {
    pair.0.rotate_left(5) ^ pair.1.rotate_right(11) ^ before as u128 ^ if flagged.0 { flagged.1 } else { !flagged.1 }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn pair_tail(tail: Tail, after: Option<i128>) -> Option<i128> {
    after.map(|after| after.wrapping_mul(tail.0) ^ tail.1 as i128)
}
