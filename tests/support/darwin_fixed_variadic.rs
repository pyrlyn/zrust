// Direct GP-only named/unnamed ABI and separate conservative refusal controls.
use std::hint::black_box;

#[cfg(with_aggregate)]
#[repr(C)]
struct Pair {
    a: u64,
    b: u64,
}

unsafe extern "C" {
    fn zrust_fixed_probe(a: i32, b: u64, p: *const u64, ...) -> u64;
    fn zrust_extra_probe(a: i32, ...) -> i32;
    fn zrust_gp_probe(a: i32, p: *const u64, b: u64, ...) -> u64;
    fn zrust_eight_named(
        a: u64,
        b: u64,
        c: u64,
        d: u64,
        e: u64,
        f: u64,
        g: u64,
        h: u64,
        ...
    ) -> u64;
    #[cfg(with_fp)]
    fn zrust_fp_extra(a: u64, ...) -> u64;
    #[cfg(with_named_fp)]
    fn zrust_fp_named(a: f64, ...) -> u64;
    #[cfg(with_named_spill)]
    fn zrust_named_spill(
        a: u64,
        b: u64,
        c: u64,
        d: u64,
        e: u64,
        f: u64,
        g: u64,
        h: u64,
        i: u64,
        ...
    ) -> u64;
    #[cfg(with_aggregate)]
    fn zrust_named_aggregate(a: Pair, ...) -> u64;
    #[cfg(with_narrow)]
    fn zrust_narrow_named(a: i16, ...) -> u64;
    fn zrust_extra_cap(a: u64, ...) -> u64;
    #[cfg(with_cap)]
    fn zrust_extra_sum(n: u64, ...) -> u64;
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn natural(a: i32, p: *const u64, b: u64, c: i32, d: u32, e: u64, q: *const u64) -> u64 {
    unsafe { zrust_gp_probe(a, p, b, c, d, e, q) }
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn all_named(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64, i: u64) -> u64 {
    unsafe { zrust_eight_named(a, b, c, d, e, f, g, h, i) }
}

fn main() {
    let a = black_box(-19i32);
    let b = black_box(0x1234_5678_9abc_def0u64);
    let value = black_box(0xfedc_ba98_7654_3210u64);
    let p = &value as *const u64;
    let expected = (a as i64 as u64) ^ b ^ value;
    assert!(unsafe { zrust_fixed_probe(a, b, p) } == expected);
    assert!(unsafe { zrust_extra_probe(black_box(19), black_box(23i32)) } == 42);
    let c = black_box(-0x1234567i32);
    let d = black_box(0xfedcba98u32);
    let e = black_box(0xa5a5_5a5a_9876_1234u64);
    let q_value = black_box(0x1020_3040_5060_7080u64);
    let q = &q_value as *const u64;
    let mixed = expected ^ (c as i64 as u64) ^ ((d as u64) << 7) ^ e ^ q_value;
    assert!(natural(a, p, b, c, d, e, q) == mixed);
    assert!(
        all_named(1, 2, 3, 4, 5, 6, 7, black_box(8), black_box(9))
            == 1 ^ 2 ^ 3 ^ 4 ^ 5 ^ 6 ^ 7 ^ 8 ^ 9
    );
    #[cfg(with_indirect)]
    {
        let callee =
            black_box(zrust_gp_probe as unsafe extern "C" fn(i32, *const u64, u64, ...) -> u64);
        assert!(unsafe { callee(a, p, b, c, d, e, q) } == mixed);
    }
    #[cfg(with_indirect_fixed)]
    {
        let callee =
            black_box(zrust_fixed_probe as unsafe extern "C" fn(i32, u64, *const u64, ...) -> u64);
        assert!(unsafe { callee(a, b, p) } == expected);
    }
    #[cfg(with_fp)]
    assert!(unsafe { zrust_fp_extra(19, black_box(23.0f64)) } == 42);
    #[cfg(with_named_fp)]
    assert!(unsafe { zrust_fp_named(black_box(19.0f64), 23u64) } == 42);
    #[cfg(with_named_spill)]
    assert!(unsafe { zrust_named_spill(1, 2, 3, 4, 5, 6, 7, 8, 9, 10u64) } == 55);
    #[cfg(with_aggregate)]
    assert!(unsafe { zrust_named_aggregate(Pair { a: 1, b: 2 }, 3u64) } == 6);
    #[cfg(with_narrow)]
    assert!(unsafe { zrust_narrow_named(black_box(23i16), 19u64) } == 23);
    // Nine unnamed arguments past the eight registers: all on the stack.
    assert!(
        unsafe { zrust_extra_cap(1, 2u64, 3u64, 4u64, 5u64, 6u64, 7u64, 8u64, 9u64, 10u64) } == 55
    );
    // 57 unnamed arguments: one named and 64 in all would be zjit's limit.
    #[cfg(with_cap)]
    assert!(unsafe { zrust_extra_sum(57, 1u64, 2u64, 3u64, 4u64, 5u64, 6u64, 7u64, 8u64, 9u64, 10u64, 11u64, 12u64, 13u64, 14u64, 15u64, 16u64, 17u64, 18u64, 19u64, 20u64, 21u64, 22u64, 23u64, 24u64, 25u64, 26u64, 27u64, 28u64, 29u64, 30u64, 31u64, 32u64, 33u64, 34u64, 35u64, 36u64, 37u64, 38u64, 39u64, 40u64, 41u64, 42u64, 43u64, 44u64, 45u64, 46u64, 47u64, 48u64, 49u64, 50u64, 51u64, 52u64, 53u64, 54u64, 55u64, 56u64, 57u64) } == 1653);
    println!("fixed C variadic ABI ok");
}
