// Values of 3, 5 and 6 bytes passed between a codegen unit zjit compiles and one it leaves to LLVM, both ways: the
// two have to agree on the registers of the Rust ABI. Each module is a codegen unit of its own under
// `-C codegen-units=16`; a cast of a 128-bit integer to a pointer, which zjit refuses where it stands (an atomic
// would be a call of `core`'s, compiled in whichever unit uses it), keeps `llvm_side` on LLVM.
use std::hint::black_box;

mod llvm_side {
    use std::hint::black_box;

    /// Refused by zjit: the cast `pointer_with_exposed_provenance` of a 128-bit integer.
    #[inline(never)]
    fn wide(x: u128) -> usize {
        x as *const u8 as usize
    }

    #[inline(never)]
    pub fn rotated(bytes: [u8; 3]) -> [u8; 3] {
        let by = wide(black_box(0));
        [bytes[1 + by], bytes[2], bytes[by]]
    }

    #[inline(never)]
    pub fn widened(bytes: [u8; 3]) -> [u8; 6] {
        let five = crate::zjit_side::padded(bytes);
        [five[0], five[1], five[2], five[3], five[4], 6 + wide(black_box(0)) as u8]
    }
}

mod zjit_side {
    #[inline(never)]
    pub fn padded(bytes: [u8; 3]) -> [u8; 5] {
        [bytes[0], bytes[1], bytes[2], 4, 5]
    }

    #[inline(never)]
    pub fn round_trip(bytes: [u8; 3]) -> ([u8; 3], [u8; 6]) {
        (crate::llvm_side::rotated(bytes), crate::llvm_side::widened(bytes))
    }
}

fn main() {
    let (rotated, widened) = zjit_side::round_trip(black_box([1, 2, 3]));
    println!("{:?} {:?}", rotated, widened);
}
