// A thread-local static of a size that says at once whether it was counted in bytes: 24, aligned to 8.
#![feature(thread_local)]

#[unsafe(no_mangle)]
#[thread_local]
pub static zrust_test_tls: std::cell::Cell<[u64; 3]> = std::cell::Cell::new([1, 2, 3]);

fn main() {
    zrust_test_tls.set([4, 5, 6]);
    println!("{:?}", zrust_test_tls.get());
}
