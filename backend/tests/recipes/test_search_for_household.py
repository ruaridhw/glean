"""POST /recipes/search: a search that leaves out what the household cannot or would rather not eat."""

from __future__ import annotations

from datetime import UTC, datetime
from typing import TYPE_CHECKING
from unittest.mock import patch

import pytest

from glean.decisions import DECISION_MODEL
from glean.dependencies import verify_cognito_token
from glean.main import app
from glean.meal_plan.dietary_decisions import (
    DietaryDecision,
    DietaryDecisionStore,
    content_fingerprint,
    dietary_questions,
    question_hash,
)
from glean.recipe_api.blob_store import FilesystemBlobStore
from glean.recipes.attributes import Cuisine, RecipeAttributes
from glean.recipes.corpus import RecipeCorpusStore
from tests.recipes.corpus_fixtures import synthetic_recipe

if TYPE_CHECKING:
    from fastapi.testclient import TestClient

DISHES = {
    "leek": ("Leek Pie", ["leek", "flour"]),
    "chicken": ("Chicken Pie", ["chicken breast", "flour"]),
    "mushroom": ("Mushroom Pie", ["mushrooms", "flour"]),
    "unread": ("Unread Pie", ["mystery"]),
}
BREAKS_VEGETARIAN = {"leek": 0.02, "chicken": 0.99, "mushroom": 0.02}


@pytest.fixture
def corpus(tmp_path, monkeypatch) -> RecipeCorpusStore:
    store = RecipeCorpusStore(FilesystemBlobStore(tmp_path))
    for recipe_id, (title, ingredients) in DISHES.items():
        store.save(synthetic_recipe(recipe_id, title=title, ingredients=ingredients))
    DietaryDecisionStore(store.store).save(
        [
            DietaryDecision(
                recipe_id=recipe_id,
                flag="vegetarian",
                probability=probability,
                model=f"{DECISION_MODEL}-20261014",
                content_hash=content_fingerprint(*DISHES[recipe_id]),
                criteria_hash=question_hash(dietary_questions()["vegetarian"]),
                computed_at=datetime(2026, 10, 15, tzinfo=UTC),
            )
            for recipe_id, probability in BREAKS_VEGETARIAN.items()
        ]
    )
    monkeypatch.setattr("glean.recipes.service.RecipeCorpusStore", lambda: store)
    return store


@pytest.fixture(autouse=True)
def recipe_api():
    with patch("glean.recipes.service.RecipeApiClient") as client:
        client.return_value.search.return_value.data = []
        client.return_value.search.return_value.meta.total = 0
        yield client


def _search(client: TestClient, **body) -> dict:
    response = client.post("/recipes/search", json={"q": "pie", **body})
    assert response.status_code == 200, response.text
    return response.json()


def _ids(body: dict) -> set[str]:
    return {result["external_id"] for result in body["results"]}


def test_a_household_with_no_needs_sees_every_match(client: TestClient, corpus):
    body = _search(client)

    assert _ids(body) == set(DISHES)
    assert (body["total"], body["hidden"]) == (4, 0)


def test_a_vegetarian_sees_neither_meat_nor_a_recipe_nobody_has_checked(client: TestClient, corpus):
    body = _search(client, dietary_flags=["Vegetarian"])

    assert _ids(body) == {"leek", "mushroom"}
    assert (body["total"], body["hidden"]) == (2, 2)


def test_a_disliked_ingredient_is_left_out(client: TestClient, corpus):
    body = _search(client, profile={"disliked_ingredients": ["mushroom"]})

    assert _ids(body) == {"leek", "chicken", "unread"}


def test_an_avoided_cuisine_is_left_out(client: TestClient, corpus, monkeypatch):
    kinds = {"leek": RecipeAttributes(cuisine=Cuisine.FRENCH)}
    monkeypatch.setattr("glean.recipes.service.recipe_attributes", lambda _corpus, _summaries: kinds)

    body = _search(client, profile={"cuisines_avoided": ["French"]})

    assert _ids(body) == {"chicken", "mushroom", "unread"}


def test_pages_count_only_what_is_shown(client: TestClient, corpus):
    first = _search(client, dietary_flags=["vegetarian"], per_page=1)
    second = _search(client, dietary_flags=["vegetarian"], per_page=1, page=2)

    assert _ids(first) | _ids(second) == {"leek", "mushroom"}
    assert first["total"] == second["total"] == 2


@pytest.mark.parametrize(
    "needs",
    [{"dietary_flags": ["vegetarian"]}, {"profile": {"disliked_ingredients": ["leek"]}}],
)
def test_the_outside_recipe_service_is_not_asked_when_its_recipes_cannot_be_checked(
    client: TestClient, corpus, recipe_api, needs
):
    assert _search(client, q="zebra", **needs) == {"results": [], "total": 0, "hidden": 0}
    recipe_api.assert_not_called()


def test_the_outside_recipe_service_still_answers_a_household_with_no_needs(client: TestClient, corpus, recipe_api):
    _search(client, q="zebra")

    recipe_api.return_value.search.assert_called_once()


@pytest.mark.parametrize("change", [{"q": ""}, {"per_page": 0}, {"per_page": 101}, {"page": 0}])
def test_a_bad_request_is_refused(client: TestClient, corpus, change):
    assert client.post("/recipes/search", json={"q": "pie", **change}).status_code == 422


def test_search_needs_a_signed_in_user(client: TestClient, corpus):
    del app.dependency_overrides[verify_cognito_token]

    assert client.post("/recipes/search", json={"q": "pie"}).status_code in (401, 403)
