use std::hint::black_box;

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

unsafe extern "Rust" {
    fn pair_odd(before: u64, id: SigId, after: u64) -> u64;
    fn pair_sret(before: u64, id: SigId) -> SigId;
    fn pair_both(before: u64, pair: Both, flagged: Flagged) -> u128;
    fn pair_tail(tail: Tail, after: Option<i128>) -> Option<i128>;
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
    let wide = id.action.0;
    let (x, y) = (black_box(wide.rotate_left(17)), black_box(!wide));
    for flag in [false, true] {
        let flagged = Flagged(black_box(flag), black_box(wide ^ 3));
        let expected = x.rotate_left(5) ^ y.rotate_right(11) ^ before as u128 ^ if flag { wide ^ 3 } else { !(wide ^ 3) };
        assert!(unsafe { pair_both(before, Both(x, y), flagged) } == expected);
    }
    let tail = Tail(black_box(-(wide as i128 >> 3)), black_box(sig as u32));
    let after = black_box(wide.rotate_right(29) as i128);
    assert!(unsafe { pair_tail(tail, Some(after)) } == Some(after.wrapping_mul(tail.0) ^ tail.1 as i128));
    assert!(unsafe { pair_tail(tail, black_box(None)) }.is_none());
    println!("wide Rust pair interop ok");
}
