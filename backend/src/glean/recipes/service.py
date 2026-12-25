from __future__ import annotations

from typing import TYPE_CHECKING

from glean.meal_plan.candidates import dietary_excluded_ids, recipe_attributes
from glean.meal_plan.household import disliked_recipe_ids, profile_cuisines
from glean.observability import logger
from glean.recipe_api.client import RecipeApiClient, _iso_to_mins
from glean.recipes import providers as recipe_providers
from glean.recipes.corpus import RecipeCorpusStore
from glean.recipes.discover import DiscoverRequest, DiscoverResponse, discover
from glean.recipes.dynamo_corpus import RecipeTooLargeError
from glean.recipes.schemas import (
    HouseholdSearchRequest,
    HouseholdSearchResponse,
    ImportUrlRequest,
    RecipeOut,
    RecipeSearchResponse,
    RecipeSearchResult,
)
from glean.recipes.stored import RecipeImportError, stored_from_recipe_api, stored_to_recipe_out

# `stored_from_recipe_api` is the one recipe-api adapter and the one place the
# "recipeapi:{id}" id convention is defined. Corpus/import ids never carry this
# prefix, but recipe-api.com itself knows nothing about it, so any id we hand
# back to the upstream client must have it stripped first.
_RECIPE_API_ID_PREFIX = "recipeapi:"
_EVERY_RECIPE = 1_000_000

if TYPE_CHECKING:
    from datetime import datetime

    from pydantic import SecretStr

    from glean.llm import LLMRouter
    from glean.recipes.search_index import RecipeSummary


def search_recipes(
    *,
    recipe_api_base_url: str,
    recipe_api_key: SecretStr,
    q: str | None = None,
    cuisine: str | None = None,
    dietary: str | None = None,
    page: int = 1,
    per_page: int = 20,
) -> RecipeSearchResponse:
    corpus_results, corpus_total = RecipeCorpusStore().search(
        q=q,
        cuisine=cuisine,
        dietary=dietary,
        page=page,
        per_page=per_page,
    )
    if corpus_total > 0:
        return RecipeSearchResponse(
            results=[_result(summary) for summary in corpus_results],
            total=corpus_total,
        )

    client = RecipeApiClient(base_url=recipe_api_base_url, api_key=recipe_api_key.get_secret_value())
    api_response = client.search(q=q, cuisine=cuisine, dietary=dietary, page=page, per_page=per_page)
    results = [
        RecipeSearchResult(
            external_id=r.id,
            title=r.name,
            cuisine=r.cuisine,
            difficulty=r.difficulty,
            total_time_mins=_iso_to_mins(r.meta.total_time),
            dietary_flags=r.dietary.flags,
        )
        for r in api_response.data
    ]
    return RecipeSearchResponse(results=results, total=api_response.meta.total)


def search_for_household(
    request: HouseholdSearchRequest, *, recipe_api_base_url: str, recipe_api_key: SecretStr
) -> HouseholdSearchResponse:
    """The matches that break none of the household's dietary needs, dislikes or avoided cuisines."""
    corpus = RecipeCorpusStore()
    matches, _ = corpus.search(q=request.q, per_page=_EVERY_RECIPE)
    dislikes = request.profile.disliked_ingredients if request.profile else []
    avoided_cuisines = request.profile.cuisines_avoided if request.profile else []
    if not matches:
        if request.dietary_flags or dislikes or avoided_cuisines:
            # The outside service's recipes have no dietary decisions and list no ingredients: none can be checked.
            return HouseholdSearchResponse(results=[], total=0)
        found = search_recipes(
            recipe_api_base_url=recipe_api_base_url,
            recipe_api_key=recipe_api_key,
            q=request.q,
            page=request.page,
            per_page=request.per_page,
        )
        return HouseholdSearchResponse(results=found.results, total=found.total)

    unfit = dietary_excluded_ids(corpus, matches, request.dietary_flags) | disliked_recipe_ids(
        ((summary.external_id, summary.ingredient_names) for summary in matches), dislikes, log=False
    )
    _, avoided = profile_cuisines([], avoided_cuisines)
    if avoided:
        attributes = recipe_attributes(corpus, matches)
        unfit |= {recipe_id for recipe_id, kinds in attributes.items() if kinds.cuisine in avoided}
    fitting = [summary for summary in matches if summary.external_id not in unfit]
    start = (request.page - 1) * request.per_page
    return HouseholdSearchResponse(
        results=[_result(summary) for summary in fitting[start : start + request.per_page]],
        total=len(fitting),
        hidden=len(matches) - len(fitting),
    )


def _result(summary: RecipeSummary) -> RecipeSearchResult:
    return RecipeSearchResult(
        external_id=summary.external_id,
        title=summary.title,
        cuisine=summary.cuisine,
        difficulty=summary.difficulty,
        total_time_mins=summary.total_time_mins,
        dietary_flags=summary.dietary_flags,
    )


def discover_recipes(request: DiscoverRequest, *, now: datetime) -> DiscoverResponse:
    """One page of the browse feed, from the corpus's cached summaries and stored answers only."""
    corpus = RecipeCorpusStore()
    summaries, _ = corpus.search(per_page=_EVERY_RECIPE)
    return discover(
        request,
        summaries=summaries,
        attributes=recipe_attributes(corpus, summaries),
        dietary_excluded_ids=dietary_excluded_ids(corpus, summaries, request.dietary_flags),
        now=now,
    )


def get_recipe(recipe_id: str, *, recipe_api_base_url: str, recipe_api_key: SecretStr) -> RecipeOut:
    corpus_store = RecipeCorpusStore()
    corpus_recipe = corpus_store.get(recipe_id)
    if corpus_recipe is not None:
        return stored_to_recipe_out(corpus_recipe)

    upstream_id = recipe_id.removeprefix(_RECIPE_API_ID_PREFIX)
    client = RecipeApiClient(base_url=recipe_api_base_url, api_key=recipe_api_key.get_secret_value())
    api_recipe = client.get_recipe(upstream_id)
    return stored_to_recipe_out(stored_from_recipe_api(api_recipe))


def import_recipe_from_url(request: ImportUrlRequest, *, llm_router: LLMRouter) -> RecipeOut:
    try:
        recipe_providers.validate_public_https_url(request.url)
    except RecipeImportError as exc:
        raise ValueError(exc.message) from exc

    corpus_store = RecipeCorpusStore()
    if corpus_recipe := corpus_store.get_by_source_url(request.url):
        # The recipe is already stored, so a retried import costs no parse — but its summary/projection may be
        # missing because an earlier publish failed, so this is also the repair point.
        corpus_store.publish(corpus_recipe)
        return stored_to_recipe_out(corpus_recipe)

    try:
        if request.rendered_html is not None:
            result = recipe_providers.import_html_to_canonical(
                request.url,
                request.rendered_html,
                llm_router=llm_router,
                fetched_url=request.fetched_url,
            )
        else:
            result = recipe_providers.import_url_to_canonical(request.url, llm_router=llm_router)
    except RecipeImportError as exc:
        raise ValueError(exc.message) from exc

    if result.recipe is None:
        raise ValueError(result.failure_category or "Recipe import failed")

    logger.info(
        "recipe import completed",
        extra={
            "url": request.url,
            "parser": result.parser,
        },
    )
    try:
        corpus_store.save(result.recipe)
    except RecipeTooLargeError as exc:
        # A permanent input rejection: the app should say the recipe is too big, not retry a 500.
        raise ValueError(f"Recipe is too large to save: {exc}") from exc
    return stored_to_recipe_out(result.recipe)
