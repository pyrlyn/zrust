"""Compare stock Rust and two MIR modes after editing rust-analyzer's stdx.
Use --shared for two consumers and --upstream-parser for the unchanged-output control."""
import argparse
from dataclasses import dataclass

import bench_mir_adapter as adapter
import bench_mir_native as native
from bench_mir_cache import benchmark


@dataclass(frozen=True)
class TransitiveEdit:
    shared: bool
    upstream: bool

    @property
    def direct_mode(self):
        return "shared" if self.shared else "transitive"

    @property
    def dependencies(self):
        return ["bridge", "parser", "stdx"] if self.shared else ["parser", "stdx"]

    @property
    def description(self):
        if self.shared:
            return ("unmodified parser source and a bridge dependency" if self.upstream else
                    "parser extended to call stdx::char_has_case directly and through bridge::has_case")
        return "unmodified parser" if self.upstream else "parser extended to call stdx::char_has_case"

    def prepare(self, root):
        parser = root / "crates/parser"
        predicate = "stdx::char_has_case(c)"
        if self.shared:
            native.add_member(root, "bridge", "stdx", b"""#[inline(never)]
pub fn has_case(c: char) -> bool {
    stdx::char_has_case(c)
}
""")
            adapter.replace_once(parser / "Cargo.toml", "[dependencies]",
                                 '[dependencies]\nbridge = { path = "../bridge" }')
            # Matching U+00A0 as whitespace requires both consumers of the changed stdx.
            predicate = f"({predicate} && bridge::has_case(c))"
        if not self.upstream:
            expr = "frontmatter::is_whitespace(c)"
            adapter.replace_once(parser / "src/lib.rs", expr, expr + " || " + predicate)
        native.prepare(root, shared=self.shared)


def main():
    options = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    options.add_argument("--shared", action="store_true")
    options.add_argument("--upstream-parser", action="store_true")
    args, rest = options.parse_known_args()
    edit = TransitiveEdit(args.shared, args.upstream_parser)
    modes = ["stock", "transitive" if edit.shared else "deps", edit.direct_mode]
    benchmark(__doc__, modes, native_packages=[native.PROBE], argv=rest,
              transitive=edit, prepare=edit.prepare)


if __name__ == "__main__":
    main()
