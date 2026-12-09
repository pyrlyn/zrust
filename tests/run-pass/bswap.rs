// expect-stdout: bswap ok
// zjit: strict

use std::hint::black_box;

fn main() {
    let wide = 0x0123456789abcdef_1020304050607080u128;
    let reversed = 0x8070605040302010_efcdab8967452301u128;
    // Nonconstant operands exercise the native permutation rather than folding the operation in MIR.
    assert!(black_box(0xa5u8).swap_bytes() == 0xa5);
    assert!(black_box(-91i8).swap_bytes() == -91);
    assert!(black_box(0x80ffu16).swap_bytes() == 0xff80);
    assert!(black_box(0x80ffu16 as i16).swap_bytes() == 0xff80u16 as i16);
    assert!(black_box(0x80ff_1234u32).swap_bytes() == 0x3412_ff80);
    assert!(black_box(0x0123_80ffi32).swap_bytes() == 0xff80_2301u32 as i32);
    assert!(black_box(0x0123456789abcdefu64).swap_bytes() == 0xefcdab8967452301);
    assert!(black_box(0x0123456789abcdefi64).swap_bytes() == 0xefcdab8967452301u64 as i64);
    assert!(black_box(wide).swap_bytes() == reversed);
    assert!(black_box(wide as i128).swap_bytes() == reversed as i128);
    assert!(black_box(1usize).swap_bytes() == 1usize << (usize::BITS - 8));
    assert!(black_box(1isize).swap_bytes() == 1isize << (isize::BITS - 8));
    assert!(black_box(-1i16).swap_bytes() == -1);
    assert!(black_box(0u128).swap_bytes() == 0);
    assert!(black_box(u128::MAX).swap_bytes() == u128::MAX);
    // Reversing twice gives the original, including a sign bit in each end byte.
    assert!(black_box(0x80aa55ffu32).swap_bytes().swap_bytes() == 0x80aa55ff);
    assert!(black_box(reversed).swap_bytes() == wide);
    println!("bswap ok");
}
