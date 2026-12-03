// Direct and indirect ABI, with a separate genuine nonempty vararg control.
use std::hint::black_box;

unsafe extern "C" {
    fn zrust_fixed_probe(a: i32, b: u64, p: *const u64, ...) -> u64;
    #[cfg(with_extra)]
    fn zrust_extra_probe(a: i32, ...) -> i32;
}

fn main() {
    let a = black_box(-19i32);
    let b = black_box(0x1234_5678_9abc_def0u64);
    let value = black_box(0xfedc_ba98_7654_3210u64);
    let p = &value as *const u64;
    let expected = (a as i64 as u64) ^ b ^ value;
    #[cfg(not(with_indirect))]
    assert!(unsafe { zrust_fixed_probe(a, b, p) } == expected);
    #[cfg(with_indirect)]
    {
        let callee = black_box(zrust_fixed_probe as unsafe extern "C" fn(i32, u64, *const u64, ...) -> u64);
        assert!(unsafe { callee(a, b, p) } == expected);
    }
    #[cfg(with_extra)]
    assert!(unsafe { zrust_extra_probe(black_box(19), black_box(23i32)) } == 42);
    println!("fixed C variadic ABI ok");
}
