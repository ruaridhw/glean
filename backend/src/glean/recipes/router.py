from datetime import UTC, datetime
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query

from glean.config import Settings, get_settings
from glean.dependencies import get_llm_router, verify_cognito_token
from glean.llm import LLMRouter
from glean.rate_limit import enforce_ai_rate_limit
from glean.recipes import service
from glean.recipes.discover import DiscoverRequest, DiscoverResponse, InvalidCursor
from glean.recipes.schemas import (
    HouseholdSearchRequest,
    HouseholdSearchResponse,
    ImportUrlRequest,
    RecipeOut,
    RecipeSearchResponse,
)

router = APIRouter(prefix="/recipes", tags=["recipes"], dependencies=[Depends(verify_cognito_token)])


@router.get("/search", response_model=RecipeSearchResponse)
def search_recipes(
    q: str = Query(None),
    cuisine: str = Query(None),
    dietary: str = Query(None),
    page: int = Query(1),
    per_page: int = Query(20),
    settings: Settings = Depends(get_settings),  # noqa: B008
) -> RecipeSearchResponse:
    return service.search_recipes(
        recipe_api_base_url=settings.recipe_api_base_url,
        recipe_api_key=settings.recipe_api_key,
        q=q,
        cuisine=cuisine,
        dietary=dietary,
        page=page,
        per_page=per_page,
    )


@router.post("/search", response_model=HouseholdSearchResponse)
def search_for_household(
    request: HouseholdSearchRequest,
    settings: Annotated[Settings, Depends(get_settings)],
) -> HouseholdSearchResponse:
    return service.search_for_household(
        request, recipe_api_base_url=settings.recipe_api_base_url, recipe_api_key=settings.recipe_api_key
    )


@router.post("/discover", response_model=DiscoverResponse)
def discover_recipes(request: DiscoverRequest) -> DiscoverResponse:
    try:
        return service.discover_recipes(request, now=datetime.now(UTC))
    except InvalidCursor as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc


@router.get("/{recipe_id}", response_model=RecipeOut)
def get_recipe(
    recipe_id: str,
    settings: Settings = Depends(get_settings),  # noqa: B008
) -> RecipeOut:
    return service.get_recipe(
        recipe_id,
        recipe_api_base_url=settings.recipe_api_base_url,
        recipe_api_key=settings.recipe_api_key,
    )


@router.post("/import-url", response_model=RecipeOut, dependencies=[Depends(enforce_ai_rate_limit)])
def import_recipe_from_url(
    request: ImportUrlRequest,
    llm_router: Annotated[LLMRouter, Depends(get_llm_router)],
) -> RecipeOut:
    try:
        return service.import_recipe_from_url(request, llm_router=llm_router)
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
