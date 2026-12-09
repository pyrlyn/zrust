#![crate_type = "lib"]

#[derive(Copy, Clone)]
pub struct ActionId(pub u128);
#[derive(Copy, Clone)]
pub struct SigId { pub signal: i32, pub action: ActionId }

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
