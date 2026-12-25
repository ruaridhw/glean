from __future__ import annotations

import json
from functools import cache
from importlib import resources

from pydantic import BaseModel, ConfigDict, Field

from glean.catalogue.models import CatalogueItem, CountUnit, Source, name_key, slugify

_SEED_FILE = "seed_v1.json"


class SeedData(BaseModel):
    model_config = ConfigDict(frozen=True)

    version: int = Field(description="The seed file format and content version.")
    items: tuple[CatalogueItem, ...] = Field(description="Every seed item, validated.")


def load_seed() -> SeedData:
    """Read and validate the versioned seed file. Item ids are the slug of the canonical name."""
    raw = json.loads(resources.files("glean.catalogue").joinpath("data", _SEED_FILE).read_text(encoding="utf-8"))
    items = tuple(
        CatalogueItem.model_validate({**entry, "id": slugify(entry["name"]), "source": Source.SEED})
        for entry in raw["items"]
    )
    return SeedData(version=raw["version"], items=items)


class NamedPart(BaseModel):
    """What a name for part of an item means."""

    model_config = ConfigDict(frozen=True)

    item: str = Field(description="The item's canonical name.")
    unit: CountUnit = Field(description="The unit one of the name stands for.")
    preparation: str | None = Field(description="Words the name carries beyond a shorter name for the same part.")


@cache
def _named_parts() -> dict[str, NamedPart]:
    parts: dict[str, NamedPart] = {}
    for item in load_seed().items:
        keys = {name_key(alias): unit for alias, unit in item.alias_units.items()}
        for key, unit in keys.items():
            shorter = max((other for other in keys if key.startswith(f"{other} ")), key=len, default=None)
            rest = key[len(shorter) :].strip() if shorter else None
            parts[key] = NamedPart(item=item.name, unit=unit, preparation=rest)
    return parts


def part_named(name: str) -> NamedPart | None:
    """What the seed says *name* means, when it is a name for part of an item."""
    return _named_parts().get(name_key(name))
