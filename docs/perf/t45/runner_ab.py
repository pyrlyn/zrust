"""Old vs new zrust-jit on one rust-analyzer build: launch to `--version`, and launch to a verified LSP answer."""
import csv, subprocess, sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import bench_lsp
ab = Path(sys.argv[2]); rounds = int(sys.argv[3])
out = csv.writer(open(ab / "ab.csv", "w"), lineterminator="\n")
out.writerow(["round", "runner", "version_s", "lsp_total_s", "init_s", "request_s"])
for r in range(1, rounds + 1):
    for v in (("old", "new") if r % 2 else ("new", "old")):
        binary = ab / f"ra-{v}"
        s = time.perf_counter()
        text = subprocess.run([binary, "--version"], capture_output=True, text=True, check=True).stdout.strip()
        version = time.perf_counter() - s
        if text != "rust-analyzer 0.0.0":
            raise RuntimeError(text)
        symbol = f"probe_{v}_{r}"
        s = time.perf_counter()
        init, request, end, _ = bench_lsp.probe(binary, ab / "editor", "", symbol, ab / f"vim-{v}-{r}.log")
        out.writerow([r, v, f"{version:.4f}", f"{end - s:.4f}", init, request])
        print(r, v, round(version, 3), round(end - s, 3), flush=True)
