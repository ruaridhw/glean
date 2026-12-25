# backend/tests/receipts/test_schemas.py
from __future__ import annotations

import json
import logging
from pathlib import Path
from typing import get_args

import pytest
from pydantic import ValidationError

from glean.meal_plan.schemas import CompressedPantryItem
from glean.receipts.schemas import INGREDIENT_CATEGORY_FOOD_GROUPS, IngredientCategory, ParsedIngredient, ScanResponse

# Frozen wire examples, consumed by Flutter through its real decoder and
# seeded SQLite repositories. Neither side parses the other side's source.
WIRE_ITEMS = json.loads((Path(__file__).parents[1] / "fixtures/receipt_taxonomy.json").read_text())["items"]
EXPECTED_CLIENT_TAXONOMY: dict[str, str] = {
    item["category"]: item["food_group"] for item in WIRE_ITEMS if item["category"] is not None
}


def _make_ingredient(**overrides: object) -> ParsedIngredient:
    defaults: dict[str, object] = {
        "name": "chicken breast",
        "quantity": 500,
        "unit": "g",
        "unit_price": None,
        "confidence": 0.9,
    }
    defaults.update(overrides)
    return ParsedIngredient(**defaults)


def test_taxonomy_matches_the_mobile_client_exactly() -> None:
    assert INGREDIENT_CATEGORY_FOOD_GROUPS == EXPECTED_CLIENT_TAXONOMY
    for wire in WIRE_ITEMS:
        # food_group is emitted, not accepted as an independent model input.
        parsed = ParsedIngredient.model_validate({key: value for key, value in wire.items() if key != "food_group"})
        # A response without the newer size flag stays valid; the app ignores the flag when it is there.
        assert parsed.model_dump(mode="json") == {**wire, "size_estimated": False}


def test_taxonomy_matches_ingredient_category_literal() -> None:
    """IngredientCategory is hand-written (ty can't check a dynamically-built Literal), so
    this guards it against drifting away from INGREDIENT_CATEGORY_FOOD_GROUPS."""
    assert set(get_args(IngredientCategory)) == set(INGREDIENT_CATEGORY_FOOD_GROUPS)


@pytest.mark.parametrize(("category", "expected_food_group"), EXPECTED_CLIENT_TAXONOMY.items())
def test_food_group_is_derived_deterministically_from_category(category: str, expected_food_group: str) -> None:
    ingredient = _make_ingredient(category=category)
    assert ingredient.food_group == expected_food_group


def test_null_category_yields_other_food_group() -> None:
    """Receipt proposals always emit a deterministic UI bucket, even with no category.
    Meal-plan inputs separately allow null food_group (#95)."""
    ingredient = _make_ingredient(category=None)
    assert ingredient.category is None
    assert ingredient.food_group == "other"


def test_category_defaults_to_null_and_food_group_defaults_to_other_when_omitted() -> None:
    ingredient = _make_ingredient()
    assert ingredient.category is None
    assert ingredient.food_group == "other"


def test_food_group_cannot_be_supplied_directly() -> None:
    """food_group is a computed field: the LLM cannot set it independently of category."""
    with pytest.raises(ValidationError):
        ParsedIngredient(
            name="chicken breast",
            quantity=500,
            unit="g",
            unit_price=None,
            confidence=0.9,
            category="red_meat",
            food_group="dairy",  # deliberately inconsistent with category
        )


def test_out_of_taxonomy_category_falls_back_to_null_category_and_other_food_group(
    caplog: pytest.LogCaptureFixture,
) -> None:
    with caplog.at_level(logging.WARNING, logger="glean"):
        ingredient = _make_ingredient(category="artisanal-cheese-boutique")

    assert ingredient.category is None
    assert ingredient.food_group == "other"


def test_out_of_taxonomy_category_fallback_is_observable(caplog: pytest.LogCaptureFixture) -> None:
    """The fallback must be logged so it can't silently become the common case."""
    with caplog.at_level(logging.WARNING, logger="glean"):
        _make_ingredient(category="artisanal-cheese-boutique")

    assert any("out-of-taxonomy" in record.message for record in caplog.records)


def test_in_taxonomy_category_does_not_trigger_fallback_warning(caplog: pytest.LogCaptureFixture) -> None:
    with caplog.at_level(logging.WARNING, logger="glean"):
        _make_ingredient(category="red_meat")

    assert not any("out-of-taxonomy" in record.message for record in caplog.records)


def test_categorised_ingredient_satisfies_meal_plan_food_group_validation() -> None:
    """A derived receipt bucket remains valid for nullable meal-plan inputs."""
    ingredient = _make_ingredient(category="poultry")

    pantry_item = CompressedPantryItem(
        id=1,
        name=ingredient.name,
        quantity=ingredient.quantity,
        unit=ingredient.unit,
        food_group=ingredient.food_group,
        urgency_score=10.0,
    )

    assert pantry_item.food_group == "protein"


def test_uncategorised_ingredient_also_satisfies_meal_plan_food_group_validation() -> None:
    """The receipt fallback remains accepted by nullable meal-plan inputs."""
    ingredient = _make_ingredient(category=None)

    pantry_item = CompressedPantryItem(
        id=1,
        name=ingredient.name,
        quantity=ingredient.quantity,
        unit=ingredient.unit,
        food_group=ingredient.food_group,
        urgency_score=10.0,
    )

    assert pantry_item.food_group == "other"


def test_an_ingredient_group_sets_the_food_group_and_fills_the_older_category() -> None:
    ingredient = _make_ingredient(ingredient_group="tomatoes_peppers_and_aubergines")
    assert ingredient.ingredient_group == "tomatoes_peppers_and_aubergines"
    assert ingredient.category == "nightshades"
    assert ingredient.food_group == "vegetables"


def test_a_group_with_no_older_category_leaves_category_null_but_still_sets_the_food_group() -> None:
    ingredient = _make_ingredient(ingredient_group="baking")
    assert ingredient.category is None
    assert ingredient.food_group == "carbohydrates"


def test_a_household_group_has_the_other_food_group() -> None:
    ingredient = _make_ingredient(ingredient_group="household")
    assert ingredient.food_group == "other"


def test_a_category_alone_fills_the_ingredient_group() -> None:
    ingredient = _make_ingredient(category="berries")
    assert ingredient.ingredient_group == "fruit"


def test_an_out_of_catalogue_group_falls_back_to_null_and_is_logged(caplog: pytest.LogCaptureFixture) -> None:
    with caplog.at_level(logging.WARNING, logger="glean"):
        ingredient = _make_ingredient(ingredient_group="artisanal-cheese-boutique")

    assert ingredient.ingredient_group is None
    assert ingredient.food_group == "other"
    assert any("out-of-catalogue" in record.message for record in caplog.records)


def test_the_group_wins_where_category_and_group_disagree() -> None:
    ingredient = _make_ingredient(ingredient_group="dairy", category="red_meat")
    assert ingredient.category == "dairy"
    assert ingredient.food_group == "dairy"


def test_a_category_in_the_groups_own_fruit_family_is_kept() -> None:
    ingredient = _make_ingredient(ingredient_group="fruit", category="citrus")
    assert ingredient.category == "citrus"


def test_a_size_the_model_does_not_mention_is_not_estimated() -> None:
    assert _make_ingredient().size_estimated is False
    assert _make_ingredient(size_estimated=None).size_estimated is False
    assert _make_ingredient().model_dump()["size_estimated"] is False


def test_an_estimated_size_is_reported_and_described_to_the_model() -> None:
    assert _make_ingredient(size_estimated=True).model_dump()["size_estimated"] is True
    schema = ParsedIngredient.model_json_schema()
    assert schema["properties"]["size_estimated"]["description"]
    assert "size_estimated" not in schema["required"]


def _scan_reply(**bad: str) -> str:
    """A model reply as raw JSON text, which is how NaN and Infinity arrive."""
    fields = {"quantity": "500", "unit_price": "0.007", **bad}
    broken = (
        f'{{"name": "rice", "quantity": {fields["quantity"]}, "unit": "g", "unit_price": {fields["unit_price"]},'
        ' "confidence": 0.9, "size_estimated": true}'
    )
    good = '{"name": "milk", "quantity": 1136, "unit": "ml", "unit_price": 0.001, "confidence": 0.95}'
    return f'{{"items": [{broken}, {good}]}}'


@pytest.mark.parametrize("quantity", ["NaN", "Infinity", "-Infinity", "0", "-2"])
def test_an_unusable_quantity_becomes_one_unit_to_review_and_keeps_the_scan(quantity: str) -> None:
    broken, good = ScanResponse.model_validate_json(_scan_reply(quantity=quantity)).items

    assert (broken.name, broken.quantity, broken.unit) == ("rice", 1, "units")
    assert broken.unit_price is None
    assert broken.confidence == 0
    assert broken.size_estimated is False
    assert (good.quantity, good.unit, good.unit_price, good.confidence) == (1136, "ml", 0.001, 0.95)


@pytest.mark.parametrize("unit_price", ["NaN", "Infinity", "0", "-1.35"])
def test_an_unusable_price_is_dropped_and_the_quantity_kept(unit_price: str) -> None:
    item = ScanResponse.model_validate_json(_scan_reply(unit_price=unit_price)).items[0]

    assert item.unit_price is None
    assert (item.quantity, item.unit, item.confidence, item.size_estimated) == (500, "g", 0.9, True)


def test_a_counted_item_is_never_estimated() -> None:
    assert _make_ingredient(unit="units", size_estimated=True).size_estimated is False
