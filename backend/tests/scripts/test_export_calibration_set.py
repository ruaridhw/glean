"""The calibration export: the table's answers beside the labels, keyed on recipe id and content hash.

Synthetic data only (ADR 0016). The table is a stub snapshot, so nothing here reaches AWS.
"""

from __future__ import annotations

import hashlib
import json
from datetime import UTC, datetime
from typing import TYPE_CHECKING, Any

from scripts import export_calibration_set
from tests.recipes.corpus_fixtures import synthetic_corpus

from glean.recipes.answers import RecipeAnswer, content_fingerprint
from glean.recipes.enrichment.attributes import attribute_questions

if TYPE_CHECKING:
    from pathlib import Path

    import pytest

    from glean.recipes.stored import StoredRecipe

MODEL = "test/decision-model-20261014"


def test_the_export_writes_the_four_files_with_the_label_precedence_and_currency(
    tmp_path: Path, capsys: pytest.CaptureFixture
) -> None:
    recipes = synthetic_corpus()
    pasta, curry, tacos = (next(r for r in recipes if r.external_id == rid) for rid in _IDS)
    # The labeller saw the curry with one ingredient more than the corpus holds now, so its labels are stale.
    labelled = [pasta, curry.model_copy(update={"ingredients": [*curry.ingredients, *pasta.ingredients[:1]]}), tacos]
    args = _inputs(
        tmp_path,
        labelled,
        labels={
            "rec_tomato_pasta": {"cuisine": "Italian", "main_carb": "pasta", "confidence": {"cuisine": "high"}},
            "rec_chicken_curry": {"cuisine": "Indian"},
            "rec_bean_tacos": {"cuisine": "Mexican", "whole_food": "whole"},
        },
        check={"rec_bean_tacos": {"cuisine": "Southeast Asian (other)"}},
        adjudications={"rec_bean_tacos": {"whole_food": "mixed"}},
    )
    answers = [_answer(pasta, "cuisine", "italian", 0.82)]

    code = export_calibration_set.main(args, snapshot=lambda: (recipes, answers))

    assert code == 0
    out = tmp_path / "out"
    labels = {(row["recipe_id"], row["attribute"]): row for row in _jsonl(out / "labels.jsonl")}
    # Owner adjudication beats the 50-recipe check, which beats the full pass; spellings normalise to G1 values.
    assert labels[("rec_bean_tacos", "whole_food")]["value"] == "mixed"
    assert labels[("rec_bean_tacos", "whole_food")]["labeller"] == "owner:adjudication"
    assert labels[("rec_bean_tacos", "cuisine")]["value"] == "southeast_asian"
    assert labels[("rec_bean_tacos", "cuisine")]["labeller"] == "opus:v5-check-50-2026-10-24"
    assert labels[("rec_tomato_pasta", "cuisine")]["confidence"] == "high"
    assert labels[("rec_tomato_pasta", "cuisine")]["content_hash"] == _hash(pasta)

    recipe_rows = {row["recipe_id"]: row for row in _jsonl(out / "recipes.jsonl")}
    assert recipe_rows["rec_tomato_pasta"]["content_hash"] == _hash(pasta)
    # The V5 request's state: title and ingredients, the method, and the stated times as hints.
    assert set(recipe_rows["rec_tomato_pasta"]["state"]) == {
        "recipe_title",
        "ingredients",
        "method",
        "prep_time_mins",
        "total_time_mins",
    }
    [answer] = _jsonl(out / "answers.jsonl")
    assert answer == {
        "recipe_id": "rec_tomato_pasta",
        "content_hash": _hash(pasta),
        "question": "attribute:cuisine",
        "criteria_hash": attribute_questions()["cuisine"].criteria_hash,
        "model": MODEL,
        "value": "italian",
        "probability": 0.82,
        "computed_at": "2026-10-29T12:00:00+00:00",
    }

    manifest = json.loads((out / "manifest.json").read_text())
    assert manifest["snapshot_date"] == "2026-10-29"
    assert manifest["counts"]["labelled_recipes_current"] == 2
    assert manifest["counts"]["labelled_recipes_stale"] == 1
    assert manifest["stale_labels"] == ["rec_chicken_curry"]
    assert manifest["questions"]["attribute:cuisine"]["bar"] == attribute_questions()["cuisine"].bar.threshold
    assert manifest["decision_model"]["served"] == [MODEL]
    for name in ("recipes.jsonl", "answers.jsonl", "labels.jsonl"):
        assert manifest["files"][name] == hashlib.sha256((out / name).read_bytes()).hexdigest()
    assert "Wrote" in capsys.readouterr().out


def test_upload_only_prints_the_command_unless_the_owner_runs_it(tmp_path: Path, capsys: pytest.CaptureFixture) -> None:
    recipes = synthetic_corpus()
    args = _inputs(tmp_path, recipes, labels={"rec_tomato_pasta": {"cuisine": "Italian"}})

    export_calibration_set.main([*args, "--upload"], snapshot=lambda: (recipes, []))

    printed = capsys.readouterr().out
    assert "it is the owner's to run" in printed
    assert "s3://bucket-test/calibration/2026-10-29/ --region eu-west-2 --dryrun" in printed


_IDS = ("rec_tomato_pasta", "rec_chicken_curry", "rec_bean_tacos")


def _inputs(
    tmp_path: Path,
    labelled: list[StoredRecipe],
    *,
    labels: dict[str, Any],
    check: dict[str, Any] | None = None,
    adjudications: dict[str, Any] | None = None,
) -> list[str]:
    corpus = tmp_path / "labelled-corpus"
    corpus.mkdir()
    for recipe in labelled:
        (corpus / f"{recipe.external_id}.json").write_text(recipe.model_dump_json())
    args = [
        "--table",
        "glean-recipes-test",
        "--bucket",
        "bucket-test",
        "--labels",
        str(_write(tmp_path / "labels.json", labels)),
        "--labelled-corpus",
        str(corpus),
        "--out",
        str(tmp_path / "out"),
        "--date",
        "2026-10-29",
    ]
    if check is not None:
        args += ["--check-labels", str(_write(tmp_path / "check.json", check))]
    if adjudications is not None:
        args += ["--adjudications", str(_write(tmp_path / "adjudications.json", adjudications))]
    return args


def _write(path: Path, body: dict[str, Any]) -> Path:
    path.write_text(json.dumps(body))
    return path


def _jsonl(path: Path) -> list[dict[str, Any]]:
    return [json.loads(line) for line in path.read_text().splitlines()]


def _hash(recipe: StoredRecipe) -> str:
    return content_fingerprint(recipe.title, [ingredient.canonical_name for ingredient in recipe.ingredients])


def _answer(recipe: StoredRecipe, attribute: str, value: str, probability: float) -> RecipeAnswer:
    question = attribute_questions()[attribute]
    return RecipeAnswer(
        recipe_id=recipe.external_id,
        question=question.name,
        probability=probability,
        value=value,
        model=MODEL,
        content_hash=_hash(recipe),
        criteria_hash=question.criteria_hash,
        computed_at=datetime(2026, 10, 29, 12, 0, tzinfo=UTC),
    )
