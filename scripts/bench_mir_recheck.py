"""Compare stock Rust, warm MIR and direct rustc rechecks after real rust-analyzer edits."""
from bench_mir_cache import benchmark

MODES = ["stock", "warm", "recheck"]

if __name__ == "__main__":
    benchmark(__doc__, MODES, MODES)
