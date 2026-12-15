// The library of tests/multi-crate/main.rs: a static, an exported C function, a generic, a function the caller
// may inline across the crate boundary, one it may not, and a panic that unwinds into the other crate.
pub static TABLE: [u32; 4] = [3, 5, 7, 11];
#[inline(never)]
pub fn scale(x: u64) -> u64 { x.wrapping_mul(TABLE[(x & 3) as usize] as u64) }
pub fn plain(x: u64) -> u64 { x ^ (x >> 7) }
pub fn generic<T: Into<u64>>(x: T) -> u64 { plain(x.into()) + 1 }
#[unsafe(no_mangle)]
pub extern "C" fn dep_exported(x: u32) -> u32 { x.rotate_left(5) }
pub fn checked(x: u32) -> u32 { if x == 13 { panic!("unlucky {x}") } x * 2 }
