// A function with a name of its own: what an executable exports when it is asked to export anything.

#[unsafe(no_mangle)]
pub extern "C" fn zrust_test_named_export() -> u32 {
    7
}

fn main() {
    println!("{}", zrust_test_named_export());
}
