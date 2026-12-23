"""Compare stock Rust, T68 and direct transitive rechecks after editing rust-analyzer's stdx. Use --upstream-parser for the unchanged-output control."""
import argparse

import bench_mir_adapter as adapter
import bench_mir_native as native
from bench_mir_cache import benchmark

MODES = ["stock", "deps", "transitive"]


def prepare(root):
    native.prepare(root)
    # The pinned parser already depends on stdx but its whitespace predicate
    # is local. Make the existing edge observable before any timed launch.
    expr = "frontmatter::is_whitespace(c)"
    adapter.replace_once(root / "crates/parser/src/lib.rs", expr, expr + " || stdx::char_has_case(c)")


def main():
    options = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    options.add_argument("--upstream-parser", action="store_true")
    args, rest = options.parse_known_args()
    benchmark(__doc__, MODES, native_packages=[native.PROBE], argv=rest,
              transitive=native.UPSTREAM if args.upstream_parser else native.OBSERVABLE,
              prepare=native.prepare if args.upstream_parser else prepare)


if __name__ == "__main__":
    main()
