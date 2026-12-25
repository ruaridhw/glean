"""The browse feed's ordering and paging: pure, so a synthetic corpus is the whole world."""

from __future__ import annotations

import itertools
from datetime import UTC, datetime, timedelta

import pytest

from glean.recipes.attributes import Cuisine, DishType, MainProtein, RecipeAttributes
from glean.recipes.discover import Category, DiscoverRequest, InvalidCursor, discover
from glean.recipes.search_index import RecipeSummary

NOW = datetime(2026, 12, 25, 12, tzinfo=UTC)
CUISINES = [Cuisine.MEXICAN, Cuisine.ITALIAN, Cuisine.THAI, Cuisine.INDIAN, Cuisine.BRITISH]
PROTEINS = [MainProtein.CHICKEN, MainProtein.BEEF, MainProtein.FISH, MainProtein.BEANS_AND_PULSES]
DISHES = [DishType.CURRY, DishType.STIR_FRY, DishType.PASTA_DISH, DishType.SALAD_OR_BOWL, DishType.PIE_OR_BAKE]


def recipe(recipe_id: str, *ingredients: str, title: str | None = None, mins: int | None = 40) -> RecipeSummary:
    return RecipeSummary(
        external_id=recipe_id,
        key=f"{recipe_id}.json",
        title=title or f"Recipe {recipe_id}",
        total_time_mins=mins,
        ingredient_names=list(ingredients),
    )


def attrs(cuisine=Cuisine.UNSURE, protein=MainProtein.UNSURE, dish=DishType.UNSURE) -> RecipeAttributes:
    return RecipeAttributes(cuisine=cuisine, main_protein=protein, dish_type=dish)


def synthetic(count: int = 420) -> tuple[list[RecipeSummary], dict[str, RecipeAttributes]]:
    summaries, attributes = [], {}
    for index in range(count):
        recipe_id = f"r{index:04d}"
        names = [f"thing{index % 37}", f"stuff{index % 11}", "salt"]
        if index % 7 == 0:
            names.append("chicken thigh")
        summaries.append(recipe(recipe_id, *names, mins=10 + index % 50))
        attributes[recipe_id] = attrs(CUISINES[index % 5], PROTEINS[index % 4], DISHES[index % 3])
    return summaries, attributes


def pantry(name: str, expires: int | None = None, item_id: int = 1) -> dict:
    return {
        "id": item_id,
        "name": name,
        "quantity": 1,
        "unit": "each",
        "urgency_score": 1.0,
        "expires_in_days": expires,
    }


def cooked(recipe_id: str, days_ago: int, rating: str | None = None, title: str = "Something") -> dict:
    return {
        "recipe_id": recipe_id,
        "title": title,
        "cooked_at": (NOW - timedelta(days=days_ago)).isoformat(),
        "rating": rating,
    }


def request(**fields) -> DiscoverRequest:
    return DiscoverRequest.model_validate({"seed": 1, "pantry": [], "dietary_flags": [], **fields})


def page(summaries, attributes=None, *, excluded=frozenset(), **fields):
    return discover(
        request(**fields),
        summaries=summaries,
        attributes=attributes or {},
        dietary_excluded_ids=excluded,
        now=NOW,
    )


def every_id(summaries, attributes=None, *, excluded=frozenset(), **fields) -> list[str]:
    ids: list[str] = []
    cursor = None
    for _ in range(len(summaries) + 2):
        result = page(summaries, attributes, excluded=excluded, cursor=cursor, **fields)
        ids += [item.external_id for item in result.items]
        cursor = result.next_cursor
        if cursor is None:
            return ids
    raise AssertionError("paging never ended")


def categories(summaries, attributes=None, **fields) -> list[str]:
    return [category.id for category in page(summaries, attributes, **fields).categories]


RICH = {
    "pantry": [pantry("chicken thigh", 2), pantry("thing3", 9, 2)],
    "cooked_history": [cooked("r0005", 60, "up"), cooked("r0006", 3)],
}


@pytest.mark.parametrize("category", list(Category))
@pytest.mark.parametrize("page_size", [1, 7, 50])
def test_paging_returns_every_recipe_of_a_category_exactly_once(category, page_size):
    summaries, attributes = synthetic()

    paged = every_id(summaries, attributes, category=category, page_size=page_size, **RICH)

    assert len(paged) == len(set(paged))
    whole = every_id(summaries, attributes, category=category, page_size=50, **RICH)
    assert paged == whole
    assert paged


def test_for_you_holds_every_eligible_recipe():
    summaries, attributes = synthetic()

    ids = every_id(summaries, attributes)

    assert sorted(ids) == [summary.external_id for summary in summaries]


def test_the_same_seed_repeats_the_order_and_another_seed_changes_it():
    summaries, attributes = synthetic()

    assert every_id(summaries, attributes, seed=1) == every_id(list(reversed(summaries)), attributes, seed=1)
    assert every_id(summaries, attributes, seed=1) != every_id(summaries, attributes, seed=2)


@pytest.mark.parametrize("seed", range(8))
def test_the_best_matches_stay_on_top_whatever_the_seed(seed):
    summaries = [recipe(f"plain{i}", "water") for i in range(40)]
    summaries += [
        recipe("expiring", "salmon", "rice", "leek"),
        recipe("stocked", "rice", "leek"),
    ]

    ids = every_id(summaries, pantry=[pantry("salmon", 1), pantry("rice"), pantry("leek")], seed=seed)

    assert ids[:2] == ["expiring", "stocked"]


def test_the_scoring_terms_rank_in_their_order_of_weight():
    summaries = [
        recipe("expiring", "salmon", "a1", "a2", "a3", "a4"),
        recipe("stocked", "rice", "leek"),
        recipe("liked", "b1", "b2", mins=90),
        recipe("quick", "c1", "c2", mins=20),
        recipe("none", "d1", "d2", mins=90),
        recipe("history", "e1", mins=90),
    ]
    attributes = {"liked": attrs(Cuisine.THAI), "history": attrs(Cuisine.THAI)}

    ids = every_id(
        summaries,
        attributes,
        pantry=[pantry("salmon", 7), pantry("rice"), pantry("leek")],
        cooked_history=[cooked("history", 10, "up")],
        max_active_time_mins=30,
    )

    assert ids == ["expiring", "stocked", "liked", "quick", "none"]


@pytest.mark.parametrize(
    ("first", "second"),
    [
        (attrs(Cuisine.THAI, MainProtein.FISH), attrs(Cuisine.THAI, MainProtein.FISH)),
        (attrs(dish=DishType.CURRY), attrs(dish=DishType.CURRY)),
    ],
)
def test_neighbours_are_spread_while_an_alternative_remains(first, second):
    summaries = [recipe(f"a{i}", "rice") for i in range(5)] + [recipe(f"b{i}", "bean") for i in range(5)]
    attributes = {f"a{i}": first if i % 2 else second for i in range(5)}

    ids = every_id(summaries, attributes, pantry=[pantry("rice")])

    assert all(not (x.startswith("a") and y.startswith("a")) for x, y in itertools.pairwise(ids))


def test_shared_cuisine_alone_may_neighbour():
    summaries = [recipe(f"a{i}", "rice") for i in range(3)] + [recipe("b", "bean")]
    attributes = {
        "a0": attrs(Cuisine.THAI, MainProtein.FISH),
        "a1": attrs(Cuisine.THAI, MainProtein.BEEF),
        "a2": attrs(Cuisine.THAI, MainProtein.PORK),
    }

    assert every_id(summaries, attributes, pantry=[pantry("rice")])[-1] == "b"


@pytest.mark.parametrize("category", list(Category))
def test_no_category_leaks_an_excluded_recipe(category):
    summaries, attributes = synthetic()
    barred = frozenset(f"r{i:04d}" for i in range(0, 420, 3))
    disliked = {summary.external_id for summary in summaries if "stuff4" in summary.ingredient_names}

    ids = every_id(
        summaries,
        attributes,
        category=category,
        excluded=barred,
        profile={"disliked_ingredients": ["stuff4"]},
        pantry=RICH["pantry"],
        cooked_history=[
            cooked("r0005", 60, "up"),
            cooked("r0007", 3),
            cooked("r0014", 100, "down"),
        ],
    )

    assert ids
    assert not set(ids) & (barred | disliked | {"r0007", "r0014"})


def test_a_recent_cook_without_an_id_is_left_out_by_title():
    summaries = [recipe("a", "x", title="Fish Pie"), recipe("b", "x")]
    row = {"title": "fish  pie", "cooked_at": NOW.isoformat()}

    assert every_id(summaries, cooked_history=[row]) == ["b"]


def test_an_empty_pantry_and_history_offer_only_what_needs_neither():
    summaries, attributes = synthetic()

    result = page(summaries, attributes)

    assert [category.id for category in result.categories] == ["for_you", "quick"]
    assert {item.reason for item in result.items} == {""}


def test_all_unsure_attributes_are_neutral():
    summaries, _ = synthetic(60)

    ids = every_id(summaries, cooked_history=[cooked("r0001", 60, "up")])

    assert sorted(ids) == [summary.external_id for summary in summaries]
    assert categories(summaries, cooked_history=[cooked("r0001", 60, "up")]) == ["for_you", "quick"]


def test_an_empty_corpus_has_no_categories():
    result = page([])

    assert (result.items, result.next_cursor, result.categories) == ([], None, [])


def test_because_you_liked_follows_the_latest_thumbs_up():
    summaries = [
        recipe("old", "x", title="Old Pasta"),
        recipe("new", "x", title="Fish Tacos"),
        recipe("mex", "x"),
        recipe("ital", "x"),
    ]
    attributes = {
        "old": attrs(Cuisine.ITALIAN),
        "new": attrs(Cuisine.MEXICAN),
        "mex": attrs(Cuisine.MEXICAN),
        "ital": attrs(Cuisine.ITALIAN),
    }
    history = [cooked("old", 80, "up"), cooked("new", 50, "up")]

    result = page(summaries, attributes, cooked_history=history, category="because_you_liked")

    titles = {category.id: category.title for category in result.categories}
    assert titles["because_you_liked"] == "Because you liked Fish Tacos"
    assert [item.external_id for item in result.items] == ["mex"]


def test_not_had_lately_leaves_out_what_was_cooked_in_six_weeks():
    summaries = [recipe(i, "x") for i in ("cooked", "same", "other")]
    attributes = {
        "cooked": attrs(Cuisine.THAI, MainProtein.FISH),
        "same": attrs(Cuisine.THAI, MainProtein.FISH),
        "other": attrs(Cuisine.ITALIAN, MainProtein.FISH),
    }

    result = page(summaries, attributes, cooked_history=[cooked("cooked", 5)], category="not_had_lately")

    assert [(item.external_id, item.reason) for item in result.items] == [("other", "No Italian in six weeks")]


def test_quick_needs_a_known_time_of_25_minutes_or_less():
    summaries = [recipe("a", "x", mins=25), recipe("b", "x", mins=26), recipe("c", "x", mins=None)]

    assert every_id(summaries, category="quick") == ["a"]


def test_use_up_holds_recipes_using_food_that_goes_off_this_week():
    summaries = [recipe("soon", "spinach"), recipe("later", "carrot"), recipe("none", "kale")]

    ids = every_id(summaries, category="use_up", pantry=[pantry("spinach", 7), pantry("carrot", 8, 2)])

    assert ids == ["soon"]


@pytest.mark.parametrize(
    ("days", "reason"),
    [
        (2, "Uses your chicken, 2 days left"),
        (1, "Uses your chicken, 1 day left"),
        (0, "Uses your chicken, use it today"),
        (-1, "Uses your chicken, past its date"),
    ],
)
def test_the_reason_names_the_food_going_off(days, reason):
    result = page([recipe("a", "chicken", "rice")], pantry=[pantry("chicken", days)])

    assert result.items[0].reason == reason


@pytest.mark.parametrize(
    ("ingredients", "names", "reason"),
    [
        (["leeks", "rice", "stock", "salt", "olive oil"], ["leek", "rice"], "You have 2 of 3 ingredients"),
        (["leek", "rice", "stock", "miso", "lime"], ["leek", "rice"], ""),
        (["salt", "olive oil"], ["salt"], ""),
    ],
)
def test_the_reason_counts_ingredients_without_staples(ingredients, names, reason):
    stocked = [pantry(name, item_id=i) for i, name in enumerate(names)]

    assert page([recipe("a", *ingredients)], pantry=stocked).items[0].reason == reason


@pytest.mark.parametrize(("days", "when"), [(3, "recently"), (21, "3 weeks ago"), (70, "10 weeks ago")])
def test_the_reason_says_when_a_shared_cuisine_was_liked(days, when):
    summaries = [recipe("liked", "x"), recipe("a", "y")]
    attributes = {"liked": attrs(Cuisine.MEXICAN), "a": attrs(Cuisine.MEXICAN)}

    result = page(summaries, attributes, cooked_history=[cooked("liked", days, "up")])

    assert next(item for item in result.items if item.external_id == "a").reason == f"You liked Mexican {when}"


@pytest.mark.parametrize("cursor", ["nonsense", "", "Zm9yX3lvdTotMQ==", "Zm9yX3lvdTp4", "é", "cXVpY2s6Mg=="])
def test_a_cursor_this_category_never_issued_is_refused(cursor):
    with pytest.raises(InvalidCursor):
        page([recipe("a", "x")], cursor=cursor)


def test_a_cursor_past_the_end_of_a_shrunk_corpus_ends_the_feed():
    summaries, _ = synthetic(40)
    cursor = page(summaries, page_size=30).next_cursor

    result = page(summaries[:5], cursor=cursor)

    assert (result.items, result.next_cursor) == ([], None)


def test_a_history_older_than_six_weeks_leaves_everything_overdue():
    summaries = [recipe("old", "x"), recipe("a", "x")]
    attributes = {"old": attrs(Cuisine.THAI), "a": attrs(Cuisine.THAI)}

    ids = every_id(summaries, attributes, cooked_history=[cooked("old", 60)], category="not_had_lately")

    assert sorted(ids) == ["a", "old"]
