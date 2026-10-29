"""Proposing bars from a calibration set: only current labels and current answers count. Synthetic data only."""

from __future__ import annotations

import json
from typing import TYPE_CHECKING, Any

from scripts import calibrate_bars

from glean.recipes.enrichment.attributes import attribute_questions
from glean.recipes.enrichment.enricher import ATTRIBUTE_BAR_MODEL

if TYPE_CHECKING:
    from pathlib import Path

    import pytest

SERVED = f"{ATTRIBUTE_BAR_MODEL.request}-20261014"
CUISINE = attribute_questions()["cuisine"]


def test_the_lowest_bar_that_meets_the_target_is_proposed_from_current_pairs_only(tmp_path: Path) -> None:
    recipes, answers, labels = [], [], []
    # 25 confident and right; 5 hesitant, of which 3 are wrong. At 0.70 that is 27/30 (90%), at 0.75 25/25.
    for index in range(30):
        recipe_id = f"rec_{index:02d}"
        recipes.append({"recipe_id": recipe_id, "content_hash": f"h{index}", "state": {}})
        confident = index < 25
        answers.append(
            _answer(
                recipe_id, f"h{index}", "thai" if confident or index < 27 else "chinese", 0.9 if confident else 0.72
            )
        )
        labels.append(_label(recipe_id, f"h{index}", "thai"))
    # A stale label (the recipe changed since) and an answer from another model would both mislead: neither counts.
    recipes.append({"recipe_id": "rec_stale", "content_hash": "new", "state": {}})
    answers.append(_answer("rec_stale", "new", "thai", 0.99))
    labels.append(_label("rec_stale", "old", "korean"))
    recipes.append({"recipe_id": "rec_other_model", "content_hash": "h", "state": {}})
    answers.append({**_answer("rec_other_model", "h", "thai", 0.99), "model": "someone/else-20261014"})
    labels.append(_label("rec_other_model", "h", "korean"))
    calibration_set = _set(tmp_path, recipes, answers, labels)

    [cuisine] = [result for result in calibrate_bars.calibrate(calibration_set) if result.attribute == "cuisine"]

    assert cuisine.comparison.labelled == 30
    assert cuisine.comparison.at(0.70).accuracy == 27 / 30
    assert cuisine.proposed is not None
    assert cuisine.proposed.bar == 0.75
    assert cuisine.meets_target
    assert cuisine.bar == 0.75


def test_a_bar_stays_where_it_is_when_no_bar_meets_the_target(tmp_path: Path) -> None:
    recipes = [{"recipe_id": f"rec_{i}", "content_hash": "h", "state": {}} for i in range(5)]
    answers = [_answer(f"rec_{i}", "h", "thai", 0.99) for i in range(5)]
    labels = [_label(f"rec_{i}", "h", "thai") for i in range(5)]

    [cuisine] = [
        result
        for result in calibrate_bars.calibrate(_set(tmp_path, recipes, answers, labels))
        if result.attribute == "cuisine"
    ]

    # 5/5 right, but under the 20 answers a bar has to be measured on.
    assert not cuisine.meets_target
    assert cuisine.bar == CUISINE.bar.threshold


def test_the_unsure_rate_counts_answers_under_the_bar_and_recipes_with_none(tmp_path: Path) -> None:
    recipes = [{"recipe_id": f"rec_{i}", "content_hash": "h", "state": {}} for i in range(4)]
    answers = [
        _answer("rec_0", "h", "thai", 0.9),
        _answer("rec_1", "h", "thai", 0.78),
        _answer("rec_2", "h", "thai", 0.5),
    ]
    calibration_set = _set(tmp_path, recipes, answers, [])
    bars = dict.fromkeys(("main_protein", "main_carb", "dish_type", "whole_food", "active_time"), 0.8)

    assert calibrate_bars.unsure_rates(calibration_set, {**bars, "cuisine": 0.85})["cuisine"] == (3, 4)
    assert calibrate_bars.unsure_rates(calibration_set, {**bars, "cuisine": 0.75})["cuisine"] == (2, 4)


def test_main_writes_the_curves_and_the_before_and_after_table(tmp_path: Path, capsys: pytest.CaptureFixture) -> None:
    recipes = [{"recipe_id": "rec_0", "content_hash": "h", "state": {}}]
    _set(tmp_path, recipes, [_answer("rec_0", "h", "thai", 0.9)], [_label("rec_0", "h", "thai")])

    assert calibrate_bars.main(["--set", str(tmp_path / "set"), "--out", str(tmp_path / "out")]) == 0

    assert "| cuisine |" in (tmp_path / "out" / "curves.md").read_text()
    assert (tmp_path / "out" / "curves.svg").read_text().startswith("<svg")
    assert "unsure before" in capsys.readouterr().out


def _answer(recipe_id: str, content_hash: str, value: str, probability: float) -> dict[str, Any]:
    return {
        "recipe_id": recipe_id,
        "content_hash": content_hash,
        "question": CUISINE.name,
        "criteria_hash": CUISINE.criteria_hash,
        "model": SERVED,
        "value": value,
        "probability": probability,
        "computed_at": "2026-10-29T12:00:00+00:00",
    }


def _label(recipe_id: str, content_hash: str, value: str) -> dict[str, Any]:
    return {
        "recipe_id": recipe_id,
        "content_hash": content_hash,
        "attribute": "cuisine",
        "value": value,
        "labeller": "test",
        "alt": {"value": value},
    }


def _set(tmp_path: Path, recipes: list, answers: list, labels: list) -> dict[str, Any]:
    directory = tmp_path / "set"
    directory.mkdir(exist_ok=True)
    manifest = {
        "snapshot_date": "2026-10-29",
        "schema": "test",
        "questions": {question.name: {"bar": question.bar.threshold} for question in attribute_questions().values()}
        | {"active_time:bucket": {"bar": 0.8}},
    }
    (directory / "manifest.json").write_text(json.dumps(manifest))
    for name, rows in (("recipes", recipes), ("answers", answers), ("labels", labels)):
        (directory / f"{name}.jsonl").write_text("".join(json.dumps(row) + "\n" for row in rows))
    return {"manifest": manifest, "recipes": recipes, "answers": answers, "labels": labels}
