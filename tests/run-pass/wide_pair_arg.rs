// expect-stdout: wide Rust pair arguments ok
// zjit: strict

#[cfg(any(all(target_arch = "aarch64", target_vendor = "apple"), all(target_arch = "x86_64", target_os = "linux")))]
mod tested {
    use std::hint::black_box;

    #[derive(Copy, Clone)]
    struct ActionId(u128);
    #[derive(Copy, Clone)]
    struct SigId { signal: i32, action: ActionId }

    #[inline(never)]
    fn take(id: SigId) -> u64 {
        (id.action.0 as u64).rotate_left(7) ^ ((id.action.0 >> 64) as u64).rotate_right(13) ^ id.signal as i64 as u64
    }

    #[inline(never)]
    fn odd(before: u64, id: SigId, after: u64) -> u64 {
        before.rotate_left(3) ^ take(id) ^ after.rotate_right(9)
    }

    #[inline(never)]
    fn indirect_result(before: u64, id: SigId) -> SigId {
        SigId { signal: id.signal.wrapping_add(1), action: ActionId(id.action.0 ^ before as u128) }
    }

    pub fn run() {
        let lo = black_box(0x1234_abcd_1234_abcd_u64);
        let hi = black_box(0x9876_fedc_8765_4321_u64);
        let sig = black_box(-987654321_i32);
        let before = black_box(0xaabbccddeeff0011_u64);
        let after = black_box(0x1122334455667788_u64);
        let id = SigId { signal: sig, action: ActionId((hi as u128) << 64 | lo as u128) };
        let expected = lo.rotate_left(7) ^ hi.rotate_right(13) ^ sig as i64 as u64;
        assert!(take(id) == expected);
        assert!(odd(before, id, after) == before.rotate_left(3) ^ expected ^ after.rotate_right(9));
        let result = indirect_result(before, id);
        assert!(result.signal == sig.wrapping_add(1));
        assert!(result.action.0 == id.action.0 ^ before as u128);
    }
}

fn main() {
    #[cfg(any(all(target_arch = "aarch64", target_vendor = "apple"), all(target_arch = "x86_64", target_os = "linux")))]
    tested::run();
    println!("wide Rust pair arguments ok");
}
