// The address of a symbol that may be missing. rustc's LLVM backend makes it from the `#[linkage]` of the foreign
// static; read as an ordinary static, it is a reference to the symbol itself, which fails to link or, where the
// symbol exists, reads the bytes at it.
#![feature(linkage)]
#![allow(internal_features)]

unsafe extern "C" {
    #[linkage = "extern_weak"]
    static zrust_test_missing: *const u8;
}

fn main() {
    println!("missing {}", unsafe { zrust_test_missing.is_null() });
}
