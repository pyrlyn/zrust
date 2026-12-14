// A call of a C-variadic function with a float among its unnamed arguments, which zjit refuses: an error under
// `ZRUST_BACKEND=zjit`, LLVM's by default.
use std::hint::black_box;

unsafe extern "C" {
    fn snprintf(buffer: *mut u8, size: usize, format: *const u8, ...) -> i32;
}

fn main() {
    let mut buffer = [0u8; 8];
    let length = unsafe { snprintf(buffer.as_mut_ptr(), buffer.len(), b"%.0f\0".as_ptr(), black_box(-2.0f64)) };
    println!("{}", std::str::from_utf8(&buffer[..length as usize]).unwrap());
}
