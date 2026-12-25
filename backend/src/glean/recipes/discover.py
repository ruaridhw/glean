"""The browse feed: which recipes each category holds, in what order, one page at a time.

`discover` is pure: the corpus and the household's request go in, a page comes out. Nothing is remembered
between pages. The same request over the same corpus always gives the same order, so the cursor is only a
position in it.

A recipe planning would refuse (dietary decisions, disliked ingredients, a thumbs down, cooked in the last
six weeks) is in no category. Those rules, and the matching of pantry names to ingredients, are planning's own.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
from dataclasses import dataclass
from enum import StrEnum
from functools import lru_cache
from typing import TYPE_CHECKING

from pydantic import BaseModel, Field

from glean.meal_plan.candidates import item_words, singular_forms, words_mention
from glean.meal_plan.eligibility import CookedMeal, apply_recency_floor, recipe_history
from glean.meal_plan.household import disliked_recipe_ids
from glean.meal_plan.schemas import MAX_COOKED_HISTORY_ITEMS, CompressedPantryItem, CookedHistoryItem, PlanningProfile
from glean.recipes.attributes import Cuisine, DishType, MainProtein, RecipeAttributes
from glean.recipes.schemas import RecipeSearchResult

if TYPE_CHECKING:
    from collections.abc import Collection, Mapping, Sequence
    from datetime import datetime

    from glean.recipes.search_index import RecipeSummary

DEFAULT_PAGE_SIZE = 20
MAX_PAGE_SIZE = 50
QUICK_MINS = 25
# "Use up what you have" reaches a week ahead: planning's three days would leave the feed nearly empty.
USE_UP_DAYS = 7
NOT_HAD_DAYS = 42

# The `for_you` weights, heaviest first. Expiring food scores between 0.56 and 1 of its weight, so even a
# week-away item outweighs a fully stocked recipe.
_EXPIRY_WEIGHT = 8.0
_PANTRY_WEIGHT = 4.0
_LIKED_WEIGHT = 2.0
_TIME_WEIGHT = 1.0
# Large enough to reshuffle near-equal recipes between seeds, too small to lift one term over another.
_JITTER = 0.5

# What a kitchen is assumed to hold: the app's seeded staples and their common spellings. They are left out of
# "how much of this recipe do you have", which they would otherwise flatter.
_STAPLES = (
    "salt", "sea salt", "black pepper", "ground black pepper", "water",
    "olive oil", "extra virgin olive oil", "vegetable oil", "oil",
    "garlic", "garlic clove", "onion", "butter", "unsalted butter", "egg",
    "plain flour", "flour", "sugar", "caster sugar", "tomato paste", "tomato puree",
)  # fmt: skip

# Values that say nothing about two recipes being alike.
_NO_CUISINE = frozenset({Cuisine.UNSURE, Cuisine.OTHER})
_NO_PROTEIN = frozenset({MainProtein.UNSURE, MainProtein.NONE, MainProtein.MIXED})
_NO_DISH = frozenset({DishType.UNSURE, DishType.OTHER})


class Category(StrEnum):
    """One feed the household can swipe to, in the order the app shows them."""

    FOR_YOU = "for_you"
    USE_UP = "use_up"
    QUICK = "quick"
    BECAUSE_YOU_LIKED = "because_you_liked"
    NOT_HAD_LATELY = "not_had_lately"


_TITLES = {
    Category.FOR_YOU: "For you",
    Category.USE_UP: "Use up what you have",
    Category.QUICK: f"Ready in {QUICK_MINS} minutes",
    Category.NOT_HAD_LATELY: "Not had in a while",
}


class InvalidCursor(ValueError):
    """The cursor is not one this category handed out."""


class DiscoverRequest(BaseModel):
    """One page of one category. The phone holds the pantry and the history, so every page carries them."""

    category: Category = Field(default=Category.FOR_YOU, description="The feed to page through")
    cursor: str | None = Field(
        default=None, description="`next_cursor` of the page before, for the same category; null for the first page"
    )
    page_size: int = Field(default=DEFAULT_PAGE_SIZE, ge=1, le=MAX_PAGE_SIZE, description="Most recipes to return")
    seed: int = Field(
        description="Breaks ties and jitters the order. Keep it for every page of one browse; change it for a new order"
    )
    pantry: list[CompressedPantryItem] = Field(description="The pantry as a meal-plan request sends it")
    cooked_history: list[CookedHistoryItem] = Field(
        default_factory=list,
        max_length=MAX_COOKED_HISTORY_ITEMS,
        description="Cooked meals and their ratings, as a meal-plan request sends them",
    )
    dietary_flags: list[str] = Field(description="Dietary needs no recipe in any category may break")
    max_active_time_mins: int | None = Field(
        default=None, ge=1, le=480, description="The household's time cap; recipes within it rank higher"
    )
    profile: PlanningProfile | None = Field(
        default=None, description="The household profile; its disliked ingredients are never offered"
    )


class DiscoverItem(RecipeSearchResult):
    """One card of the feed."""

    reason: str = Field(default="", description="A fact about why this recipe suits the household; empty when none")


class DiscoverCategory(BaseModel):
    """A category that currently holds at least one recipe."""

    id: Category = Field(description="Send as `category` to page through it")
    title: str = Field(description="The heading to show")


class DiscoverResponse(BaseModel):
    """A page of one category, and the categories there are to swipe between."""

    items: list[DiscoverItem] = Field(description="Recipes in feed order")
    next_cursor: str | None = Field(description="Send back for the next page; null when this is the last")
    categories: list[DiscoverCategory] = Field(description="Every non-empty category, in display order")


@dataclass(frozen=True)
class _Expiring:
    name: str
    days_left: int


@dataclass(frozen=True)
class _Match:
    """What the pantry says about one recipe."""

    # The soonest-to-go-off item it uses, among those going off within `USE_UP_DAYS`.
    expiring: _Expiring | None
    have: int
    needed: int


@dataclass(frozen=True)
class _Taste:
    """What the history says: when each cuisine and protein was last liked, and what was cooked lately."""

    liked_cuisines: Mapping[Cuisine, float]
    liked_proteins: Mapping[MainProtein, float]
    recent_cuisines: frozenset[Cuisine]
    recent_proteins: frozenset[MainProtein]
    has_cooked: bool
    # The recipe of the latest thumbs up, None without one.
    latest_liked: RecipeSummary | None
    latest_liked_kind: RecipeAttributes


def discover(
    request: DiscoverRequest,
    *,
    summaries: Sequence[RecipeSummary],
    attributes: Mapping[str, RecipeAttributes],
    dietary_excluded_ids: Collection[str],
    now: datetime,
) -> DiscoverResponse:
    """The page of `request.category` at `request.cursor`. Raises `InvalidCursor` for a cursor it never issued."""
    start = _offset(request.cursor, request.category)
    eligible = _eligible(request, summaries, dietary_excluded_ids, now=now)
    matches = _pantry_matches(request.pantry, eligible)
    taste = _taste(request.cooked_history, summaries, attributes, now=now)
    kinds = {summary.external_id: attributes.get(summary.external_id, RecipeAttributes()) for summary in eligible}
    members = {
        category: [s for s in eligible if _belongs(s, category, kinds[s.external_id], matches[s.external_id], taste)]
        for category in Category
    }
    ranked = sorted(
        members[request.category],
        key=lambda s: (
            -_score(request, s, kinds[s.external_id], matches[s.external_id], taste),
            s.external_id,
        ),
    )
    feed = _spread(ranked, kinds)
    end = start + request.page_size
    return DiscoverResponse(
        items=[
            _item(s, _reason(request.category, kinds[s.external_id], matches[s.external_id], taste))
            for s in feed[start:end]
        ],
        next_cursor=_cursor(request.category, end) if end < len(feed) else None,
        categories=[
            DiscoverCategory(id=category, title=_title(category, taste)) for category in Category if members[category]
        ],
    )


def _eligible(
    request: DiscoverRequest,
    summaries: Sequence[RecipeSummary],
    dietary_excluded_ids: Collection[str],
    *,
    now: datetime,
) -> list[RecipeSummary]:
    disliked = disliked_recipe_ids(
        ((s.external_id, s.ingredient_names) for s in summaries),
        () if request.profile is None else request.profile.disliked_ingredients,
        log=False,
    )
    allowed = {
        s.external_id: s
        for s in summaries
        if s.external_id not in dietary_excluded_ids and s.external_id not in disliked
    }
    # No slots to fill, so the six-week floor never relaxes: a recent repeat is simply not shown.
    floor = apply_recency_floor(
        allowed,
        titles={recipe_id: s.title for recipe_id, s in allowed.items()},
        cooked=_cooked_meals(request.cooked_history),
        now=now,
        slots=0,
    )
    return [allowed[recipe_id] for recipe_id in floor.fresh]


def _cooked_meals(rows: Sequence[CookedHistoryItem]) -> list[CookedMeal]:
    return [CookedMeal(recipe_id=r.recipe_id, title=r.title, cooked_at=r.cooked_at, rating=r.rating) for r in rows]


# Ingredient names repeat across the corpus and across pages, so each is split once per process.
_words = lru_cache(maxsize=16_384)(item_words)


def _pantry_matches(pantry: Sequence[CompressedPantryItem], recipes: Sequence[RecipeSummary]) -> dict[str, _Match]:
    """`mentions_item` for every ingredient against every pantry item, without comparing every pair."""
    wanted = [item_words(item.name) for item in pantry]
    by_first_word: dict[str, list[int]] = {}
    for index, words in enumerate(wanted):
        for form in words[0] if words else ():
            by_first_word.setdefault(form, []).append(index)

    def items_named(name: str) -> frozenset[int]:
        words = _words(name)
        candidates = {index for forms in words for form in forms for index in by_first_word.get(form, ())}
        return frozenset(index for index in candidates if words_mention(words, wanted[index]))

    named: dict[str, frozenset[int]] = {}
    matches = {}
    for summary in recipes:
        used: set[int] = set()
        have = needed = 0
        for name in summary.ingredient_names:
            if name not in named:
                named[name] = items_named(name)
            used |= named[name]
            if not _is_staple(name):
                needed += 1
                have += bool(named[name])
        expiring = [
            _Expiring(pantry[index].name, days)
            for index in sorted(used)
            if (days := pantry[index].expires_in_days) is not None and days <= USE_UP_DAYS
        ]
        matches[summary.external_id] = _Match(
            expiring=min(expiring, key=lambda item: item.days_left, default=None), have=have, needed=needed
        )
    return matches


@lru_cache(maxsize=16_384)
def _is_staple(name: str) -> bool:
    """Whether the whole ingredient is a staple: "butter" is, "butter beans" is not."""
    words = name.casefold().split()
    return any(
        len(words) == len(staple)
        and all(singular_forms(word) & forms for word, forms in zip(words, staple, strict=True))
        for staple in _STAPLE_WORDS
    )


_STAPLE_WORDS = tuple(tuple(singular_forms(word) for word in staple.split()) for staple in _STAPLES)


def _taste(
    rows: Sequence[CookedHistoryItem],
    summaries: Sequence[RecipeSummary],
    attributes: Mapping[str, RecipeAttributes],
    *,
    now: datetime,
) -> _Taste:
    by_id = {s.external_id: s for s in summaries}
    titles = {recipe_id: s.title for recipe_id, s in by_id.items()}
    cooked = _cooked_meals(rows)
    history = recipe_history(by_id, titles=titles, cooked=cooked, now=now)
    liked_cooks = recipe_history(by_id, titles=titles, cooked=[m for m in cooked if m.rating == "up"], now=now)
    # Days since each still-liked recipe was last cooked with a thumbs up, newest first.
    liked = sorted(
        (days, recipe_id)
        for recipe_id, days in liked_cooks.days_since_cooked.items()
        if history.latest_rating.get(recipe_id) == "up"
    )
    liked_cuisines: dict[Cuisine, float] = {}
    liked_proteins: dict[MainProtein, float] = {}
    for days, recipe_id in liked:
        kind = attributes.get(recipe_id, RecipeAttributes())
        if kind.cuisine not in _NO_CUISINE:
            liked_cuisines.setdefault(kind.cuisine, days)
        if kind.main_protein not in _NO_PROTEIN:
            liked_proteins.setdefault(kind.main_protein, days)
    recent = [
        attributes.get(recipe_id, RecipeAttributes())
        for recipe_id, days in history.days_since_cooked.items()
        if days <= NOT_HAD_DAYS
    ]
    return _Taste(
        liked_cuisines=liked_cuisines,
        liked_proteins=liked_proteins,
        recent_cuisines=frozenset(kind.cuisine for kind in recent),
        recent_proteins=frozenset(kind.main_protein for kind in recent),
        has_cooked=bool(rows),
        latest_liked=by_id[liked[0][1]] if liked else None,
        latest_liked_kind=attributes.get(liked[0][1], RecipeAttributes()) if liked else RecipeAttributes(),
    )


def _belongs(summary: RecipeSummary, category: Category, kind: RecipeAttributes, match: _Match, taste: _Taste) -> bool:
    match category:
        case Category.FOR_YOU:
            return True
        case Category.USE_UP:
            return match.expiring is not None
        case Category.QUICK:
            return summary.total_time_mins is not None and summary.total_time_mins <= QUICK_MINS
        case Category.BECAUSE_YOU_LIKED:
            return _like_latest(summary, kind, taste)
        case Category.NOT_HAD_LATELY:
            return _not_had(kind, taste) is not None


def _like_latest(summary: RecipeSummary, kind: RecipeAttributes, taste: _Taste) -> bool:
    """Whether the recipe shares a cuisine or protein with the latest thumbs up, and is not that recipe."""
    liked = taste.latest_liked
    if liked is None or summary.external_id == liked.external_id:
        return False
    theirs = taste.latest_liked_kind
    return (kind.cuisine not in _NO_CUISINE and kind.cuisine == theirs.cuisine) or (
        kind.main_protein not in _NO_PROTEIN and kind.main_protein == theirs.main_protein
    )


def _not_had(kind: RecipeAttributes, taste: _Taste) -> str | None:
    """The cuisine or protein of this recipe the household has not cooked in six weeks, or None.

    A household that has cooked nothing at all has no "in a while", so the category stays empty for it.
    """
    if not taste.has_cooked:
        return None
    if kind.cuisine not in _NO_CUISINE and kind.cuisine not in taste.recent_cuisines:
        return _label(kind.cuisine)
    if kind.main_protein not in _NO_PROTEIN and kind.main_protein not in taste.recent_proteins:
        return _label(kind.main_protein).lower()
    return None


def _score(
    request: DiscoverRequest, summary: RecipeSummary, kind: RecipeAttributes, match: _Match, taste: _Taste
) -> float:
    score = 0.0
    if match.expiring is not None:
        days_left = max(match.expiring.days_left, 0)
        score += _EXPIRY_WEIGHT * (0.5 + 0.5 * (USE_UP_DAYS + 1 - days_left) / (USE_UP_DAYS + 1))
    if match.needed:
        score += _PANTRY_WEIGHT * match.have / match.needed
    if kind.cuisine in taste.liked_cuisines or kind.main_protein in taste.liked_proteins:
        score += _LIKED_WEIGHT
    cap = request.max_active_time_mins
    # A recipe of unknown length passes the cap but has not been shown to fit it.
    if (
        cap is not None
        and kind.active_time_mins(summary.total_time_mins) is not None
        and kind.fits_time_cap(cap, total_time_mins=summary.total_time_mins)
    ):
        score += _TIME_WEIGHT
    digest = hashlib.sha256(f"{request.seed}:{summary.external_id}".encode()).digest()
    return score + _JITTER * int.from_bytes(digest[:6]) / 2**48


def _spread(ranked: Sequence[RecipeSummary], kinds: Mapping[str, RecipeAttributes]) -> list[RecipeSummary]:
    """`ranked`, taking at each step the best recipe unlike the one before, or the best left when none is."""
    remaining = list(ranked)
    feed: list[RecipeSummary] = []
    while remaining:
        position = 0
        if feed:
            before = kinds[feed[-1].external_id]
            position = next(
                (i for i, s in enumerate(remaining) if not _alike(before, kinds[s.external_id])),
                0,
            )
        feed.append(remaining.pop(position))
    return feed


def _alike(a: RecipeAttributes, b: RecipeAttributes) -> bool:
    same_dish = a.dish_type == b.dish_type and a.dish_type not in _NO_DISH
    same_meal = (
        a.cuisine == b.cuisine
        and a.cuisine not in _NO_CUISINE
        and a.main_protein == b.main_protein
        and a.main_protein not in _NO_PROTEIN
    )
    return same_dish or same_meal


def _reason(category: Category, kind: RecipeAttributes, match: _Match, taste: _Taste) -> str:
    """The most useful true thing to say, led by what put the recipe in this category."""
    if category is Category.NOT_HAD_LATELY:
        return f"No {_not_had(kind, taste)} in six weeks"
    if match.expiring is not None:
        return f"Uses your {match.expiring.name}, {_time_left(match.expiring.days_left)}"
    if match.have >= 2 and match.have * 2 >= match.needed:
        return f"You have {match.have} of {match.needed} ingredients"
    if kind.cuisine in taste.liked_cuisines:
        return f"You liked {_label(kind.cuisine)} {_ago(taste.liked_cuisines[kind.cuisine])}"
    if kind.main_protein in taste.liked_proteins:
        return f"You liked {_label(kind.main_protein).lower()} {_ago(taste.liked_proteins[kind.main_protein])}"
    return ""


def _time_left(days: int) -> str:
    if days < 0:
        return "past its date"
    if days == 0:
        return "use it today"
    return f"{days} day{'' if days == 1 else 's'} left"


def _ago(days: float) -> str:
    weeks = int(days // 7)
    return "recently" if weeks < 2 else f"{weeks} weeks ago"


def _label(value: Cuisine | MainProtein) -> str:
    """ "Middle Eastern" for a cuisine, "beans and pulses" for a protein."""
    words = value.value.replace("_", " ")
    return words.title() if isinstance(value, Cuisine) else words


def _title(category: Category, taste: _Taste) -> str:
    if category is Category.BECAUSE_YOU_LIKED and taste.latest_liked is not None:
        return f"Because you liked {taste.latest_liked.title}"
    return _TITLES[category]


def _item(summary: RecipeSummary, reason: str) -> DiscoverItem:
    return DiscoverItem(
        external_id=summary.external_id,
        title=summary.title,
        cuisine=summary.cuisine,
        difficulty=summary.difficulty,
        total_time_mins=summary.total_time_mins,
        dietary_flags=summary.dietary_flags,
        reason=reason,
    )


def _cursor(category: Category, offset: int) -> str:
    return base64.urlsafe_b64encode(f"{category.value}:{offset}".encode()).decode()


def _offset(cursor: str | None, category: Category) -> int:
    if cursor is None:
        return 0
    try:
        name, _, offset = (
            base64.b64decode(cursor.encode("ascii"), altchars=b"-_", validate=True).decode().partition(":")
        )
    except (binascii.Error, UnicodeError) as exc:
        raise InvalidCursor("unreadable cursor") from exc
    if name != category.value or not (offset.isascii() and offset.isdigit()) or len(offset) > 9:
        raise InvalidCursor("cursor does not belong to this category")
    return int(offset)
