"""Compare stock Rust, root rechecks and direct dependency rechecks after editing rust-analyzer's parser."""
from bench_mir_cache import benchmark
from bench_mir_native import PROBE

MODES = ["stock", "recheck", "deps"]

if __name__ == "__main__":
    benchmark(__doc__, MODES, native_packages=[PROBE])
