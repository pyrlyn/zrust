//! Only rustc calls Rust functions here. The runner exchanges whole C integers.
//! A bad scalar must be distinguishable from a negative predicate result.

#[inline(always)]
fn checked(x: u32, predicate: fn(char) -> bool) -> u32 {
    match char::from_u32(x) {
        Some(c) => u32::from(predicate(c)),
        None => 2,
    }
}

#[cfg(zrust_parser)]
#[unsafe(no_mangle)]
pub extern "C" fn zrust_mir_parser(x: u32) -> u32 {
    checked(x, parser::is_rust_whitespace)
}

#[cfg(not(zrust_parser))]
#[unsafe(no_mangle)]
pub extern "C" fn zrust_mir_lower(x: u32) -> u32 {
    checked(x, char::is_lowercase)
}

#[cfg(not(zrust_parser))]
#[unsafe(no_mangle)]
pub extern "C" fn zrust_mir_upper(x: u32) -> u32 {
    checked(x, char::is_uppercase)
}
