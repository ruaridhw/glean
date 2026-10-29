"""The projection rebuild's dry run: what a rebuild would relabel, with nothing published. Synthetic data only."""

from __future__ import annotations

from typing import TYPE_CHECKING, Any

from scripts import build_recipe_index
from tests.conftest import RECIPES_TABLE_NAME
from tests.recipes.corpus_fixtures import synthetic_corpus

from glean.recipes.projection import ProjectedRecipe, RecipeProjection
from glean.recipes.search_index import RecipeSummary

if TYPE_CHECKING:
    from pathlib import Path

    import pytest


def test_attribute_changes_counts_each_relabel_by_direction() -> None:
    before = _projection({"rec_a": {"cuisine": "unsure"}, "rec_b": {"cuisine": "thai"}, "rec_c": {"cuisine": "thai"}})
    after = _projection({"rec_a": {"cuisine": "thai"}, "rec_b": {"cuisine": "unsure"}, "rec_c": {"cuisine": "thai"}})

    changes = build_recipe_index.attribute_changes(before, after)

    assert changes["cuisine"] == {"changed": 2, "now_labelled": 1, "now_unsure": 1}


def test_a_dry_run_reports_and_publishes_nothing(
    recipes_table: Any, tmp_path: Path, capsys: pytest.CaptureFixture
) -> None:
    from glean.recipes.corpus import open_corpus  # noqa: PLC0415 - inside moto's mock

    store = open_corpus(table=RECIPES_TABLE_NAME, cache_dir=tmp_path)
    for recipe in synthetic_corpus():
        store.save(recipe)
    projection_files = sorted(path.stat().st_mtime_ns for path in tmp_path.rglob("*") if path.is_file())

    code = build_recipe_index.main(["--table", RECIPES_TABLE_NAME, "--cache-dir", str(tmp_path), "--dry-run"])

    assert code == 0
    assert "Dry run: 3 recipes" in capsys.readouterr().out
    assert sorted(path.stat().st_mtime_ns for path in tmp_path.rglob("*") if path.is_file()) == projection_files


def _projection(attributes: dict[str, dict[str, str]]) -> RecipeProjection:
    return RecipeProjection(
        recipes=[
            ProjectedRecipe(
                summary=RecipeSummary(external_id=recipe_id, key=f"{recipe_id}.json", title=recipe_id),
                attributes=values,
            )
            for recipe_id, values in attributes.items()
        ]
    )
