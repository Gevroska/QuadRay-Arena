"""Compare two synthetic v1 state streams without retaining their records."""
from collections.abc import Iterable, Iterator
from dataclasses import dataclass
from itertools import zip_longest
import math
import re
import struct


@dataclass(frozen=True)
class Difference:
    index: int
    field: str


@dataclass(frozen=True)
class Comparison:
    rows: int
    first: Difference | None
    max_abs: dict[str, float]


def _checked(stream: Iterator[tuple[int, ...]], width: int) -> Iterator[tuple[int, ...]]:
    for row in stream:
        if type(row) is not tuple or len(row) != width:
            raise ValueError("Invalid v1 row shape.")
        if any(type(word) is not int or not 0 <= word <= 0xFFFFFFFF for word in row):
            raise ValueError("Expected unsigned 32-bit words.")
        yield row


def _error(a: int, b: int) -> float:
    """Only unequal words reach this point. A nonfinite discrepancy is unbounded."""
    x, y = struct.unpack("<ff", struct.pack("<II", a, b))
    if not math.isfinite(x) or not math.isfinite(y):
        return math.inf
    return abs(x - y)


def compare(left: Iterable[tuple[int, ...]], right: Iterable[tuple[int, ...]],
            fields: tuple[str, ...], floating: frozenset[str]) -> Comparison:
    """Consume both iterables once on the caller's thread, validating even unpaired rows.

    Supply fixed public schema labels from code, never from a trace. Invalid schemas,
    shared iterators, malformed rows and two empty streams raise ValueError.
    Count paired rows only.
    Compare raw words in schema order. Identical NaNs and infinities contribute zero
    error, while opposite signed zeros differ despite zero numerical error.
    """
    if (type(fields) is not tuple or not fields
            or any(type(f) is not str or len(f) > 64 or f == "length"
                   or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*(?:\[[0-9]+\])?", f)
                   for f in fields)
            or len(set(fields)) != len(fields)
            or type(floating) is not frozenset
            or any(type(f) is not str for f in floating)
            or not floating.issubset(fields)):
        raise ValueError("Invalid v1 field schema.")

    left_iter, right_iter = iter(left), iter(right)
    if left_iter is right_iter:
        raise ValueError("Comparison requires independent iterators.")

    maxima = {field: 0.0 for field in fields if field in floating}
    first = None
    rows = 0
    width = len(fields)
    for lhs, rhs in zip_longest(_checked(left_iter, width), _checked(right_iter, width)):
        if lhs is None or rhs is None:
            if first is None:
                first = Difference(rows, "length")
            continue
        for field, a, b in zip(fields, lhs, rhs):
            if a == b:
                continue
            if first is None:
                first = Difference(rows, field)
            if field in floating:
                maxima[field] = max(maxima[field], _error(a, b))
        rows += 1
    if rows == 0 and first is None:
        raise ValueError("Two empty streams cannot establish a match.")
    return Comparison(rows, first, maxima)
