use std::hint::black_box;

#[path = "wide_pair_abi_types.rs"]
mod types;
pub use types::*;

unsafe extern "Rust" {
    fn pair_odd(before: u64, id: SigId, after: u64) -> u64;
    fn pair_sret(before: u64, id: SigId) -> SigId;
    fn pair_both(before: u64, pair: Both) -> u128;
    fn pair_flagged(before: u64, flagged: Flagged) -> u128;
    fn pair_tail(tail: Tail, scale: i64) -> Option<i128>;
    fn pair_option(after: Option<i128>, scale: i64) -> Option<i128>;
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
    assert!(unsafe { pair_both(before, Both(x, y)) } == x.rotate_left(5) ^ y.rotate_right(11) ^ before as u128);
    for flag in [false, true] {
        let flagged = Flagged(black_box(flag), black_box(wide ^ 3));
        assert!(unsafe { pair_flagged(before, flagged) } == before as u128 ^ if flag { wide ^ 3 } else { !(wide ^ 3) });
    }
    let tail = Tail(black_box(-(wide as i128 >> 3)), black_box(sig as u32));
    let scale = black_box(sig as i64);
    assert!(unsafe { pair_tail(tail, scale) } == Some(tail.0.wrapping_mul(scale as i128) ^ tail.1 as i128));
    assert!(unsafe { pair_tail(tail, black_box(0)) }.is_none());
    let after = black_box(wide.rotate_right(29) as i128);
    assert!(unsafe { pair_option(Some(after), scale) } == Some(after.wrapping_mul(scale as i128)));
    assert!(unsafe { pair_option(black_box(None), scale) }.is_none());
    println!("wide Rust pair interop ok");
}
