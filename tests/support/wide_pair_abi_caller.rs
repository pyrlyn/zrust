use std::hint::black_box;

#[derive(Copy, Clone)]
pub struct ActionId(pub u128);
#[derive(Copy, Clone)]
pub struct SigId { pub signal: i32, pub action: ActionId }

unsafe extern "Rust" {
    fn pair_odd(before: u64, id: SigId, after: u64) -> u64;
    fn pair_sret(before: u64, id: SigId) -> SigId;
}

fn main() {
    let lo = black_box(0x1234_abcd_1234_abcd_u64);
    let hi = black_box(0x9876_fedc_8765_4321_u64);
    let sig = black_box(-987654321_i32);
    let before = black_box(0xaabbccddeeff0011_u64);
    let after = black_box(0x1122334455667788_u64);
    let id = SigId { signal: sig, action: ActionId((hi as u128) << 64 | lo as u128) };
    let expected = before.rotate_left(3) ^ lo.rotate_left(7) ^ hi.rotate_right(13) ^ sig as i64 as u64 ^ after.rotate_right(9);
    assert!(unsafe { pair_odd(before, id, after) } == expected);
    let result = unsafe { pair_sret(before, id) };
    assert!(result.signal == sig.wrapping_add(1));
    assert!(result.action.0 == id.action.0 ^ before as u128);
    println!("wide Rust pair interop ok");
}
