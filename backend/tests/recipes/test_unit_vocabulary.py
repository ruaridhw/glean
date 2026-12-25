from __future__ import annotations

import re
from pathlib import Path

from glean.recipes import ingredient_parser as parser

_DART_SOURCE = (Path(__file__).parents[3] / "app" / "lib" / "data" / "util" / "unit_normalization.dart").read_text()


def _dart_map(name: str) -> str:
    declaration = re.search(rf"\b{name} = \{{(.*?)\n\}};", _DART_SOURCE, re.S)
    assert declaration, f"{name} not found in unit_normalization.dart"
    return declaration.group(1)


_ALIASES = dict(re.findall(r"'([^']+)': '([^']+)'", _dart_map("_unitAliases")))
_UNITS = {
    unit: (float(factor), base)
    for unit, factor, base in re.findall(r"'([^']+)': \(factor: ([\d.]+), base: '([^']+)'\)", _dart_map("_units"))
}
_DENSITIES = {name: float(value) for name, value in re.findall(r"'([^']+)': ([\d.]+)", _dart_map("_ingredientDensity"))}


def _fold(unit: str) -> str:
    return _ALIASES.get(unit, unit)


def test_mobile_knows_every_unit_the_recipe_parser_can_emit() -> None:
    emitted = {unit for _, unit in parser._MEASURE_UNITS.values()}
    emitted |= {unit for _, unit in parser._VAGUE_MEASURES.values()}
    emitted |= set(parser._PART_UNITS.values())
    # Written inline by the parser rather than listed in a table.
    emitted |= {"pcs", "units", "cup", "g", "ml"}

    assert {unit for unit in emitted if _fold(unit) not in _UNITS} == set()


def test_mobile_measure_factors_match_the_recipe_parser() -> None:
    for spelling, (factor, target) in parser._MEASURE_UNITS.items():
        if target in {"g", "ml"}:
            assert _UNITS.get(_fold(spelling)) == (factor, target), spelling
        else:
            assert _fold(spelling) == target, spelling
    assert _UNITS["cup"] == (parser._ML_PER_CUP, "ml")


def test_mobile_folds_the_parser_spellings_onto_the_same_unit() -> None:
    for spelling in parser._COUNT_UNITS:
        assert _fold(spelling) == "units", spelling
    for spelling, unit in parser._PART_UNITS.items():
        assert _fold(spelling) == unit, spelling
    for spelling, (factor, unit) in parser._VAGUE_MEASURES.items():
        # A factor other than 1 is a measure the parser converts before the app sees it.
        if factor == 1:
            assert _fold(spelling) == unit, spelling


def test_mobile_densities_match_the_recipe_parser() -> None:
    assert {name: _DENSITIES.get(name) for name in parser._CUP_DENSITIES_G_PER_ML} == parser._CUP_DENSITIES_G_PER_ML
