// A program run in JIT mode with debug info (docs/ZJIT.md, "JIT mode"): a panic in its library `unwind_dep.rs`
// crosses the library's codegen units and runs a `Drop` before `catch_unwind` takes it.

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let caught = std::panic::catch_unwind(|| unwind_dep::guard::guarded(std::hint::black_box(3)));
    println!("caught {}", caught.is_err());
}
