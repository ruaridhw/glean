#!/usr/bin/env python3
"""Live eval of receipt pack sizes: what the model returns for realistic UK lines against the expected range.

    uv run python -m scripts.eval_receipt_sizes

    uv run python -m scripts.eval_receipt_sizes --repeat 3

Every receipt line is sent twice through the Textract path's own prompt and model settings: all of them as one
receipt, as scans arrive, and one line per call. Each described purchase goes through the describe path. The vision
prompt needs photos and is not covered. Uses OPENROUTER_API_KEY from the environment, else backend/.env. About 31
small calls per repeat, well under $0.10 for three. Exits 1 if any case misses.
"""

from __future__ import annotations

import argparse
import os
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from dotenv import dotenv_values
from pydantic import SecretStr

from glean.llm import LLMRouter
from glean.receipts.schemas import DescribeRequest, ScanResponse
from glean.receipts.service import describe_purchase, normalise_receipt

if TYPE_CHECKING:
    from collections.abc import Sequence


@dataclass(frozen=True)
class Case:
    """One receipt line (or, without a price, one described purchase) and what should come back."""

    text: str
    price: str | None
    unit: str
    low: float
    high: float
    estimated: bool
    bought: str | None = None  # the receipt's quantity column, where it has one

    def expected(self) -> str:
        amount = f"{self.low:g}" if self.low == self.high else f"{self.low:g}-{self.high:g}"
        return f"{amount} {self.unit}{' est' if self.estimated else ''}"


CASES = (
    # Printed sizes
    Case("HALLOUMI 225G", "£4.50", "g", 450, 450, estimated=False, bought="2"),
    Case("CHOPPED TOMATOES 4X400G", "£2.40", "g", 1600, 1600, estimated=False),
    Case("SEMI SKIMMED MILK 2.272L", "£1.65", "ml", 2272, 2272, estimated=False),
    Case("BASMATI RICE 1KG", "£2.10", "g", 1000, 1000, estimated=False),
    Case("GREEK YOGURT 500G", "£1.25", "g", 500, 500, estimated=False),
    # No printed size
    Case("BROWN SUGAR", "£1.35", "g", 500, 1000, estimated=True),
    Case("SALTED BUTTER", "£1.99", "g", 200, 250, estimated=True),
    Case("CUMBERLAND SAUSAGES", "£2.50", "g", 360, 500, estimated=True),
    Case("UNSMOKED BACK BACON", "£2.25", "g", 200, 320, estimated=True),
    Case("MATURE CHEDDAR", "£3.00", "g", 200, 500, estimated=True),
    Case("BRITISH SEMI SKIMMED 4PT", "£1.65", "ml", 2270, 2275, estimated=False),
    Case("PLAIN FLOUR", "£0.75", "g", 1000, 1500, estimated=True),
    Case("WHOLEMEAL BREAD", "£1.10", "g", 400, 800, estimated=True),
    Case("BABY SPINACH", "£1.20", "g", 150, 300, estimated=True),
    Case("CHICKEN BREAST FILLETS", "£4.20", "g", 300, 750, estimated=True),
    Case("EXTRA VIRGIN OLIVE OIL", "£6.50", "ml", 500, 1000, estimated=True),
    # Multibuys
    Case("BEEF MINCE 5% FAT", "£7.00", "g", 800, 1500, estimated=True, bought="2"),
    Case("COCONUT MILK", "£3.00", "ml", 1200, 1200, estimated=True, bought="3"),
    # Weighed produce
    Case("BANANAS LOOSE 0.874 kg @ £0.90/kg", "£0.79", "g", 874, 874, estimated=False),
    Case("CARROTS 0.456kg", "£0.27", "g", 456, 456, estimated=False),
    # Counted
    Case("FREE RANGE EGGS 6", "£1.85", "units", 6, 6, estimated=False),
    Case("LARGE EGGS 12PK", "£3.20", "units", 12, 12, estimated=False),
    Case("LEMON", "£0.90", "units", 3, 3, estimated=False, bought="3"),
    Case("AVOCADO", "£0.85", "units", 1, 1, estimated=False),
    Case("BROWN ONION LOOSE", "£0.36", "units", 2, 2, estimated=False, bought="2"),
    # Household
    Case("TOILET ROLL 9PK", "£4.75", "units", 9, 9, estimated=False),
    Case("WASHING UP LIQUID", "£1.00", "units", 1, 1, estimated=False),
)

DESCRIBED = (
    Case("a pack of sausages", None, "g", 360, 500, estimated=True),
    Case("two tins of chopped tomatoes", None, "g", 800, 800, estimated=True),
    Case("half a dozen eggs", None, "units", 6, 6, estimated=False),
)


def check(case: Case, response: ScanResponse) -> tuple[bool, str]:
    """Whether the reply to one case is in range, and the reply as text."""
    got = "; ".join(
        f"{item.quantity:g} {item.unit}{' est' if item.size_estimated else ''} ({item.name})" for item in response.items
    )
    if len(response.items) != 1:
        return False, got or "no items"
    [item] = response.items
    in_range = case.low <= item.quantity <= case.high
    return in_range and item.unit == case.unit and item.size_estimated == case.estimated, got


def _line(case: Case) -> dict[str, str]:
    """The case as Textract would read it."""
    return {"name": case.text, "price": case.price or ""} | ({"quantity_raw": case.bought} if case.bought else {})


def _text(case: Case) -> list[str]:
    """The case as lines of text on the receipt."""
    return [f"{case.bought or 1} {case.text}", case.price or ""]


def _ask(case: Case, router: LLMRouter) -> ScanResponse:
    if case.price is None:
        return describe_purchase(DescribeRequest(text=case.text), llm_router=router)
    return normalise_receipt([_line(case)], _text(case), llm_router=router)


def _failed(cases: Sequence[Case], reason: str) -> list[tuple[bool, str]]:
    return [(False, reason) for _ in cases]


def _one_receipt(router: LLMRouter) -> list[tuple[bool, str]]:
    """Every receipt line in one call. Names come back normalised, so items are matched to lines by their order."""
    try:
        text = [line for case in CASES for line in _text(case)]
        items = normalise_receipt([_line(case) for case in CASES], text, llm_router=router).items
    except Exception as error:  # one failed call should not lose the rest of a paid run
        return _failed(CASES, f"{type(error).__name__}: {error}")
    if len(items) != len(CASES):
        return _failed(CASES, f"{len(items)} items for {len(CASES)} lines")
    return [check(case, ScanResponse(items=[item])) for case, item in zip(CASES, items, strict=True)]


def _alone(case: Case, router: LLMRouter) -> tuple[bool, str]:
    try:
        return check(case, _ask(case, router))
    except Exception as error:  # one failed call should not lose the rest of a paid run
        return False, f"{type(error).__name__}: {error}"


def _report(title: str, cases: Sequence[Case], results: Sequence[tuple[bool, str]]) -> int:
    """Print expected against result for each case; returns how many missed."""
    print(f"\n{title}")
    for case, (passed, got) in zip(cases, results, strict=True):
        line = " ".join(part for part in (f"{case.bought} x" if case.bought else "", case.text, case.price) if part)
        print(f"{'ok  ' if passed else 'MISS'} {line:<48} expected {case.expected():<20} got {got}")
    missed = sum(not passed for passed, _ in results)
    print(f"{len(cases) - missed}/{len(cases)} in range")
    return missed


def run(router: LLMRouter, *, repeat: int = 1) -> int:
    """Run every case *repeat* times, calls in parallel; returns how many missed."""
    with ThreadPoolExecutor(max_workers=8) as pool:
        rounds = [
            (
                pool.submit(_one_receipt, router),
                [pool.submit(_alone, case, router) for case in CASES],
                [pool.submit(_alone, case, router) for case in DESCRIBED],
            )
            for _ in range(repeat)
        ]
        missed = 0
        for number, (receipt, lines, described) in enumerate(rounds, start=1):
            missed += _report(f"Run {number}: the whole receipt in one call", CASES, receipt.result())
            missed += _report(f"Run {number}: one line per call", CASES, [future.result() for future in lines])
            missed += _report(f"Run {number}: described purchases", DESCRIBED, [f.result() for f in described])
    return missed


def api_key(env_file: Path) -> SecretStr:
    return SecretStr(os.environ.get("OPENROUTER_API_KEY") or dotenv_values(env_file).get("OPENROUTER_API_KEY") or "")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repeat", type=int, default=1, help="how many times to run every case")
    repeat = parser.parse_args().repeat
    router = LLMRouter(api_key=api_key(Path(__file__).parents[1] / ".env"))
    sys.exit(1 if run(router, repeat=repeat) else 0)


if __name__ == "__main__":
    main()
