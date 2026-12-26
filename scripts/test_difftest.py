"""Tests of scripts/difftest.py that need no compiler: the generator, the parsing and the summary."""

import contextlib
import hashlib
import io
import json
import sys
import tempfile
import unittest
from types import SimpleNamespace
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


class Minimizer(unittest.TestCase):
    """`minimize` against a stand-in compiler that decides from marker lines, so that each reduction it accepts is
    known: it must keep the failure it started from, never turn it into another one."""

    class Program:
        # Function 1 fails and calls 0; function 2 is unrelated.
        def __init__(self, body):
            self.funcs = {0: SimpleNamespace(deps=set()), 1: SimpleNamespace(deps={0}), 2: SimpleNamespace(deps=set())}
            self.body = body

        def closure(self, roots):
            keep = set(roots)
            for i in list(keep):
                keep |= self.funcs[i].deps
            return keep

        def text(self, keep=None):
            keep = set(self.funcs) if keep is None else keep
            return "\n".join([f"fn f{i}" for i in sorted(keep)] + self.body) + "\n"

    @staticmethod
    def compiler(tools, text, configs):
        """VALID: stock rustc accepts it. BUG: f1 prints the wrong value, while GUARD and UNSUP are there; without
        GUARD zrust fails to compile it, without UNSUP zjit refuses it. SHAPE picks one of two error messages."""
        lines = text.splitlines()
        if "VALID" not in lines:
            return {"status": "generator-error", "outcomes": {}}
        outcome = {"result": "match", "detail": ""}
        if "BUG" in lines and "UNSUP" not in lines:
            outcome = {"result": "refused", "detail": "`f1`: the rvalue `x` is not supported by zjit"}
        elif "BUG" in lines and "GUARD" not in lines:
            shape = "a value that is not a scalar" if "SHAPE" in lines else "element 3 of an array of 2"
            outcome = {"result": "error",
                       "detail": f"zrust-codegen: p.p.{len(lines)}-cgu.0.rcgu.zrmir: `f1`: bb{len(lines)}[0]: "
                                 f"the ZRMIR is inconsistent: {shape}"}
        elif "BUG" in lines:
            outcome = {"result": "mismatch", "detail": "expected `f1 = 1 `, got `f1 = 2 `"}
        return {"status": "ok", "outcomes": {configs[0]: outcome}}

    def reduce(self, body):
        program = self.Program(body)
        record = self.compiler(None, program.text(), ["zjit-O0"])
        with patch.object(difftest, "check_program", side_effect=self.compiler):
            text = difftest.minimize(None, program, "zjit-O0", record, log=lambda _: None)
        return record, text.splitlines()

    def test_a_mismatch_does_not_become_a_compile_error_or_a_refusal(self):
        record, lines = self.reduce(["filler", "VALID", "GUARD", "filler", "BUG", "UNSUP", "filler"])
        self.assertEqual(record["outcomes"]["zjit-O0"]["result"], "mismatch")
        # Each removal of GUARD or UNSUP would still "fail", as an error or a refusal: both stay.
        self.assertEqual(sorted(lines), sorted(["VALID", "GUARD", "BUG", "UNSUP"]))
        again = self.compiler(None, "\n".join(lines), ["zjit-O0"])
        self.assertEqual(difftest.failure_signature(again, "zjit-O0"), ("mismatch", 1))

    def test_an_error_keeps_its_message_but_not_its_numbers(self):
        record, lines = self.reduce(["filler", "VALID", "filler", "BUG", "UNSUP", "SHAPE", "filler", "filler"])
        self.assertEqual(record["outcomes"]["zjit-O0"]["result"], "error")
        # The unit and block numbers follow the length; the message without SHAPE is another error.
        self.assertEqual(sorted(lines), sorted(["VALID", "BUG", "UNSUP", "SHAPE"]))

    def test_a_program_stock_rustc_rejects_is_never_accepted(self):
        _, lines = self.reduce(["VALID", "GUARD", "BUG", "UNSUP"])
        self.assertIn("VALID", lines)

    def test_nothing_is_reduced_without_a_failure_to_keep(self):
        for body in (["VALID", "BUG", "filler"], ["VALID", "filler"]):
            with self.subTest(body=body):
                record, lines = self.reduce(body)
                self.assertIsNone(difftest.failure_signature(record, "zjit-O0"))
                self.assertEqual(lines, self.Program(body).text().splitlines())

    def test_failure_signature_ignores_units_names_and_numbers(self):
        def error(detail):
            return {"status": "ok", "outcomes": {"auto-O0": {"result": "error", "detail": detail}}}
        a = error("zrust-codegen: p.p.abc-cgu.1.rcgu.zrmir: `f3`: bb7[2]: the ZRMIR is inconsistent: element 3 of an array of 2")
        b = error("zrust-codegen: p.p.def-cgu.0.rcgu.zrmir: `f9`: bb1[0]: the ZRMIR is inconsistent: element 4 of an array of 3")
        c = error("zrust-codegen: p.p.def-cgu.0.rcgu.zrmir: `f9`: bb1[0]: the ZRMIR is inconsistent: a value that is not a scalar")
        self.assertEqual(difftest.failure_signature(a, "auto-O0"), difftest.failure_signature(b, "auto-O0"))
        self.assertNotEqual(difftest.failure_signature(a, "auto-O0"), difftest.failure_signature(c, "auto-O0"))
        self.assertIsNone(difftest.failure_signature({"status": "invalid", "outcomes": {}}, "auto-O0"))

    def test_only_a_reduced_program_that_fails_the_same_way_becomes_a_fixture(self):
        mismatch = {"status": "ok", "outcomes": {"zjit-O0": {"result": "mismatch", "detail": "expected `f1 = 1 `, got `f1 = 2 `"}}}
        for reduced, written in ((mismatch, True), ({"status": "ok", "outcomes": {"zjit-O0": {"result": "match", "detail": ""}}}, False),
                                 ({"status": "ok", "outcomes": {"zjit-O0": {"result": "error", "detail": "the ZRMIR is inconsistent"}}}, False)):
            def compiler(tools, text, configs, keep=None):
                return json.loads(json.dumps(mismatch if text != "reduced\n" else reduced))

            with self.subTest(reduced=reduced), tempfile.TemporaryDirectory() as out, \
                    patch.object(difftest, "find_tools", return_value=difftest.Tools("rustc", "zrust", 1)), \
                    patch.object(difftest, "check_program", side_effect=compiler), \
                    patch.object(difftest, "minimize", return_value="reduced\n"), \
                    patch.object(difftest, "fixture", return_value="// fixture\n") as fixture, \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(difftest.main(["--program", "1:0", "--configs", "zjit-O0", "--minimize", "--save-fixtures", out]), 1)
                self.assertEqual(fixture.called, written)
                self.assertEqual(bool(list(Path(out).iterdir())), written)


GOLDEN_SEED_1 = "72468687642624aab573cd3f8dbcff647981ede7a76d0a47fd6ae6a421a1de3c"
GOLDEN_SEED_1_BEFORE_JOINS = "1cf32bd5774809230fde875ee1e7648a2a9642b11139e755282f0c5e6eb76b76"

if __name__ == "__main__":
    unittest.main()
