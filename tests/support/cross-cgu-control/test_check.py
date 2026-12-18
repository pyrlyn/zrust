"""Guard against false-positive results when the fixture does not discriminate."""

import unittest

import check


class CheckTest(unittest.TestCase):
    def test_only_an_equal_answer_and_removed_branch_pass(self):
        matrix = {
            "off": {"answer": check.EXPECTED, "branch": ["BR26"]},
            "default": {"answer": check.EXPECTED, "branch": []},
        }
        check.verify_matrix(matrix)
        matrix["default"]["branch"] = ["BR26"]
        with self.assertRaisesRegex(ValueError, "branch only"):
            check.verify_matrix(matrix)
        matrix["default"]["branch"] = []
        matrix["off"]["branch"] = []
        with self.assertRaisesRegex(ValueError, "branch only"):
            check.verify_matrix(matrix)
        matrix["off"]["branch"] = ["BR26"]
        matrix["default"]["answer"] = "stale"
        with self.assertRaisesRegex(ValueError, "wrong program answer"):
            check.verify_matrix(matrix)
