from __future__ import annotations

import json
from typing import TYPE_CHECKING
from unittest.mock import MagicMock

from scripts import eval_receipt_sizes

from glean.receipts.schemas import ParsedIngredient, ScanResponse

if TYPE_CHECKING:
    from pathlib import Path

    import pytest


def _reply(quantity: float, unit: str, *, estimated: bool) -> ScanResponse:
    item = ParsedIngredient(name="x", quantity=quantity, unit=unit, confidence=0.9, size_estimated=estimated)
    return ScanResponse(items=[item])


CASE = eval_receipt_sizes.Case("BROWN SUGAR", "£1.35", "g", 500, 1000, estimated=True)


def test_a_reply_passes_only_with_the_range_unit_and_estimate_flag() -> None:
    assert eval_receipt_sizes.check(CASE, _reply(500, "g", estimated=True))[0]
    assert not eval_receipt_sizes.check(CASE, _reply(1, "units", estimated=True))[0]
    assert not eval_receipt_sizes.check(CASE, _reply(2000, "g", estimated=True))[0]
    assert not eval_receipt_sizes.check(CASE, _reply(500, "g", estimated=False))[0]
    assert not eval_receipt_sizes.check(CASE, ScanResponse(items=[]))[0]


TOTAL_LINES = len(eval_receipt_sizes.CASES)
TOTAL_DESCRIBED = len(eval_receipt_sizes.DESCRIBED)


def _perfect_item(case: eval_receipt_sizes.Case) -> ParsedIngredient:
    return ParsedIngredient(
        name=case.text, quantity=case.low, unit=case.unit, confidence=0.9, size_estimated=case.estimated
    )


def _perfect_router() -> MagicMock:
    by_text = {case.text: case for case in (*eval_receipt_sizes.CASES, *eval_receipt_sizes.DESCRIBED)}

    def invoke(*_: object, user: str, **__: object) -> ScanResponse:
        receipt = user.startswith("{")
        texts = [item["name"] for item in json.loads(user)["items"]] if receipt else [user.partition(": ")[2]]
        return ScanResponse(items=[_perfect_item(by_text[text]) for text in texts])

    router = MagicMock()
    router.invoke.side_effect = invoke
    return router


def test_every_line_is_asked_alone_and_as_one_receipt_each_repeat(capsys: pytest.CaptureFixture[str]) -> None:
    router = _perfect_router()

    assert eval_receipt_sizes.run(router, repeat=2) == 0

    assert router.invoke.call_count == 2 * (1 + TOTAL_LINES + TOTAL_DESCRIBED)
    out = capsys.readouterr().out
    assert out.count(f"{TOTAL_LINES}/{TOTAL_LINES} in range") == 4
    assert out.count(f"{TOTAL_DESCRIBED}/{TOTAL_DESCRIBED} in range") == 2


def test_a_receipt_reply_with_the_wrong_number_of_items_misses_every_line(capsys: pytest.CaptureFixture[str]) -> None:
    router = MagicMock()
    router.invoke.return_value = _reply(500, "g", estimated=True)

    eval_receipt_sizes.run(router)

    assert f"1 items for {TOTAL_LINES} lines" in capsys.readouterr().out


def test_a_run_reports_every_case_and_carries_on_past_a_failed_call(capsys: pytest.CaptureFixture[str]) -> None:
    router = MagicMock()
    router.invoke.side_effect = RuntimeError("model unavailable")

    assert eval_receipt_sizes.run(router) == 2 * TOTAL_LINES + TOTAL_DESCRIBED

    out = capsys.readouterr().out
    assert out.count("RuntimeError: model unavailable") == 2 * TOTAL_LINES + TOTAL_DESCRIBED


def test_the_key_comes_from_the_environment_before_the_env_file(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    env_file = tmp_path / ".env"
    env_file.write_text("OPENROUTER_API_KEY=from-file\n")
    monkeypatch.setenv("OPENROUTER_API_KEY", "from-environment")
    assert eval_receipt_sizes.api_key(env_file).get_secret_value() == "from-environment"

    monkeypatch.delenv("OPENROUTER_API_KEY")
    assert eval_receipt_sizes.api_key(env_file).get_secret_value() == "from-file"
