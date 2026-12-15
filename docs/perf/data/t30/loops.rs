// Counting loops with checked arithmetic, a bounds-checked index and comparisons: what T30 changes, without calls.
#[inline(never)]
fn work(data: &[u32; 1024], rounds: u64) -> u64 {
    let mut total = 0u64;
    let mut r = 0u64;
    while r < rounds {
        let mut i = 0usize;
        while i < data.len() {
            if data[i] > 512 {
                total += data[i] as u64;
            } else {
                total += 1;
            }
            i += 1;
        }
        r += 1;
    }
    total
}

fn main() {
    let mut data = [0u32; 1024];
    let mut i = 0;
    while i < data.len() {
        data[i] = (i as u32 * 7919) % 1024;
        i += 1;
    }
    println!("{}", work(std::hint::black_box(&data), std::hint::black_box(200_000)));
}
