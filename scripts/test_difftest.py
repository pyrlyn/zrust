"""Tests of scripts/difftest.py that need no compiler: the generator, the parsing and the summary."""

import contextlib
import hashlib
import io
import sys
import unittest
from unittest.mock import patch
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import difftest  # noqa: E402


class Generator(unittest.TestCase):
    def test_splitmix64_reference_values(self):
        # The first outputs of splitmix64 from state 0, as in its reference implementation.
        rng = difftest.Rng(0)
        self.assertEqual(rng.next(), 0xE220A8397B1DCDAF)
        self.assertEqual(rng.next(), 0x6E789E6AA1B965F4)

    def test_a_seed_and_an_index_always_make_the_same_program(self):
        for index in range(12):
            with self.subTest(index=index):
                first = difftest.generate(7, index).text()
                again = difftest.generate(7, index).text()
                self.assertEqual(first, again)

    def test_programs_of_seed_1_are_unchanged(self):
        # A seed names the same programs in every report and every issue: a change to the generator that changes
        # them has to change this digest on purpose, and say so. Aggregate joins changed programs 2, 4 and 6.
        digest = hashlib.sha256()
        for index in range(8):
            digest.update(difftest.generate(1, index).text().encode())
        self.assertEqual(digest.hexdigest(), GOLDEN_SEED_1)

    def test_without_aggregate_joins_a_program_is_what_it_was_before_them(self):
        # The joins draw from a stream of their own: switched off, seed 1 gives the programs of the digest before them.
        digest = hashlib.sha256()
        for index in range(8):
            program = difftest.Generator(difftest.program_seed(1, index), aggregate_joins=False).generate()
            self.assertFalse(program.features.aggregate_joins)
            self.assertEqual(program.gen.aggregate_join_count, 0)
            digest.update(program.text().encode())
        self.assertEqual(digest.hexdigest(), GOLDEN_SEED_1_BEFORE_JOINS)
        for index in range(40):
            program = difftest.generate(1, index)
            if not program.features.aggregate_joins:
                self.assertEqual(program.text(), difftest.Generator(difftest.program_seed(1, index), aggregate_joins=False).generate().text())

    def test_aggregate_joins_put_tuples_arrays_and_structs_through_ifs_matches_and_loops(self):
        on = [difftest.generate(1, index) for index in range(40)]
        on = [p for p in on if p.features.aggregate_joins]
        self.assertGreater(len(on), 5)
        self.assertTrue(all(p.gen.aggregate_join_count > 0 for p in on))
        text = "\n".join(p.text() for p in on)
        # The two loop forms: a conditional update in a `for`, and a `break` with the carried value.
        self.assertRegex(text, r"let mut j\d+: \S.*for k\d+ in 0u32\.\.\d+ \{ j\d+ = if ")
        self.assertRegex(text, r"break j\d+; \} j\d+ = ")
        for kind in (r"\(", r"\[", r"S\d+"):
            self.assertRegex(text, r"let mut j\d+: " + kind, kind)

    def test_programs_differ_by_index_and_seed(self):
        texts = {difftest.generate(seed, index).text() for seed in (1, 2) for index in range(6)}
        self.assertEqual(len(texts), 12)

    def test_each_function_has_a_module_and_a_line_in_main(self):
        program = difftest.generate(1, 3)
        text = program.text()
        for index in program.funcs:
            self.assertIn(f"mod m{index} {{", text)
            self.assertIn(f'println!("f{index} = {{}}", o)', text)

    def test_calls_only_go_backwards(self):
        for index in range(20):
            program = difftest.generate(3, index)
            for f in program.funcs.values():
                self.assertTrue(all(d < f.index for d in f.deps), (index, f.index, f.deps))

    def test_c_abi_functions_never_panic(self):
        # A panic cannot leave an `extern "C"` function: it would abort the program instead of being caught.
        seen = 0
        for index in range(40):
            for f in difftest.generate(4, index).funcs.values():
                if f.abi == "C":
                    seen += 1
                    self.assertFalse(f.may_panic)
        self.assertGreater(seen, 0)

    def test_closure_keeps_what_a_function_calls(self):
        program = difftest.generate(1, 5)
        for index, f in program.funcs.items():
            kept = program.closure([index])
            self.assertIn(index, kept)
            self.assertTrue(f.deps <= kept)

    def test_simd_programs_enable_the_feature(self):
        for index in range(40):
            program = difftest.generate(5, index)
            self.assertEqual("#![feature(portable_simd)]" in program.text(), program.features.simd)


class Parsing(unittest.TestCase):
    def test_units_of_an_auto_build(self):
        log = "\n".join([
            "zrust-codegen: p.p.abc-cgu.0.rcgu.zrmir: zjit",
            "zrust-codegen: p.p.abc-cgu.1.rcgu.zrmir: LLVM, zjit refused it: `f`: bb0[1]: the intrinsic `bswap` is not supported by zjit",
            "zrust-codegen: p.p.abc-cgu.2.rcgu.zrmir: zjit",
        ])
        self.assertEqual(difftest.zjit_units(log), 2)
        self.assertEqual(difftest.fallback_reasons(log), ["`f`: bb0[1]: the intrinsic `bswap` is not supported by zjit"])

    def test_refusals_are_told_from_errors(self):
        self.assertTrue(difftest.REFUSAL.search("`f`: an integer of 128 bits is not supported by zjit"))
        self.assertTrue(difftest.REFUSAL.search("the rvalue `aggregate` is not supported yet"))
        self.assertIsNone(difftest.REFUSAL.search("the ZRMIR is inconsistent: element 3 of an array of 2"))

    def test_a_zjit_failure_that_is_no_refusal_is_an_error_even_in_auto(self):
        reason = "`f`: bb0[0]: the ZRMIR is inconsistent: a value that is not a scalar where one belongs"
        self.assertIsNone(difftest.REFUSAL.search(reason))

    def test_first_difference_names_the_function(self):
        detail = difftest.first_difference("f0 = 1 \nf1 = 2 \nexit 0\n", "f0 = 1 \nf1 = 3 \nexit 0\n")
        self.assertEqual(detail, "expected `f1 = 2 `, got `f1 = 3 `")
        record = {"outcomes": {"zjit-O0": {"detail": detail}}}
        self.assertEqual(difftest.mismatched_function(record, "zjit-O0"), 1)
        self.assertEqual(difftest.first_difference("a\nb\n", "a\n"), "expected 2 lines, got 1")

    def test_summary_counts_only_valid_programs(self):
        records = [
            {"status": "ok", "outcomes": {"zjit-O0": {"result": "match"}, "auto-O0": {"result": "match", "zjit_units": 2, "llvm_units": 1}}},
            {"status": "ok", "outcomes": {"zjit-O0": {"result": "refused"}, "auto-O0": {"result": "match", "zjit_units": 0, "llvm_units": 3}}},
            {"status": "invalid", "outcomes": {}},
        ]
        summary = difftest.summarize(records, ["zjit-O0", "auto-O0"])
        self.assertEqual(summary["status"], {"ok": 2, "invalid": 1})
        self.assertEqual(summary["configs"]["zjit-O0"]["results"], {"match": 1, "refused": 1})
        self.assertEqual(summary["configs"]["auto-O0"]["units"], {"zjit": 2, "llvm": 4})

    def test_fixture_panic_line_matches_the_written_source(self):
        source = 'fn main() { panic!("fixture"); }\n'

        def stock(tools, config, path, work):
            line = next(n for n, line in enumerate(path.read_text().splitlines(), 1) if line.startswith("fn main"))
            return difftest.Outcome(config.name, "", output=f"panic at {line}:13\nexit 101\n")

        with patch.object(difftest, "build_and_run", side_effect=stock):
            fixture = difftest.fixture(None, source, "panic.rs", strict=True)
        lines = fixture.splitlines()
        wanted = next(n for n, line in enumerate(lines, 1) if line.startswith("fn main"))
        self.assertIn(f"// expect-stdout: panic at {wanted}:13", lines)
        self.assertIn("// expect-exit: 101", lines)

    def test_fixture_stock_timeout_has_a_useful_error(self):
        timeout = difftest.Outcome("stock-O0", "timeout", detail="stock fixture timed out")
        with patch.object(difftest, "build_and_run", return_value=timeout):
            with self.assertRaisesRegex(ValueError, "stock.*timeout"):
                difftest.fixture(None, "fn main() {}\n", "timeout.rs", strict=False)

    def test_keep_is_refused_for_more_than_one_program(self):
        # One directory would hold the sources and executables of every program at once.
        for argv in (["--keep", "kept"], ["--keep", "kept", "--count", "2"]):
            with self.subTest(argv=argv), self.assertRaises(SystemExit) as refused:
                with contextlib.redirect_stderr(io.StringIO()):
                    difftest.main(argv)
            self.assertEqual(refused.exception.code, 2)


GOLDEN_SEED_1 = "72468687642624aab573cd3f8dbcff647981ede7a76d0a47fd6ae6a421a1de3c"
GOLDEN_SEED_1_BEFORE_JOINS = "1cf32bd5774809230fde875ee1e7648a2a9642b11139e755282f0c5e6eb76b76"

if __name__ == "__main__":
    unittest.main()
