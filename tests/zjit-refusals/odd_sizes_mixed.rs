// Values of 3, 5 and 6 bytes passed between a codegen unit zjit compiles and one it leaves to LLVM, both ways: the
// two have to agree on the registers of the Rust ABI. Each module is a codegen unit of its own under
// `-C codegen-units=16`; an atomic keeps `llvm_side` on LLVM.
use std::hint::black_box;

mod llvm_side {
    use std::sync::atomic::{AtomicU32, Ordering};

    static CALLS: AtomicU32 = AtomicU32::new(0);

    #[inline(never)]
    pub fn rotated(bytes: [u8; 3]) -> [u8; 3] {
        CALLS.fetch_add(1, Ordering::Relaxed);
        [bytes[1], bytes[2], bytes[0]]
    }

    #[inline(never)]
    pub fn widened(bytes: [u8; 3]) -> [u8; 6] {
        CALLS.fetch_add(1, Ordering::Relaxed);
        let five = crate::zjit_side::padded(bytes);
        [five[0], five[1], five[2], five[3], five[4], 6]
    }

    pub fn calls() -> u32 {
        CALLS.load(Ordering::Relaxed)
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
    println!("{:?} {:?} {}", rotated, widened, llvm_side::calls());
}
