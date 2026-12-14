mod a { pub fn f(x: u32) -> u32 { dep::helper(x) + 1 } }
mod b { pub fn g(t: &dep::Thing) -> u32 { t.get() * 2 } }
mod c { pub fn h(v: &[u32]) -> u32 { v.iter().sum() } }
fn main() { let t = dep::Thing(4); println!("{}", a::f(1) + b::g(&t) + c::h(&[1, 2, 3])); }
