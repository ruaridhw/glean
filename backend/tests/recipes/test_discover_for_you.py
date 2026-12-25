"""The "For you" blend: several signals score a recipe, and the reasons vary down the feed."""

from __future__ import annotations

import itertools
import random
from datetime import timedelta
from typing import TYPE_CHECKING

import pytest

from glean.recipes.attributes import ActiveTimeBucket, Cuisine, DishType, MainProtein, RecipeAttributes
from glean.recipes.discover import discover

from .test_discover import NOW, cooked, every_id, page, pantry, recipe, request

if TYPE_CHECKING:
    from glean.recipes.search_index import RecipeSummary

CUISINES = [
    Cuisine.MEXICAN, Cuisine.ITALIAN, Cuisine.THAI, Cuisine.INDIAN,
    Cuisine.BRITISH, Cuisine.JAPANESE, Cuisine.FRENCH, Cuisine.MIDDLE_EASTERN,
]  # fmt: skip
PROTEINS = {
    MainProtein.CHICKEN: "chicken thigh",
    MainProtein.BEEF: "beef mince",
    MainProtein.FISH: "salmon fillet",
    MainProtein.BEANS_AND_PULSES: "chickpeas",
    MainProtein.PORK: "pork loin",
}
DISHES = [DishType.CURRY, DishType.STIR_FRY, DishType.PASTA_DISH, DishType.SALAD_OR_BOWL, DishType.PIE_OR_BAKE]
VEG = ["spinach", "courgette", "red pepper", "mushrooms", "leek", "carrot", "broccoli", "aubergine", "kale", "fennel"]
OTHER = ["rice", "pasta", "coconut milk", "chopped tomatoes", "parmesan", "soy sauce", "lime", "feta", "noodles"]
EXPIRING = [
    "spinach", "chicken thigh", "mushrooms", "courgette", "red pepper", "leek", "coconut milk", "feta", "carrot",
    "broccoli",
]  # fmt: skip
EXPIRES_IN = [1, 2, 3, 4, 4, 5, 5, 6, 6, 7]
STOCKED = ["rice", "pasta", "chopped tomatoes", "soy sauce", "lime", "parmesan", "noodles"]
# 2026-12-23 is a Wednesday, 2026-12-26 a Saturday.
WEDNESDAY = "2026-12-23"
SATURDAY = "2026-12-26"


def corpus(count: int = 500) -> tuple[list[RecipeSummary], dict[str, RecipeAttributes]]:
    rng = random.Random(7)
    summaries, attributes = [], {}
    for index in range(count):
        recipe_id = f"r{index:04d}"
        cuisine, protein, dish = rng.choice(CUISINES), rng.choice(list(PROTEINS)), rng.choice(DISHES)
        names = [PROTEINS[protein], *rng.sample(VEG, 2), *rng.sample(OTHER, 4), "salt"]
        summaries.append(recipe(recipe_id, *names, mins=rng.choice([20, 25, 30, 45, 60])))
        attributes[recipe_id] = RecipeAttributes(
            cuisine=cuisine,
            main_protein=protein,
            dish_type=dish,
            active_time=ActiveTimeBucket.from_text(rng.choice(["15-30", "30-45"])),
        )
    return summaries, attributes


def household(summaries, attributes) -> dict:
    rng = random.Random(11)

    def of(*cuisines):
        return [s.external_id for s in summaries if attributes[s.external_id].cuisine in cuisines]

    stocked = [pantry(name, days, i) for i, (name, days) in enumerate(zip(EXPIRING, EXPIRES_IN, strict=True))]
    stocked += [pantry(name, item_id=20 + i) for i, name in enumerate(STOCKED)]
    history = [cooked(of(Cuisine.MEXICAN)[0], 20, "up"), cooked(of(Cuisine.MEXICAN)[1], 27, "up")]
    often = of(Cuisine.BRITISH, Cuisine.ITALIAN, Cuisine.MEXICAN, Cuisine.INDIAN)
    history += [cooked(rng.choice(often), rng.randint(2, 40)) for _ in range(30)]
    return {
        "pantry": stocked,
        "cooked_history": history,
        "profile": {
            "favourite_meals": [{"text": "x", "recipe_id": of(Cuisine.INDIAN)[-1]}],
            "loved_ingredients": ["salmon"],
            "cuisines_liked": ["Japanese"],
            "cuisines_avoided": ["French"],
        },
        "max_active_time_mins": 30,
        "local_date": WEDNESDAY,
    }


def kind_of(reason: str) -> str:
    for start, kind in (
        ("Uses your", "expiry"),
        ("You have", "stock"),
        ("You liked", "liked"),
        ("One of your favourites", "favourite"),
        ("Uses ", "loved"),
        ("A cuisine you like", "cuisine"),
        ("No ", "fresh"),
        ("Ready in", "time"),
        ("Only ", "time"),
        ("Something different", "wild"),
    ):
        if reason.startswith(start):
            return kind
    return ""


def reasons(summaries, attributes, count: int, **fields) -> list[str]:
    return [item.reason for item in page(summaries, attributes, page_size=count, **fields).items]


@pytest.mark.parametrize("seed", range(5))
def test_the_first_cards_give_several_reasons_and_few_are_about_expiry(seed):
    summaries, attributes = corpus()

    kinds = [kind_of(r) for r in reasons(summaries, attributes, 12, seed=seed, **household(summaries, attributes))]

    assert len(set(kinds)) >= 4
    assert kinds.count("expiry") <= 3


def test_no_neighbours_share_a_reason_and_any_eight_hold_at_most_two_about_expiry():
    summaries, attributes = corpus()

    kinds = [kind_of(r) for r in reasons(summaries, attributes, 50, **household(summaries, attributes))]

    assert all(a != b for a, b in itertools.pairwise(kinds) if a and b)
    assert all(kinds[i : i + 8].count("expiry") <= 2 for i in range(len(kinds) - 7))


def test_food_expiring_within_a_day_takes_the_first_slot():
    summaries, attributes = corpus()
    fields = household(summaries, attributes)

    assert reasons(summaries, attributes, 1, **fields) == ["Uses your spinach, 1 day left"]


@pytest.mark.parametrize("seed", range(5))
def test_for_you_is_not_a_copy_of_use_up(seed):
    summaries, attributes = corpus()
    fields = household(summaries, attributes) | {"seed": seed, "page_size": 10}

    blended = {item.external_id for item in page(summaries, attributes, **fields).items}
    use_up = {item.external_id for item in page(summaries, attributes, category="use_up", **fields).items}

    assert len(blended & use_up) <= 4


def test_an_avoided_cuisine_sinks_to_the_end_but_stays():
    summaries, attributes = corpus()

    ids = every_id(summaries, attributes, page_size=50, **household(summaries, attributes))

    french = [i for i, recipe_id in enumerate(ids) if attributes[recipe_id].cuisine is Cuisine.FRENCH]
    assert french
    assert min(french) >= len(ids) - len(french)


def test_about_one_card_in_eight_is_something_different_and_rarely_cooked():
    summaries, attributes = corpus()
    fields = household(summaries, attributes)

    items = page(summaries, attributes, page_size=48, **fields).items

    wild = [item for item in items if item.reason == "Something different"]
    assert 4 <= len(wild) <= 7
    cooks = [attributes[row["recipe_id"]] for row in fields["cooked_history"]]
    for item in wild:
        kind = attributes[item.external_id]
        assert kind.cuisine is not Cuisine.FRENCH
        assert (
            sum(c.cuisine is kind.cuisine for c in cooks) <= 1 or sum(c.dish_type is kind.dish_type for c in cooks) <= 1
        )


@pytest.mark.parametrize("seed", range(5))
def test_a_loved_ingredient_does_not_take_over_the_feed(seed):
    summaries, attributes = corpus()

    items = page(summaries, attributes, page_size=18, seed=seed, **household(summaries, attributes)).items

    proteins = [attributes[item.external_id].main_protein for item in items]
    assert max(proteins.count(protein) for protein in PROTEINS) <= 6
    assert proteins.count(MainProtein.FISH) >= 2


@pytest.mark.parametrize("seed", range(5))
def test_something_different_is_not_a_taste_the_household_already_has(seed):
    summaries, attributes = corpus()

    items = page(summaries, attributes, page_size=48, seed=seed, **household(summaries, attributes)).items

    wild = [item for item in items if item.reason == "Something different"]
    assert wild
    for item in wild:
        kind = attributes[item.external_id]
        assert kind.main_protein is not MainProtein.FISH
        assert kind.cuisine not in {Cuisine.JAPANESE, Cuisine.MEXICAN}


@pytest.mark.parametrize(
    "missing",
    [
        {"pantry": []},
        {"cooked_history": []},
        {"profile": None},
        {"max_active_time_mins": None},
        {"local_date": None},
        {"pantry": [], "cooked_history": [], "profile": None, "max_active_time_mins": None},
    ],
)
def test_each_missing_signal_degrades_to_the_rest(missing):
    summaries, attributes = corpus(200)
    fields = household(summaries, attributes) | missing

    ids = every_id(summaries, attributes, page_size=50, **fields)

    assert len(ids) == len(set(ids))
    top = [attributes[recipe_id] for recipe_id in ids[:16]]
    assert len({k.cuisine for k in top}) >= 3
    assert not any(a.dish_type is b.dish_type for a, b in itertools.pairwise(top))


def test_with_no_signals_the_mix_is_shuffled_and_unexplained():
    summaries, attributes = corpus(200)

    items = page(summaries, attributes, page_size=50).items

    assert {item.reason for item in items} == {""}
    assert [item.external_id for item in items] != sorted(item.external_id for item in items)


@pytest.mark.parametrize("page_size", [1, 7, 50])
def test_for_you_pages_every_recipe_exactly_once(page_size):
    summaries, attributes = corpus(160)
    fields = household(summaries, attributes)

    paged = every_id(summaries, attributes, page_size=page_size, **fields)

    assert paged == every_id(summaries, attributes, page_size=50, **fields)
    barred = {row["recipe_id"] for row in fields["cooked_history"]}
    assert sorted(paged) == sorted(s.external_id for s in summaries if s.external_id not in barred)


@pytest.mark.parametrize(
    ("fields", "reason"),
    [
        ({"profile": {"favourite_meals": [{"text": "Recipe a"}]}}, "One of your favourites"),
        ({"profile": {"loved_ingredients": ["Salmon"]}}, "Uses salmon, which you love"),
        ({"profile": {"cuisines_liked": ["thai food"]}}, "A cuisine you like: Thai"),
        ({"max_active_time_mins": 30}, "Ready in 20 minutes"),
        ({"cooked_history": [cooked("elsewhere", 5)]}, "No Thai in six weeks"),
    ],
)
def test_the_reason_states_the_leading_signal(fields, reason):
    summaries = [recipe("a", "salmon fillet", mins=20), recipe("elsewhere", "x")]
    attributes = {"a": RecipeAttributes(cuisine=Cuisine.THAI), "elsewhere": RecipeAttributes(cuisine=Cuisine.BRITISH)}

    items = page(summaries, attributes, **fields).items

    assert next(item for item in items if item.external_id == "a").reason == reason


def test_a_long_recipe_with_short_hands_on_time_says_so():
    summaries = [recipe("a", "x", mins=90)]
    attributes = {"a": RecipeAttributes(active_time=ActiveTimeBucket.from_text("15-30"))}

    items = page(summaries, attributes, max_active_time_mins=45).items

    assert items[0].reason == "Only 30 minutes hands-on"


def test_the_time_cap_matters_more_on_a_weeknight():
    summaries = [recipe("quick", "x", mins=20), recipe("loved", "salmon", mins=90)]
    fields = {"max_active_time_mins": 30, "profile": {"loved_ingredients": ["salmon"]}}

    weeknight = every_id(summaries, local_date=WEDNESDAY, **fields)
    weekend = every_id(summaries, local_date=SATURDAY, **fields)

    assert (weeknight[0], weekend[0]) == ("quick", "loved")


def test_the_server_date_decides_the_weekday_without_a_local_date():
    summaries = [recipe("quick", "x", mins=20), recipe("loved", "salmon", mins=90)]
    fields = {"max_active_time_mins": 30, "profile": {"loved_ingredients": ["salmon"]}}
    expected = SATURDAY if NOW.weekday() >= 4 else WEDNESDAY

    assert every_id(summaries, **fields) == every_id(summaries, local_date=expected, **fields)


def test_repeated_recent_likes_outrank_one_old_like():
    summaries = [recipe(i, "x") for i in ("t1", "t2", "i1", "thai", "italian")]
    attributes = {
        i: RecipeAttributes(cuisine=Cuisine.THAI if i.startswith("t") else Cuisine.ITALIAN)
        for i in ("t1", "t2", "i1", "thai", "italian")
    }
    history = [cooked("t1", 45, "up"), cooked("t2", 50, "up"), cooked("i1", 80, "up")]

    ids = every_id(summaries, attributes, cooked_history=history)

    assert ids.index("thai") < ids.index("italian")


@pytest.mark.parametrize("category", ["for_you", "use_up", "quick", "because_you_liked", "not_had_lately"])
@pytest.mark.parametrize("pause", [timedelta(seconds=7), timedelta(hours=9)])
def test_time_passing_between_pages_neither_repeats_nor_skips_a_recipe(category, pause):
    summaries, attributes = corpus()
    fields = household(summaries, attributes) | {"category": category, "page_size": 50}
    at_once = every_id(summaries, attributes, **fields)

    paged, cursor, clock = [], None, NOW
    while cursor is not None or not paged:
        result = discover(
            request(**fields, cursor=cursor),
            summaries=summaries,
            attributes=attributes,
            dietary_excluded_ids=frozenset(),
            now=clock,
        )
        paged += [item.external_id for item in result.items]
        cursor, clock = result.next_cursor, clock + pause

    assert paged == at_once


@pytest.mark.parametrize("seed", range(5))
def test_a_single_thumbs_up_does_not_steer_the_feed(seed):
    # A new household: one rated meal, no tastes given, little in the pantry.
    summaries, attributes = corpus()
    fish = next(s.external_id for s in summaries if attributes[s.external_id].main_protein is MainProtein.FISH)
    others = [s.external_id for s in summaries if attributes[s.external_id].main_protein is MainProtein.CHICKEN][:6]
    history = [cooked(fish, 45, "up"), *(cooked(recipe_id, 10 + i) for i, recipe_id in enumerate(others))]

    items = page(
        summaries, attributes, page_size=20, seed=seed, cooked_history=history, pantry=[pantry("lime", 6)]
    ).items

    assert sum(item.reason.startswith("You liked") for item in items) <= 3
    assert sum(attributes[item.external_id].main_protein is MainProtein.FISH for item in items) <= 6
    for item in items:
        if item.reason == "Something different":
            assert attributes[item.external_id].main_protein is not MainProtein.FISH


def test_repeated_thumbs_up_still_count():
    summaries, attributes = corpus()
    mexican = [s.external_id for s in summaries if attributes[s.external_id].cuisine is Cuisine.MEXICAN]

    def share(likes: int) -> int:
        history = [cooked(recipe_id, 43 + i, "up") for i, recipe_id in enumerate(mexican[:likes])]
        items = page(summaries, attributes, page_size=30, cooked_history=history, pantry=[]).items
        return sum(attributes[item.external_id].cuisine is Cuisine.MEXICAN for item in items)

    assert share(5) > share(1)
