"""POST /recipes/discover over a real corpus store."""

from __future__ import annotations

from typing import TYPE_CHECKING

import pytest

from glean.dependencies import verify_cognito_token
from glean.main import app
from glean.recipe_api.blob_store import FilesystemBlobStore
from glean.recipes.corpus import RecipeCorpusStore
from tests.recipes.corpus_fixtures import synthetic_recipe

if TYPE_CHECKING:
    from fastapi.testclient import TestClient

BODY = {"seed": 3, "pantry": [], "dietary_flags": []}


@pytest.fixture
def corpus(tmp_path, monkeypatch) -> RecipeCorpusStore:
    store = RecipeCorpusStore(FilesystemBlobStore(tmp_path))
    for index in range(3):
        store.save(synthetic_recipe(f"test:{index}", title=f"Dish {index}", ingredients=["rice"]))
    monkeypatch.setattr("glean.recipes.service.RecipeCorpusStore", lambda: store)
    return store


def test_discover_pages_the_corpus(client: TestClient, corpus):
    first = client.post("/recipes/discover", json={**BODY, "page_size": 2}).json()
    second = client.post("/recipes/discover", json={**BODY, "page_size": 2, "cursor": first["next_cursor"]}).json()

    ids = [item["external_id"] for item in first["items"] + second["items"]]
    assert sorted(ids) == ["test:0", "test:1", "test:2"]
    assert second["next_cursor"] is None
    assert first["categories"][0] == {"id": "for_you", "title": "For you"}
    assert set(first["items"][0]) == {
        "external_id",
        "title",
        "cuisine",
        "difficulty",
        "total_time_mins",
        "dietary_flags",
        "reason",
    }


def test_a_dietary_flag_with_no_stored_decision_leaves_nothing(client: TestClient, corpus):
    response = client.post("/recipes/discover", json={**BODY, "dietary_flags": ["vegan"]})

    assert response.json() == {"items": [], "next_cursor": None, "categories": []}


@pytest.mark.parametrize(
    "change",
    [
        {"category": "nope"},
        {"cursor": "nonsense"},
        {"page_size": 0},
        {"page_size": 51},
        {"seed": None},
        {"dietary_flags": None},
    ],
)
def test_discover_refuses_a_bad_request(client: TestClient, corpus, change):
    assert client.post("/recipes/discover", json={**BODY, **change}).status_code == 422


def test_discover_needs_a_signed_in_user(client: TestClient, corpus):
    del app.dependency_overrides[verify_cognito_token]

    assert client.post("/recipes/discover", json=BODY).status_code in (401, 403)
