// A hot call between two modules that is still a call after rustc's MIR inliner: `mix::blend` checks its argument, so
// it is no leaf, and rustc puts it in the codegen unit of its module alone. An optimizer that sees both units inlines
// it, drops the check (`alpha` is a constant of the caller) and vectorizes the loop.
mod mix {
    pub fn blend(a: u32, b: u32, alpha: u32) -> u32 {
        assert!(alpha <= 256, "an alpha of {alpha} is more than opaque");
        (a * alpha + b * (256 - alpha)) >> 8
    }
}
mod row {
    pub fn blend(out: &mut [u32], top: &[u32], bottom: &[u32]) {
        for ((out, &a), &b) in out.iter_mut().zip(top).zip(bottom) {
            *out = crate::mix::blend(a, b, 77);
        }
    }
}
fn main() {
    let top: Vec<u32> = (0..4096).map(|n| n * 7 % 256).collect();
    let bottom: Vec<u32> = (0..4096).map(|n| n * 13 % 256).collect();
    let mut out = vec![0; 4096];
    let mut total = 0u64;
    for _ in 0..std::hint::black_box(200_000) {
        row::blend(&mut out, std::hint::black_box(&top), std::hint::black_box(&bottom));
        total += u64::from(std::hint::black_box(&out)[4095]);
    }
    println!("{total} {}", out.iter().map(|&x| u64::from(x)).sum::<u64>());
}
