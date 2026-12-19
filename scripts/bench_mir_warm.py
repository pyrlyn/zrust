"""Compare checked MIR with and without running Cargo on repeat launches in rust-analyzer."""
from bench_mir_cache import benchmark

MODES = ["stock", "mir", "warm"]

if __name__ == "__main__":
    benchmark(__doc__, MODES, MODES)
