"""The browse feed: which recipes each category holds, in what order, one page at a time.

`discover` is pure: the corpus and the household's request go in, a page comes out. Nothing is remembered
between pages. The same request over the same corpus always gives the same order, so the cursor is only a
position in it, with the time the browse began.

A recipe planning would refuse (dietary decisions, disliked ingredients, a thumbs down, cooked in the last
six weeks) is in no category. Those rules, and the matching of pantry names to ingredients, are planning's own.

"For you" is a blend. Each recipe is scored on several signals of comparable weight and has one leading reason,
its signal furthest above the corpus's average. The feed is laid out so the leading reasons vary, with a
"Something different" card now and then and the household's avoided cuisines after everything else. The other
categories rank on their own, simpler score.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import statistics
from collections import Counter, deque
from dataclasses import dataclass
from datetime import UTC, date, datetime
from enum import StrEnum
from functools import lru_cache
from typing import TYPE_CHECKING

from pydantic import BaseModel, Field

from glean.meal_plan.candidates import item_words, singular_forms, words_mention
from glean.meal_plan.eligibility import CookedMeal, apply_recency_floor, recipe_history
from glean.meal_plan.household import disliked_recipe_ids, loved_in, match_profile, profile_cuisines
from glean.meal_plan.schemas import MAX_COOKED_HISTORY_ITEMS, CompressedPantryItem, CookedHistoryItem, PlanningProfile
from glean.recipes.attributes import Cuisine, DishType, MainProtein, RecipeAttributes
from glean.recipes.schemas import RecipeSearchResult

if TYPE_CHECKING:
    from collections.abc import Collection, Mapping, Sequence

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

# The "for you" signals, each scoring up to its weight. Comparable, so that several good signals beat one extreme one.
_BLEND_EXPIRY = 1.25
_BLEND_STOCK = 1.0
_BLEND_LIKED = 1.0
_BLEND_FAVOURITE = 1.25
_BLEND_LOVED = 1.0
_BLEND_CUISINE = 0.75
_BLEND_FRESH = 0.75
# The time cap bites on a working evening (Monday to Thursday) far more than at the weekend.
_BLEND_TIME_WEEKNIGHT = 1.25
_BLEND_TIME_WEEKEND = 0.5
_BLEND_JITTER = 0.2
# A like halves in weight every six weeks; this much weight is worth half the signal. One like is thin evidence, so it
# nudges the feed and several together steer it.
_LIKE_HALF_LIFE_DAYS = 42
_LIKE_HALF_STRENGTH = 1.5
# A card may lead with "You liked ..." from this strength, which takes more than one like.
_LIKE_LEAD_STRENGTH = 0.42
# A shared protein says less about taste than a shared cuisine.
_PROTEIN_LIKE = 0.8

# Food this close to its date is what a recipe leads with, however many other recipes could say the same.
_URGENT_LEAD_DAYS = 2

# The "for you" layout. Expiring food leads one card in four at most, so any eight cards hold two at most.
_EXPIRY_GAP = 3
# A card is of reasonable quality, and may be taken over the best for variety, when it scores this share of the best.
_REASONABLE_SHARE = 0.45
# ... or is this close to it. Where little is known about a household every score is small, and a share alone would let
# its one signal shut everything else out.
_REASONABLE_GAP = 0.75
# Each recent card with the same reason, cuisine or main protein costs a candidate this much.
_REPEAT_PENALTY = 0.9
_CUISINE_PENALTY = 0.4
_PROTEIN_PENALTY = 0.8
_REASON_WINDOW = 10
_CUISINE_WINDOW = 6
_PROTEIN_WINDOW = 6
# One card in eight is a wildcard, at this position of each eight.
_WILD_EVERY = 8
_WILD_AT = 5
# "Rarely cooked" is once or never, and means nothing before this many cooks are known.
_WILD_MAX_COOKS = 1
_WILD_MIN_HISTORY = 3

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
        default=None,
        description=(
            "The household profile. Disliked ingredients are never offered; `for_you` also reads its favourite meals, "
            "loved ingredients and liked and avoided cuisines"
        ),
    )
    local_date: date | None = Field(
        default=None,
        description="The phone's local calendar date, as a meal-plan request sends it; null means the server's date",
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
    start, now = _position(request.cursor, request.category, now)
    eligible = _eligible(request, summaries, dietary_excluded_ids, now=now)
    matches = _pantry_matches(request.pantry, eligible)
    taste = _taste(request.cooked_history, summaries, attributes, now=now)
    kinds = {summary.external_id: attributes.get(summary.external_id, RecipeAttributes()) for summary in eligible}
    members = {
        category: [s for s in eligible if _belongs(s, category, kinds[s.external_id], matches[s.external_id], taste)]
        for category in Category
    }
    end = start + request.page_size
    if request.category is Category.FOR_YOU:
        blend = _Blend(request, eligible, summaries, attributes, kinds, matches, taste, now=now)
        items = [_item(s, blend.reason(s, lead)) for s, lead in blend.feed(end)[start:]]
    else:
        ranked = sorted(
            members[request.category],
            key=lambda s: (
                -_score(request, s, kinds[s.external_id], matches[s.external_id], taste),
                s.external_id,
            ),
        )
        items = [
            _item(s, _reason(request.category, kinds[s.external_id], matches[s.external_id], taste))
            for s in _spread(ranked, kinds)[start:end]
        ]
    return DiscoverResponse(
        items=items,
        next_cursor=_cursor(request.category, end, now) if end < len(members[request.category]) else None,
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
    return score + _JITTER * _noise(request.seed, summary.external_id)


def _noise(seed: int, recipe_id: str) -> float:
    """A number in [0, 1) fixed by the seed and the recipe."""
    return int.from_bytes(hashlib.sha256(f"{seed}:{recipe_id}".encode()).digest()[:6]) / 2**48


class _Lead(StrEnum):
    """What a "for you" card leads with. The order breaks ties between equally strong signals."""

    EXPIRY = "expiry"
    FAVOURITE = "favourite"
    LOVED = "loved"
    STOCK = "stock"
    LIKED = "liked"
    CUISINE = "cuisine"
    TIME = "time"
    FRESH = "fresh"
    WILD = "wild"
    NONE = "none"


# The reasons that are the same words for every recipe that leads with them.
_FIXED_REASONS = {_Lead.FAVOURITE: "One of your favourites", _Lead.WILD: "Something different"}


@dataclass(frozen=True)
class _Card:
    summary: RecipeSummary
    score: float
    lead: _Lead


class _Blend:
    """The "for you" feed of one request."""

    def __init__(
        self,
        request: DiscoverRequest,
        eligible: Sequence[RecipeSummary],
        summaries: Sequence[RecipeSummary],
        attributes: Mapping[str, RecipeAttributes],
        kinds: Mapping[str, RecipeAttributes],
        matches: Mapping[str, _Match],
        taste: _Taste,
        *,
        now: datetime,
    ) -> None:
        self._request = request
        self._kinds = kinds
        self._matches = matches
        self._taste = taste
        profile = request.profile or PlanningProfile()
        self._profile = profile
        self._matched = match_profile(
            ((s.external_id, s.title, s.ingredient_names) for s in eligible),
            disliked=(),
            favourites=[(meal.text, meal.recipe_id) for meal in profile.favourite_meals],
            loved=profile.loved_ingredients,
            log=False,
        )
        self._liked, self._avoided = profile_cuisines(profile.cuisines_liked, profile.cuisines_avoided)
        cooks = _known_cooks(request.cooked_history, summaries, now=now)
        self._cuisine_likes, self._protein_likes = _like_strengths(cooks, attributes)
        cooked_kinds = [attributes.get(recipe_id, RecipeAttributes()) for recipe_id, _days, _rating in cooks]
        self._cooks = len(cooked_kinds)
        self._cooked_cuisines = Counter(kind.cuisine for kind in cooked_kinds)
        self._cooked_dishes = Counter(kind.dish_type for kind in cooked_kinds)
        weekday = (request.local_date or now.date()).weekday()
        self._time_weight = _BLEND_TIME_WEEKNIGHT if weekday < 4 else _BLEND_TIME_WEEKEND
        self._cards = self._scored(eligible)

    def _signals(self, summary: RecipeSummary) -> tuple[dict[_Lead, float], set[_Lead]]:
        """What each signal adds to the recipe's score, and which of them are facts worth stating."""
        kind = self._kinds[summary.external_id]
        match = self._matches[summary.external_id]
        values: dict[_Lead, float] = {}
        if match.expiring is not None:
            days_left = max(match.expiring.days_left, 0)
            values[_Lead.EXPIRY] = _BLEND_EXPIRY * (0.5 + 0.5 * (USE_UP_DAYS + 1 - days_left) / (USE_UP_DAYS + 1))
        if match.have:
            values[_Lead.STOCK] = _BLEND_STOCK * match.have / match.needed
        if summary.external_id in self._matched.favourite_ids:
            values[_Lead.FAVOURITE] = _BLEND_FAVOURITE
        if summary.external_id in self._matched.loved_ids:
            values[_Lead.LOVED] = _BLEND_LOVED
        if kind.cuisine in self._liked:
            values[_Lead.CUISINE] = _BLEND_CUISINE
        if strength := max(self._cuisine_like(kind), self._protein_like(kind)):
            values[_Lead.LIKED] = _BLEND_LIKED * strength
        if self._active_mins(summary, kind) is not None:
            values[_Lead.TIME] = self._time_weight
        facts = self._facts(values, kind, match)
        if _not_had(kind, self._taste) is not None:
            cuisine_new = kind.cuisine not in _NO_CUISINE and kind.cuisine not in self._taste.recent_cuisines
            protein_new = kind.main_protein not in _NO_PROTEIN and kind.main_protein not in self._taste.recent_proteins
            values[_Lead.FRESH] = _BLEND_FRESH * (0.6 * cuisine_new + 0.4 * protein_new)
            facts.add(_Lead.FRESH)
        return values, facts

    def _facts(self, values: Mapping[_Lead, float], kind: RecipeAttributes, match: _Match) -> set[_Lead]:
        """The signals strong enough to be the reason a card gives, and not only part of its score."""
        facts = set(values)
        if not (match.have >= 2 and match.have * 2 >= match.needed):
            facts.discard(_Lead.STOCK)
        strongest = max(self._cuisine_likes.get(kind.cuisine, 0.0), self._protein_likes.get(kind.main_protein, 0.0))
        if strongest < _LIKE_LEAD_STRENGTH:
            facts.discard(_Lead.LIKED)
        return facts

    def _scored(self, eligible: Sequence[RecipeSummary]) -> list[_Card]:
        """Every eligible recipe with its score and leading reason, best first."""
        signals = [self._signals(summary) for summary in eligible]
        totals: Counter[_Lead] = Counter()
        for values, _facts in signals:
            totals.update(values)
        average = {lead: total / len(eligible) for lead, total in totals.items()}
        cards = [
            _Card(
                summary,
                sum(values.values()) + _BLEND_JITTER * _noise(self._request.seed, summary.external_id),
                self._lead(summary, values, facts, average),
            )
            for summary, (values, facts) in zip(eligible, signals, strict=True)
        ]
        return sorted(cards, key=lambda card: (-card.score, card.summary.external_id))

    def _lead(
        self,
        summary: RecipeSummary,
        values: Mapping[_Lead, float],
        facts: Collection[_Lead],
        average: Mapping[_Lead, float],
    ) -> _Lead:
        """The fact furthest above the corpus's average, unless the recipe uses food that is about to go off."""
        expiring = self._matches[summary.external_id].expiring
        if expiring is not None and expiring.days_left <= _URGENT_LEAD_DAYS and _Lead.FAVOURITE not in facts:
            return _Lead.EXPIRY
        order = list(_Lead)
        return max(facts, key=lambda lead: (values[lead] - average[lead], -order.index(lead)), default=_Lead.NONE)

    def feed(self, length: int) -> list[tuple[RecipeSummary, _Lead]]:
        """The first `length` cards. Each is chosen from those before it alone, so a longer feed extends a shorter."""
        avoided = [card for card in self._cards if self._kinds[card.summary.external_id].cuisine in self._avoided]
        avoided_ids = {card.summary.external_id for card in avoided}
        others = [card for card in self._cards if card.summary.external_id not in avoided_ids]
        urgent = {
            recipe_id
            for recipe_id, match in self._matches.items()
            if match.expiring is not None and match.expiring.days_left <= 1
        }
        layout = _Layout(self._kinds, urgent)
        layout.extend(others, self._wildcards(others), length)
        layout.extend(avoided, [], length)
        return layout.feed

    def _wildcards(self, cards: Sequence[_Card]) -> list[_Card]:
        """The good recipes from a cuisine or dish type the household rarely or never cooks, best first."""
        if not cards or self._cooks < _WILD_MIN_HISTORY:
            return []
        good = statistics.median(card.score for card in cards)
        return [
            _Card(card.summary, card.score, _Lead.WILD)
            for card in cards
            if card.score >= good
            and card.summary.external_id not in self._matched.loved_ids | self._matched.favourite_ids
            and self._rarely_cooked(self._kinds[card.summary.external_id])
        ]

    def _rarely_cooked(self, kind: RecipeAttributes) -> bool:
        liked = kind.cuisine in self._liked or kind.cuisine in self._cuisine_likes
        if liked or kind.main_protein in self._protein_likes:
            return False
        cuisine = kind.cuisine not in _NO_CUISINE and self._cooked_cuisines[kind.cuisine] <= _WILD_MAX_COOKS
        dish = kind.dish_type not in _NO_DISH and self._cooked_dishes[kind.dish_type] <= _WILD_MAX_COOKS
        return cuisine or dish

    def _cuisine_like(self, kind: RecipeAttributes) -> float:
        return self._cuisine_likes.get(kind.cuisine, 0.0)

    def _protein_like(self, kind: RecipeAttributes) -> float:
        return _PROTEIN_LIKE * self._protein_likes.get(kind.main_protein, 0.0)

    def _active_mins(self, summary: RecipeSummary, kind: RecipeAttributes) -> int | None:
        """The recipe's hands-on minutes when it is known to fit the household's cap, else None."""
        cap = self._request.max_active_time_mins
        if cap is None or not kind.fits_time_cap(cap, total_time_mins=summary.total_time_mins):
            return None
        return kind.active_time_mins(summary.total_time_mins)

    def reason(self, summary: RecipeSummary, lead: _Lead) -> str:
        """The leading reason as a fact the household can check."""
        kind = self._kinds[summary.external_id]
        match = self._matches[summary.external_id]
        if lead is _Lead.EXPIRY and (expiring := match.expiring) is not None:
            return f"Uses your {expiring.name}, {_time_left(expiring.days_left)}"
        match lead:
            case _Lead.LOVED:
                loved = loved_in(summary.ingredient_names, self._profile.loved_ingredients)[0]
                return f"Uses {loved.strip().lower()}, which you love"
            case _Lead.STOCK:
                return f"You have {match.have} of {match.needed} ingredients"
            case _Lead.LIKED:
                return self._liked_reason(kind)
            case _Lead.CUISINE:
                return f"A cuisine you like: {_label(kind.cuisine)}"
            case _Lead.TIME:
                return self._time_reason(summary, kind)
            case _Lead.FRESH:
                return f"No {_not_had(kind, self._taste)} in six weeks"
        return _FIXED_REASONS.get(lead, "")

    def _liked_reason(self, kind: RecipeAttributes) -> str:
        """The stronger of the two likes the recipe shares, and when it was last liked."""
        if self._cuisine_like(kind) >= self._protein_like(kind):
            return f"You liked {_label(kind.cuisine)} {_ago(self._taste.liked_cuisines[kind.cuisine])}"
        protein = _label(kind.main_protein).lower()
        return f"You liked {protein} {_ago(self._taste.liked_proteins[kind.main_protein])}"

    def _time_reason(self, summary: RecipeSummary, kind: RecipeAttributes) -> str:
        total, cap = summary.total_time_mins, self._request.max_active_time_mins
        if total is not None and cap is not None and total <= cap:
            return f"Ready in {total} minutes"
        return f"Only {self._active_mins(summary, kind)} minutes hands-on"


type _Queues = dict[tuple[_Lead, Cuisine, MainProtein], deque[_Card]]


class _Layout:
    """Cards in feed order: unlike neighbours, reasons that vary, expiring food spaced out, a wildcard at intervals."""

    def __init__(self, kinds: Mapping[str, RecipeAttributes], urgent_ids: Collection[str]) -> None:
        self._kinds = kinds
        self._urgent_ids = urgent_ids
        self._used: set[str] = set()
        self.feed: list[tuple[RecipeSummary, _Lead]] = []

    def extend(self, cards: Sequence[_Card], wildcards: Sequence[_Card], length: int) -> None:
        """Add `cards`, best first, until the feed holds `length` or they run out."""
        # One queue for each reason, cuisine and protein, so that the best of every combination can be chosen from.
        queues: _Queues = {}
        for card in cards:
            kind = self._kinds[card.summary.external_id]
            queues.setdefault((card.lead, kind.cuisine, kind.main_protein), deque()).append(card)
        wild = deque(wildcards)
        left = len(cards)
        while left and len(self.feed) < length:
            card = self._urgent(queues) or self._wildcard(wild) or self._next(queues)
            self._used.add(card.summary.external_id)
            self.feed.append((card.summary, card.lead))
            left -= 1

    def _head(self, queue: deque[_Card], *, unlike: bool) -> _Card | None:
        """The best card of the queue not yet in the feed, and with `unlike` not like the card before."""
        while queue and queue[0].summary.external_id in self._used:
            queue.popleft()
        before = self._kinds[self.feed[-1][0].external_id] if unlike and self.feed else None
        for card in queue:
            if card.summary.external_id in self._used:
                continue
            if before is None or not _alike(before, self._kinds[card.summary.external_id]):
                return card
        return None

    def _urgent(self, queues: _Queues) -> _Card | None:
        """The first slot goes to food that goes off within a day, when a card leads with it."""
        if self.feed:
            return None
        urgent = (
            card
            for (lead, _cuisine, _protein), queue in queues.items()
            if lead is _Lead.EXPIRY
            for card in queue
            if card.summary.external_id in self._urgent_ids
        )
        return max(urgent, key=lambda card: card.score, default=None)

    def _wildcard(self, wild: deque[_Card]) -> _Card | None:
        if len(self.feed) % _WILD_EVERY != _WILD_AT:
            return None
        return self._head(wild, unlike=True)

    def _next(self, queues: _Queues) -> _Card:
        recent = [lead for _summary, lead in self.feed[-_REASON_WINDOW:]]
        expiry_waits = _Lead.EXPIRY in recent[-_EXPIRY_GAP:]
        # Give up the expiry spacing before the rule on similar dishes, and both only when nothing else is left.
        for unlike, spaced in ((True, True), (True, False), (False, True), (False, False)):
            heads = [
                card
                for (lead, _cuisine, _protein), queue in queues.items()
                if not (spaced and expiry_waits and lead is _Lead.EXPIRY)
                if (card := self._head(queue, unlike=unlike)) is not None
            ]
            if heads:
                break
        best = max(card.score for card in heads)
        reasonable = min(best * _REASONABLE_SHARE, best - _REASONABLE_GAP)
        before = recent[-1] if recent else None
        varied = [
            card for card in heads if (card.lead is not before or card.lead is _Lead.NONE) and card.score >= reasonable
        ]
        repeats = Counter(recent)
        cuisines = Counter(self._kinds[summary.external_id].cuisine for summary, _lead in self.feed[-_CUISINE_WINDOW:])
        proteins = Counter(
            self._kinds[summary.external_id].main_protein for summary, _lead in self.feed[-_PROTEIN_WINDOW:]
        )

        def worth(card: _Card) -> float:
            kind = self._kinds[card.summary.external_id]
            same_cuisine = 0 if kind.cuisine in _NO_CUISINE else cuisines[kind.cuisine]
            same_protein = 0 if kind.main_protein in _NO_PROTEIN else proteins[kind.main_protein]
            return (
                card.score
                - _REPEAT_PENALTY * repeats[card.lead]
                - _CUISINE_PENALTY * same_cuisine
                - _PROTEIN_PENALTY * same_protein
            )

        return max(varied or heads, key=worth)


def _known_cooks(
    rows: Sequence[CookedHistoryItem], summaries: Sequence[RecipeSummary], *, now: datetime
) -> list[tuple[str, float, str | None]]:
    """Each cook of a corpus recipe, as (recipe id, days ago, rating), matched by id or else by title."""
    ids = {s.external_id for s in summaries}
    by_title = {" ".join(s.title.split()).casefold(): s.external_id for s in summaries}
    cooks = []
    for row in rows:
        recipe_id = row.recipe_id or by_title.get(" ".join(row.title.split()).casefold())
        if recipe_id in ids:
            cooks.append((recipe_id, max((now - row.cooked_at).total_seconds() / 86_400, 0.0), row.rating))
    return cooks


def _like_strengths(
    cooks: Sequence[tuple[str, float, str | None]], attributes: Mapping[str, RecipeAttributes]
) -> tuple[dict[Cuisine, float], dict[MainProtein, float]]:
    """How strongly each cuisine and protein is liked, from 0 towards 1: recent and repeated thumbs up count more."""
    # Oldest first, so the newest rating of a recipe is the one kept.
    latest = {
        recipe_id: rating for recipe_id, _days, rating in sorted(cooks, key=lambda cook: -cook[1]) if rating is not None
    }
    cuisines: Counter[Cuisine] = Counter()
    proteins: Counter[MainProtein] = Counter()
    for recipe_id, days, rating in cooks:
        if rating != "up" or latest[recipe_id] != "up":
            continue
        kind = attributes.get(recipe_id, RecipeAttributes())
        weight = 0.5 ** (days / _LIKE_HALF_LIFE_DAYS)
        if kind.cuisine not in _NO_CUISINE:
            cuisines[kind.cuisine] += weight
        if kind.main_protein not in _NO_PROTEIN:
            proteins[kind.main_protein] += weight
    return (
        {cuisine: total / (total + _LIKE_HALF_STRENGTH) for cuisine, total in cuisines.items()},
        {protein: total / (total + _LIKE_HALF_STRENGTH) for protein, total in proteins.items()},
    )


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


def _cursor(category: Category, offset: int, now: datetime) -> str:
    """Where the next page starts, and the time its order is worked out for."""
    return base64.urlsafe_b64encode(f"{category.value}:{offset}:{_millis(now)}".encode()).decode()


def _position(cursor: str | None, category: Category, now: datetime) -> tuple[int, datetime]:
    """The offset of the page, and the time the browse began: how recent a cook or a like is moves the order, so every
    page has to be ordered by the first one's clock or recipes would repeat and be skipped."""
    if cursor is None:
        return 0, _at(_millis(now))
    try:
        parts = base64.b64decode(cursor.encode("ascii"), altchars=b"-_", validate=True).decode().split(":")
    except (binascii.Error, UnicodeError) as exc:
        raise InvalidCursor("unreadable cursor") from exc
    numbers = parts[1:]
    if (
        parts[0] != category.value
        or len(numbers) != 2
        or not all(number.isascii() and number.isdigit() for number in numbers)
        or len(numbers[0]) > 9
        or len(numbers[1]) > 13
    ):
        raise InvalidCursor("cursor does not belong to this category")
    return int(numbers[0]), _at(int(numbers[1]))


def _millis(moment: datetime) -> int:
    return int(moment.timestamp() * 1000)


def _at(millis: int) -> datetime:
    return datetime.fromtimestamp(millis / 1000, UTC)
