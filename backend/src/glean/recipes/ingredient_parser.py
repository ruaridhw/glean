from __future__ import annotations

import re
from typing import Any

from glean.catalogue.seed import part_named
from glean.recipes.import_normalization import normalise_public_text
from glean.recipes.stored import StoredIngredient

# Keep this aligned with app/lib/data/util/unit_normalization.dart and
# app/lib/features/meals/presentation.dart. Recipe imports and client display need
# the same canonical unit vocabulary.
_MEASURE_UNITS = {
    "g": (1.0, "g"),
    "gram": (1.0, "g"),
    "grams": (1.0, "g"),
    "kg": (1000.0, "g"),
    "kilogram": (1000.0, "g"),
    "kilograms": (1000.0, "g"),
    "ml": (1.0, "ml"),
    "millilitre": (1.0, "ml"),
    "millilitres": (1.0, "ml"),
    "milliliter": (1.0, "ml"),
    "milliliters": (1.0, "ml"),
    "l": (1000.0, "ml"),
    "litre": (1000.0, "ml"),
    "litres": (1000.0, "ml"),
    "liter": (1000.0, "ml"),
    "liters": (1000.0, "ml"),
    "tsp": (1.0, "tsp"),
    "teaspoon": (1.0, "tsp"),
    "teaspoons": (1.0, "tsp"),
    "tbsp": (1.0, "tbsp"),
    "tablespoon": (1.0, "tbsp"),
    "tablespoons": (1.0, "tbsp"),
    "oz": (28.35, "g"),
    "ounce": (28.35, "g"),
    "ounces": (28.35, "g"),
    "lb": (453.6, "g"),
    "lbs": (453.6, "g"),
    "pound": (453.6, "g"),
    "pounds": (453.6, "g"),
    "floz": (29.57, "ml"),
    # Always the UK pint, whatever the recipe's source.
    "pint": (568.0, "ml"),
    "pints": (568.0, "ml"),
    "cm": (1.0, "cm"),
    "centimetre": (1.0, "cm"),
    "centimetres": (1.0, "cm"),
    "centimeter": (1.0, "cm"),
    "centimeters": (1.0, "cm"),
}
_COUNT_UNITS = {"unit", "units", "unit(s)"}
_PACKAGE_UNITS = {"pouch", "pouches", "sachet", "sachets", "sachet(s)", "pack", "packs", "packet", "packets"}
_CONTAINERS = {"can", "cans", "tin", "tins", "jar", "jars", "pouch", "pouches", "bottle", "bottles"}
_FLUID_OUNCE_PATTERN = re.compile(r"\b(?:fl\.?\s*oz\.?|fluid\s+ounces?)(?![A-Za-z])", re.IGNORECASE)
_BUTTER_NAMES = {"butter", "unsalted butter", "salted butter"}
_GRAMS_PER_BUTTER_STICK = 113.0
# Named units until #75 settles how each displays. A thumb is about 2.5 cm.
_VAGUE_MEASURES = {
    "pinch": (1.0, "pinch"),
    "pinches": (1.0, "pinch"),
    "dash": (1.0, "dash"),
    "dashes": (1.0, "dash"),
    "knob": (1.0, "knob"),
    "knobs": (1.0, "knob"),
    "handful": (1.0, "handful"),
    "handfuls": (1.0, "handful"),
    "sprig": (1.0, "sprig"),
    "sprigs": (1.0, "sprig"),
    "clove": (1.0, "clove"),
    "cloves": (1.0, "clove"),
    "splash": (1.0, "splash"),
    "splashes": (1.0, "splash"),
    "bunch": (1.0, "bunch"),
    "bunches": (1.0, "bunch"),
    "thumb": (2.5, "cm"),
    "thumbs": (2.5, "cm"),
}
# A part of an item is not one of it, so it keeps its own unit and never takes the item's piece weight.
_PART_UNITS = {"slice": "slice", "slices": "slice", "leaf": "leaf", "leaves": "leaf"}
# Each of these is the piece its item is counted in.
_PIECE_WORDS = {
    "breast",
    "breasts",
    "bulb",
    "bulbs",
    "head",
    "heads",
    "rasher",
    "rashers",
    "roll",
    "rolls",
    "sheet",
    "sheets",
    "stalk",
    "stalks",
    "thigh",
    "thighs",
}
_ML_PER_CUP = 236.59
# Interim stand-in for the ingredient catalogue's per-ingredient density (#119). Exact names only, so
# "peanut butter" never borrows butter's density. Values (g per ml) match app/lib/data/util/unit_normalization.dart.
_CUP_DENSITIES_G_PER_ML = {
    **dict.fromkeys(("butter", "unsalted butter", "salted butter"), 0.959),
    **dict.fromkeys(("flour", "plain flour", "all-purpose flour", "self-raising flour", "bread flour"), 0.593),
    **dict.fromkeys(("sugar", "caster sugar", "granulated sugar", "white sugar"), 0.845),
    **dict.fromkeys(("rice", "basmati rice", "long grain rice", "white rice"), 0.888),
    **dict.fromkeys(("oats", "rolled oats"), 0.41),
    "brown sugar": 0.845,
    "icing sugar": 0.561,
    "cocoa powder": 0.469,
}
# A cup of anything whose last word is one of these is a liquid, so it converts to ml. "milk powder" and
# "cream cheese" end in other words and stay cups.
_CUP_LIQUID_HEADS = {
    "water",
    "milk",
    "buttermilk",
    "cream",
    "stock",
    "broth",
    "juice",
    "oil",
    "wine",
    "vinegar",
    "beer",
    "cider",
    "sauce",
    "passata",
    "honey",
    "syrup",
    "treacle",
    "molasses",
}
_NUMBER_PATTERN = r"\d+(?:\.\d+)?|\d+/\d+"
_MIXED_NUMBER_PATTERN = rf"\d+\s+\d+/\d+|{_NUMBER_PATTERN}"
_TRAILING_SIZE_PATTERN = re.compile(
    rf"^(?:(?P<lead>{_NUMBER_PATTERN})\s+)?(?P<name>.+?)\s+\((?P<amount>{_MIXED_NUMBER_PATTERN})\s*(?P<unit>[A-Za-z]+)\)\s*"
    rf"(?:x(?P<count>{_NUMBER_PATTERN}))?$",
    flags=re.IGNORECASE,
)
_COMPACT_PREFIX_UNITS = {
    *_MEASURE_UNITS,
    *_COUNT_UNITS,
    *_PACKAGE_UNITS,
    "breast",
    "bulb",
    "bunch",
    "clove",
    "dash",
    "head",
    "knob",
    "leaf",
    "pinch",
    "rasher",
    "roll",
    "sheet",
    "slice",
    "sprig",
    "stalk",
    "stick",
    "thigh",
}
_COMPACT_PREFIX_UNIT_PATTERN = "|".join(
    re.escape(unit) for unit in sorted(_COMPACT_PREFIX_UNITS, key=lambda u: len(u), reverse=True)
)


def parse_ingredient_text(raw: object) -> StoredIngredient | None:
    text = _normalise_label(raw)
    if not text:
        return None

    text = _FLUID_OUNCE_PATTERN.sub("floz", text)
    text = _normalise_compact_label(text)
    name, quantity, unit, preparation = _read_part_name(*_parse_label(text))
    return StoredIngredient(
        canonical_name=_capitalise_first(name),
        quantity=quantity,
        unit=unit,
        preparation=preparation,
    )


def _read_part_name(
    name: str, quantity: float, unit: str, preparation: str | None
) -> tuple[str, float, str, str | None]:
    """A name for part of an item ("garlic cloves") is that item, and a bare count of it is a count of the part.

    A weight or volume keeps its unit. A preparation means the label counted a package, not the part itself.
    """
    head, _, tail = name.partition(",")
    part = part_named(head)
    if part is None:
        return name, quantity, unit, preparation
    if unit == "pcs" and preparation is None:
        unit = part.unit.value
    said = ", ".join(words for words in (part.preparation, tail.strip()) if words)
    return part.item, quantity, unit, preparation or said or None


def _parse_label(text: str) -> tuple[str, float, str, str | None]:
    if parsed := _parse_package_measure(text):
        return parsed
    if parsed := _parse_suffix_measure_or_count(text):
        return parsed
    if parsed := _parse_measure_prefix(text):
        return parsed
    if parsed := _parse_count_or_package_prefix(text):
        return parsed
    if parsed := _parse_bare_vague_measure(text):
        return parsed
    return text, 1.0, "pcs", None


def _parse_bare_vague_measure(text: str) -> tuple[str, float, str, str | None] | None:
    """A vague measure with no number ("pinch of salt", "a thumb of ginger") means one of it."""
    match = re.match(r"^(?:an?\s+)?(?P<unit>[A-Za-z]+)\s+(?P<name>.+)$", text, flags=re.IGNORECASE)
    if not match:
        return None
    raw_unit = match.group("unit").lower()
    name = match.group("name")
    # "clove" alone is too often part of a name ("clove oil"), so it needs an "of".
    if raw_unit not in _VAGUE_MEASURES or (raw_unit in {"clove", "cloves"} and not name.lower().startswith("of ")):
        return None
    return _parse_unit_word(raw_unit, 1.0, name)


def _parse_package_measure(text: str) -> tuple[str, float, str, str | None] | None:
    if match := re.match(
        rf"^(?P<count>{_NUMBER_PATTERN})\s+\((?P<amount>{_NUMBER_PATTERN})\s*(?P<unit>[A-Za-z]+)\)\s+"
        rf"(?P<container>{'|'.join(sorted(_CONTAINERS))})\s+(?P<name>.+)$",
        text,
        flags=re.IGNORECASE,
    ):
        count = _parse_quantity(match.group("count"))
        converted = _convert_measure(_parse_quantity(match.group("amount")) * count, match.group("unit"))
        if converted is not None:
            quantity, unit = converted
            container = _singular_container(match.group("container"))
            return (
                match.group("name").strip(),
                quantity,
                unit,
                f"{_format_quantity(count)} {_pluralise(container, count)}",
            )

    if match := re.match(
        rf"^(?P<count>{_NUMBER_PATTERN})\s*x\s+(?P<amount>{_NUMBER_PATTERN})\s*(?P<unit>[A-Za-z]+)\s+"
        rf"(?P<container>{'|'.join(sorted(_CONTAINERS))})\s+(?P<name>.+)$",
        text,
        flags=re.IGNORECASE,
    ):
        count = _parse_quantity(match.group("count"))
        amount = _parse_quantity(match.group("amount"))
        converted = _convert_measure(amount * count, match.group("unit"))
        if converted is None:
            return None
        quantity, unit = converted
        container = _singular_container(match.group("container"))
        return match.group("name").strip(), quantity, unit, f"{_format_quantity(count)} {_pluralise(container, count)}"

    if match := re.match(
        rf"^(?P<count>{_NUMBER_PATTERN})\s*x\s+(?P<amount>{_NUMBER_PATTERN})\s*(?P<unit>[A-Za-z]+)\s+(?P<name>.+)$",
        text,
        flags=re.IGNORECASE,
    ):
        count = _parse_quantity(match.group("count"))
        amount = _parse_quantity(match.group("amount"))
        converted = _convert_measure(amount * count, match.group("unit"))
        if converted is None:
            return None
        quantity, unit = converted
        return match.group("name").strip(), quantity, unit, None

    return None


def _parse_measure_prefix(text: str) -> tuple[str, float, str, str | None] | None:
    if match := re.match(
        rf"^(?P<quantity>{_NUMBER_PATTERN})\s*(?P<unit>[A-Za-z]+)\s+(?P<name>.+)$",
        text,
        flags=re.IGNORECASE,
    ):
        converted = _convert_measure(_parse_quantity(match.group("quantity")), match.group("unit"))
        if converted is None:
            return None
        quantity, unit = converted
        return match.group("name").strip(), quantity, unit, None
    return None


def _parse_suffix_measure_or_count(text: str) -> tuple[str, float, str, str | None] | None:
    # A trailing size after a count and noun is the total: "2 tomatoes (400g)" is 400 g, not 2 x 400 g.
    if match := _TRAILING_SIZE_PATTERN.match(text):
        lead = _parse_quantity(match.group("lead")) if match.group("lead") else 1.0
        count = _parse_quantity(match.group("count")) if match.group("count") else 1.0
        amount = _parse_quantity(match.group("amount"))
        converted = _convert_measure(amount * count, match.group("unit"))
        if converted is None:
            return None
        quantity, unit = converted
        name = match.group("name").strip()
        preparation = f"{_format_quantity(lead)} {name}" if lead != 1 else None
        return name, quantity, unit, preparation

    if match := re.match(rf"^(?P<name>.+?)\s+x(?P<count>{_NUMBER_PATTERN})$", text, flags=re.IGNORECASE):
        return match.group("name").strip(), _parse_quantity(match.group("count")), "pcs", None

    return None


def _parse_count_or_package_prefix(text: str) -> tuple[str, float, str, str | None] | None:
    match = re.match(
        rf"^(?P<quantity>{_NUMBER_PATTERN})\s+(?P<unit>[A-Za-z()]+)\s+(?P<name>.+)$",
        text,
        flags=re.IGNORECASE,
    )
    if not match:
        if count_match := re.match(rf"^(?P<quantity>{_NUMBER_PATTERN})\s+(?P<name>.+)$", text):
            return count_match.group("name").strip(), _parse_quantity(count_match.group("quantity")), "pcs", None
        return None

    quantity = _parse_quantity(match.group("quantity"))
    raw_unit = match.group("unit").lower()
    name = match.group("name").strip()
    if raw_unit in _COUNT_UNITS:
        return name, quantity, "pcs", None
    if raw_unit in _PACKAGE_UNITS:
        package = _singular_container(raw_unit.replace("(s)", ""))
        return name, quantity, "units", f"{_format_quantity(quantity)} {_pluralise(package, quantity)}"
    if parsed := _parse_unit_word(raw_unit, quantity, name):
        return parsed
    return f"{match.group('unit')} {name}".strip(), quantity, "pcs", None


def _parse_unit_word(raw_unit: str, quantity: float, name: str) -> tuple[str, float, str, str | None] | None:
    name = re.sub(r"^of\s+", "", name, flags=re.IGNORECASE)
    if raw_unit in _VAGUE_MEASURES:
        factor, unit = _VAGUE_MEASURES[raw_unit]
        return name, quantity * factor, unit, None
    if raw_unit in _PART_UNITS:
        return name, quantity, _PART_UNITS[raw_unit], None
    if raw_unit in _PIECE_WORDS:
        return name, quantity, "pcs", None
    if raw_unit in {"cup", "cups"}:
        return _convert_cups(name, quantity)
    if raw_unit in {"stick", "sticks"}:
        if _ingredient_key(name) in _BUTTER_NAMES:
            return name, quantity * _GRAMS_PER_BUTTER_STICK, "g", None
        return name, quantity, "pcs", None
    return None


def _convert_cups(name: str, quantity: float) -> tuple[str, float, str, str | None]:
    millilitres = quantity * _ML_PER_CUP
    key = _ingredient_key(name)
    # Liquids win over any density: they convert to ml, never g.
    if key.rsplit(" ", 1)[-1] in _CUP_LIQUID_HEADS:
        return name, millilitres, "ml", None
    if (density := _CUP_DENSITIES_G_PER_ML.get(key)) is not None:
        return name, millilitres * density, "g", None
    return name, quantity, "cup", None


def _ingredient_key(name: str) -> str:
    return name.partition(",")[0].strip().lower()


def _normalise_compact_label(text: str) -> str:
    text = re.sub(rf"^(?P<quantity>{_NUMBER_PATTERN})tabtbsp\b", r"\g<quantity>tbsp", text, flags=re.IGNORECASE)
    if match := re.match(
        rf"^(?P<quantity>{_NUMBER_PATTERN})(?P<unit>{_COMPACT_PREFIX_UNIT_PATTERN})(?P<name>.+)$",
        text,
        flags=re.IGNORECASE,
    ):
        name = match.group("name")
        if name.startswith(" ") or name[:1].isupper():
            return f"{match.group('quantity')} {match.group('unit')} {name.strip()}"
    return text


def _convert_measure(quantity: float, raw_unit: str) -> tuple[float, str] | None:
    conversion = _MEASURE_UNITS.get(raw_unit.lower())
    if conversion is None:
        return None
    factor, unit = conversion
    return quantity * factor, unit


def has_trailing_size(text: str) -> bool:
    """Whether the text ends in a parenthetical size the parser converts, e.g. "Cheddar (8 oz)"."""
    match = _TRAILING_SIZE_PATTERN.match(_FLUID_OUNCE_PATTERN.sub("floz", text.strip()))
    return match is not None and match.group("unit").lower() in _MEASURE_UNITS


def _parse_quantity(value: str) -> float:
    value = value.strip()
    if " " in value:
        whole, fraction = value.split(maxsplit=1)
        return float(whole) + _parse_quantity(fraction)
    if "/" not in value:
        return float(value)
    numerator, denominator = value.split("/", maxsplit=1)
    return float(numerator) / float(denominator)


def _normalise_label(raw: Any) -> str:
    return normalise_public_text(raw)


def _capitalise_first(value: str) -> str:
    value = value.strip()
    return f"{value[:1].upper()}{value[1:]}" if value else value


def _singular_container(value: str) -> str:
    value = value.lower().strip()
    return {"cans": "can", "tins": "tin", "jars": "jar", "pouches": "pouch", "bottles": "bottle"}.get(value, value)


def _pluralise(value: str, quantity: float) -> str:
    if quantity == 1:
        return value
    if value.endswith("ch"):
        return f"{value}es"
    return f"{value}s"


def _format_quantity(quantity: float) -> str:
    return str(int(quantity)) if quantity.is_integer() else str(quantity)
