"""Public recipe API schemas.

These `*Out` models are response DTOs for FastAPI and the mobile client. They
describe what leaves the backend, not how imported recipes are stored or where
they came from. Provenance/cache metadata belongs in `StoredRecipe`.
"""

from pydantic import BaseModel, Field

from glean.meal_plan.schemas import PlanningProfile
from glean.nutrition import NutritionFields


class RecipeIngredientOut(BaseModel):
    """Ingredient data returned to mobile clients in recipe responses."""

    api_ingredient_id: str | None = None
    canonical_name: str
    quantity: float
    unit: str
    preparation: str | None = None
    is_optional: bool = False
    substitutions: list[str] = []


class NutritionOut(NutritionFields):
    """Nutrition data returned to mobile clients in recipe responses."""


class InstructionOut(BaseModel):
    """Ordered instruction step returned to mobile clients in recipe responses."""

    step_number: int
    phase: str
    text: str


class RecipeOut(BaseModel):
    """Recipe detail response returned by backend recipe endpoints."""

    external_id: str
    title: str
    source_url: str | None = None
    cuisine: str | None = None
    difficulty: str | None = None
    active_time_mins: int | None = None
    total_time_mins: int | None = None
    dietary_flags: list[str] = []
    not_suitable_for: list[str] = []
    yield_count: int | None = None
    nutrition: NutritionOut | None = None
    instructions: list[InstructionOut] = []
    ingredients: list[RecipeIngredientOut] = []


class RecipeSearchResult(BaseModel):
    """Compact recipe search result returned by the recipe search endpoint."""

    external_id: str
    title: str
    cuisine: str | None = None
    difficulty: str | None = None
    total_time_mins: int | None = None
    dietary_flags: list[str] = []


class RecipeSearchResponse(BaseModel):
    """Paginated recipe search response returned by the recipe search endpoint."""

    results: list[RecipeSearchResult]
    total: int


class HouseholdSearchRequest(BaseModel):
    """A recipe search on behalf of a household, whose needs its results must fit."""

    q: str = Field(min_length=1, max_length=200, description="What to look for")
    dietary_flags: list[str] = Field(default_factory=list, description="Dietary needs no result may break")
    profile: PlanningProfile | None = Field(
        default=None,
        description="The household profile. Recipes with a disliked ingredient or of an avoided cuisine are left out",
    )
    page: int = Field(default=1, ge=1)
    per_page: int = Field(default=20, ge=1, le=100)


class HouseholdSearchResponse(RecipeSearchResponse):
    """One page of the matches that fit the household; `total` counts only those."""

    hidden: int = Field(default=0, description="Matches left out because they do not fit the household")


class ImportUrlRequest(BaseModel):
    """Request body for importing a recipe from a user-provided URL."""

    url: str
    rendered_html: str | None = None
    fetched_url: str | None = None
