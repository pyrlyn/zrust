"""Two native runners on one build: launch to `--version`, and launch to a checked LSP answer, alternating."""
import argparse
import csv
import subprocess
import time
from pathlib import Path

import bench_lsp

RUNNERS = ("old", "new")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, required=True,
                        help="holds the launchers ra-old and ra-new (`exec <runner> <manifest> \"$@\"`) and editor/")
    parser.add_argument("--version", required=True, help="what `--version` must print, e.g. `rust-analyzer 0.0.0`")
    parser.add_argument("--rounds", type=int, default=30)
    args = parser.parse_args()
    root = args.dir.resolve(strict=True)
    launchers = {v: (root / f"ra-{v}").resolve(strict=True) for v in RUNNERS}
    editor = (root / "editor").resolve(strict=True)
    with (root / "ab.csv").open("w") as stream:
        out = csv.writer(stream, lineterminator="\n")
        out.writerow(["round", "runner", "version_s", "lsp_total_s", "init_s", "request_s"])
        for r in range(1, args.rounds + 1):
            # Each round swaps which runner goes first.
            for v in RUNNERS if r % 2 else RUNNERS[::-1]:
                start = time.perf_counter()
                text = subprocess.run([launchers[v], "--version"], capture_output=True, text=True, check=True).stdout
                version = time.perf_counter() - start
                if text.strip() != args.version:
                    raise RuntimeError(f"{v} printed {text!r}")
                start = time.perf_counter()
                init, request, end, _ = bench_lsp.probe(launchers[v], editor, "", f"probe_{v}_{r}", root / f"vim-{v}-{r}.log")
                out.writerow([r, v, f"{version:.4f}", f"{end - start:.4f}", init, request])
                stream.flush()
                print(r, v, round(version, 3), round(end - start, 3), flush=True)


if __name__ == "__main__":
    main()
