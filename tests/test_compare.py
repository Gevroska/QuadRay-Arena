"""Synthetic v1 state streams only."""
import math
import unittest

from tools.compare import Difference, compare


FIELDS = ("command", "origin[0]", "origin[1]")
FLOATING = frozenset(FIELDS[1:])
ONE = 0x3F800000
TWO = 0x40000000
MINUS_TWO = 0xC0000000


class CompareTests(unittest.TestCase):
    def test_shared_iterator_rejected_before_consumption(self):
        rows = [(0,), (0,), (1,), (1,)]
        stream = iter(rows)
        with self.assertRaisesRegex(ValueError, "independent iterators"):
            compare(stream, stream, ("command",), frozenset())
        self.assertEqual(list(stream), rows)

    def test_reusable_list_can_be_compared_with_itself(self):
        rows = [(0,), (1,)]
        result = compare(rows, rows, ("command",), frozenset())
        self.assertEqual(result.rows, len(rows))
        self.assertIsNone(result.first)

    def test_ten_thousand_rows_in_lockstep(self):
        counts = [0, 0]

        def stream(side):
            for i in range(10_000):
                counts[side] += 1
                self.assertLessEqual(abs(counts[0] - counts[1]), 1)
                yield 0xFFFFFFFF - i, ONE + i, MINUS_TWO

        result = compare(stream(0), stream(1), FIELDS, FLOATING)
        self.assertEqual(result.rows, 10_000)
        self.assertIsNone(result.first)
        self.assertEqual(result.max_abs, {"origin[0]": 0.0, "origin[1]": 0.0})

    def test_first_difference_and_maxima_across_all_pairs(self):
        left = [(0, 0, 0), (1, ONE, ONE), (2, TWO, TWO)]
        right = [(0, 0, 0), (1, ONE + 1, MINUS_TWO), (3, MINUS_TWO, TWO)]
        result = compare(left, right, FIELDS, FLOATING)
        self.assertEqual(result.rows, 3)
        self.assertEqual(result.first, Difference(1, "origin[0]"))
        self.assertEqual(result.max_abs, {"origin[0]": 4.0, "origin[1]": 3.0})
        self.assertNotIn(str(MINUS_TWO), repr(result))

    def test_dropped_middle_row_preserves_first_difference(self):
        left = [(0,), (1,), (2,)]
        result = compare(left, left[::2], ("command",), frozenset())
        self.assertEqual(result.first, Difference(1, "command"))
        self.assertEqual(result.rows, 2)
        self.assertEqual(result.max_abs, {})

    def test_unpaired_tail_in_either_direction(self):
        full = [(0,), (1,), (2,)]
        for n in (0, 2):
            for left, right in ((full, full[:n]), (full[:n], full)):
                result = compare(left, right, ("command",), frozenset())
                self.assertEqual(result.rows, n)
                self.assertEqual(result.first, Difference(n, "length"))

    def test_bit_equality_and_nonfinite_errors(self):
        nan, inf = 0x7FC00001, 0x7F800000
        for a, b, error in (
            (0, 0x80000000, 0.0), (0, 1, 2.0 ** -149), (ONE, ONE + 1, 2.0 ** -23),
            (nan, nan, 0.0), (inf, inf, 0.0), (nan, nan + 1, math.inf),
            (inf, ONE, math.inf), (inf, 0xFF800000, math.inf), (ONE, nan, math.inf),
        ):
            with self.subTest(a=a, b=b):
                result = compare([(a,)], [(b,)], ("x",), frozenset({"x"}))
                self.assertEqual(result.first, None if a == b else Difference(0, "x"))
                self.assertEqual(result.max_abs, {"x": error})

    def test_invalid_rows_and_empty_match(self):
        self.assertRaises(ValueError, compare, [], [], FIELDS, FLOATING)
        valid = [(1, 0, 0)]
        for row in (None, [], [1, 0, 0], (), (0,), (1, 0, 0, 0), (-1, 0, 0),
                    (1, 0, 1 << 32), (1, True, 0), (1, 0.0, 0), (1, 0, "bad")):
            for left, right in (([row], valid), (valid, [row]), (valid, valid + valid + [row])):
                with self.assertRaises(ValueError) as raised:
                    compare(left, right, FIELDS, FLOATING)
                self.assertNotIn("bad", str(raised.exception))

    def test_invalid_schema(self):
        for fields, floating in (
            ((), frozenset()), (("x", "x"), frozenset()), (("length",), frozenset()),
            (("dynamic/path",), frozenset()), (("x\n",), frozenset()), ((1,), frozenset()),
            (("x",), frozenset({"dynamic"})), (("x",), "x"), ("x", frozenset()),
        ):
            with self.assertRaisesRegex(ValueError, "^Invalid v1 field schema[.]$"):
                compare([(0,)], [(0,)], fields, floating)
