// expect-stdout: ptr mask ok
// zjit: strict
#![feature(ptr_mask)]

use std::hint::black_box;

#[unsafe(no_mangle)]
#[inline(never)]
pub fn mask_const(pointer: *const u8, mask: usize) -> *const u8 {
    pointer.mask(mask)
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn mask_mut(pointer: *mut u8, mask: usize) -> *mut u8 {
    pointer.mask(mask)
}

#[repr(align(16))]
struct Aligned([u8; 16]);

fn main() {
    let mut data = Aligned([0; 16]);
    data.0[0] = 42;
    let base = data.0.as_mut_ptr();
    assert!(base.addr() & 15 == 0);
    for tag in 0..16usize {
        // These are ordinary in-allocation pointers. Clearing the low bits recovers the original
        // address and provenance, then a valid dereference can observe the original byte.
        let tagged = base.wrapping_add(black_box(tag));
        let restored = mask_mut(tagged, black_box(!15usize));
        assert!(restored == base);
        assert!(unsafe { *restored } == 42);
        let restored_const = mask_const(tagged, black_box(!15usize));
        assert!(restored_const == base.cast_const());
        assert!(unsafe { *restored_const } == 42);

        // All-one/zero/dynamic masks and high bits are only compared as addresses, never dereferenced.
        assert!(mask_mut(tagged, black_box(usize::MAX)) == tagged);
        assert!(mask_const(tagged, black_box(0)).is_null());
        let high = black_box(usize::MAX >> 8);
        assert!(mask_const(tagged, high).addr() == (tagged.addr() & high));
        let alternating = black_box(0xaaaa_aaaa_aaaa_aaaau64 as usize);
        assert!(mask_mut(tagged, alternating).addr() == (tagged.addr() & alternating));
    }
    // A recovered pointer can write the same original allocation as well.
    unsafe { *mask_mut(base.wrapping_add(7), black_box(!15usize)) = 91 };
    assert!(data.0[0] == 91);
    println!("ptr mask ok");
}
