#!/usr/bin/env python3
"""Propose each V5 attribute's bar from a calibration set, and say what it does to the corpus's unsure rate (#222).

Free: it reads an exported set (`scripts/export_calibration_set.py`) and asks no model.

    uv run python -m scripts.calibrate_bars --set <archive>/calibration/<date> --out <dir outside the repo>

Per attribute it keeps only the pairs a bar is entitled to judge: a label made against the content the corpus
still holds, and an answer that is current under this build's question (its wording, that content, and the model
the bar is bound to, `EnrichmentQuestion.is_current`). Over those it replays every candidate bar from the 0.7
floor and reports how many answers each accepts, how many are right, a 95% Wilson lower bound, and the coverage:
the curve. The proposed bar is `check_recipe_attributes`'s rule, the lowest bar at the target accuracy on at
least the minimum number of answers. When no bar reaches it, the bar is left alone and the report says so.

Then the prod unsure rate, per attribute, over every recipe in the set: the share whose current answer reads as
`unsure`, or that has none, at the bar the set was exported under and at the proposed one.

`--out` gets `curves.md` (the tables) and `curves.svg` (accuracy against coverage). Both are aggregate numbers
and may go in a PR; the set itself may not.
"""

from __future__ import annotations

import argparse
import json
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any

from scripts.check_recipe_attributes import (
    _LABEL_KEYS,
    BAR_STEP,
    DEFAULT_MIN_ACCEPTED,
    DEFAULT_TARGET_ACCURACY,
    AttributeComparison,
    BarResult,
    compare_answers,
)

from glean.recipes.answers import RecipeAnswer
from glean.recipes.attributes import ATTRIBUTE_QUESTIONS, UNSURE
from glean.recipes.enrichment.projection_attributes import V5_QUESTIONS

if TYPE_CHECKING:
    from collections.abc import Mapping, Sequence

__all__ = ["Calibration", "calibrate", "main", "unsure_rates"]

# Which labeller's value to score against: the precedence-resolved label, or the other Opus pass.
LABELLERS = ("primary", "alt")


@dataclass(frozen=True)
class Calibration:
    """One attribute's curve and what it proposes."""

    attribute: str
    comparison: AttributeComparison
    current_bar: float
    proposed: BarResult | None
    meets_target: bool

    @property
    def bar(self) -> float:
        """The bar to ship: the proposal when it meets the target, otherwise the bar as it is."""
        return self.proposed.bar if self.proposed is not None and self.meets_target else self.current_bar


def main(argv: Sequence[str] | None = None) -> int:
    args = _parse_args(argv)
    calibration_set = _load(args.set)
    results = calibrate(
        calibration_set,
        step=args.step,
        target=args.target,
        min_accepted=args.min_accepted,
        labeller=args.labeller,
        agreed_only=args.agreed_only,
    )
    proposed = {result.attribute: result.bar for result in results}
    exported = _exported_bars(calibration_set["manifest"])
    before = unsure_rates(calibration_set, exported)
    after = unsure_rates(calibration_set, proposed)
    report = render(
        results, before=before, after=after, manifest=calibration_set["manifest"], target=args.target, args=args
    )
    print(report)
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out / "curves.md").write_text(report + "\n", encoding="utf-8")
        (args.out / "curves.svg").write_text(render_svg(results), encoding="utf-8")
        print(f"Wrote {args.out / 'curves.md'} and {args.out / 'curves.svg'}")
    return 0


def calibrate(
    calibration_set: Mapping[str, Any],
    *,
    step: float = BAR_STEP,
    target: float = DEFAULT_TARGET_ACCURACY,
    min_accepted: int = DEFAULT_MIN_ACCEPTED,
    labeller: str = "primary",
    agreed_only: bool = False,
) -> list[Calibration]:
    """Every V5 attribute's curve over the labelled, content-hash-current recipes with a current answer."""
    current_hash = {row["recipe_id"]: row["content_hash"] for row in calibration_set["recipes"]}
    answers = _current_answers(calibration_set["answers"], current_hash)
    labels: dict[str, dict[str, str]] = {}
    for row in calibration_set["labels"]:
        recipe_id, attribute = row["recipe_id"], row["attribute"]
        value = row["value"] if labeller == "primary" else (row.get("alt") or {}).get("value")
        if row["content_hash"] != current_hash.get(recipe_id) or value in {None, UNSURE}:
            continue
        if agreed_only and (row.get("alt") or {}).get("value") != row["value"]:
            continue
        if attribute in answers.get(recipe_id, {}):
            labels.setdefault(recipe_id, {})[_LABEL_KEYS.get(attribute, attribute)] = value
    comparison = compare_answers(answers, labels, step=step)
    results = []
    for attribute_comparison in comparison.attributes:
        name = ATTRIBUTE_QUESTIONS[attribute_comparison.attribute]
        proposed = attribute_comparison.chosen(target=target, min_accepted=min_accepted)
        meets = proposed is not None and proposed.accepted >= min_accepted and proposed.accuracy >= target
        results.append(
            Calibration(
                attribute=attribute_comparison.attribute,
                comparison=attribute_comparison,
                current_bar=V5_QUESTIONS[name].bar.threshold,
                proposed=proposed,
                meets_target=meets,
            )
        )
    return results


def unsure_rates(calibration_set: Mapping[str, Any], bars: Mapping[str, float]) -> dict[str, tuple[int, int]]:
    """Per attribute, (recipes that read `unsure`, recipes) across the whole set, at `bars`.

    A recipe with no current answer reads `unsure` too, as the projection would show it.
    """
    current_hash = {row["recipe_id"]: row["content_hash"] for row in calibration_set["recipes"]}
    answers = _current_answers(calibration_set["answers"], current_hash)
    rates: dict[str, tuple[int, int]] = {}
    for attribute in ATTRIBUTE_QUESTIONS:
        bar = bars[attribute]
        unsure = 0
        for recipe_id in current_hash:
            answer = answers.get(recipe_id, {}).get(attribute)
            if answer is None or answer["value"] == UNSURE or answer["probability"] < bar:
                unsure += 1
        rates[attribute] = (unsure, len(current_hash))
    return rates


def _current_answers(rows: Sequence[Mapping[str, Any]], current_hash: Mapping[str, str]) -> dict[str, dict[str, Any]]:
    """recipe id -> attribute -> the current answer's value and probability, as `compare_answers` takes them."""
    attribute_of = {name: attribute for attribute, name in ATTRIBUTE_QUESTIONS.items()}
    current: dict[str, dict[str, Any]] = {}
    for row in rows:
        question = V5_QUESTIONS.get(row["question"])
        content_hash = current_hash.get(row["recipe_id"])
        if question is None or content_hash is None:
            continue
        answer = RecipeAnswer.model_validate(row)
        if question.is_current(answer, content_hash=content_hash) and answer.value is not None:
            current.setdefault(answer.recipe_id, {})[attribute_of[answer.question]] = {
                "value": answer.value,
                "probability": answer.probability,
            }
    return current


def _exported_bars(manifest: Mapping[str, Any]) -> dict[str, float]:
    """The bars the set was exported under, by attribute (the manifest records them per question)."""
    return {
        attribute: float(manifest["questions"][name]["bar"])
        for attribute, name in ATTRIBUTE_QUESTIONS.items()
        if name in manifest["questions"]
    }


# -- rendering ------------------------------------------------------------------------------------


def render(
    results: Sequence[Calibration],
    *,
    before: Mapping[str, tuple[int, int]],
    after: Mapping[str, tuple[int, int]],
    manifest: Mapping[str, Any],
    target: float,
    args: argparse.Namespace,
) -> str:
    lines = [
        f"Calibration set {manifest.get('snapshot_date')} ({manifest.get('schema')}); labeller: {args.labeller}"
        + ("; only labels both Opus passes agree on" if args.agreed_only else ""),
        f"Rule: the lowest bar >= 0.70 at {target:.0%} accuracy on at least {args.min_accepted} accepted answers; "
        "otherwise the bar stays. Accuracy shown with n and its 95% Wilson lower bound.",
        "",
    ]
    for result in results:
        comparison = result.comparison
        lines.append(f"### {result.attribute}: {comparison.labelled} labelled, current recipes with a current answer")
        lines.append("")
        lines.append("| bar | accepted (n) | correct | accuracy | Wilson 95% lower | coverage |")
        lines.append("|---|---|---|---|---|---|")
        for bar in comparison.bars:
            mark = " (current)" if abs(bar.bar - result.current_bar) < 1e-9 else ""
            mark += " (proposed)" if abs(bar.bar - result.bar) < 1e-9 and result.bar != result.current_bar else ""
            lines.append(
                f"| {bar.bar:.2f}{mark} | {bar.accepted} | {bar.correct} | {bar.accuracy:.1%} | "
                f"{bar.wilson_lower:.1%} | {bar.coverage:.1%} |"
            )
        lines.append("")
    lines.extend(
        [
            "### Chosen bars and the prod unsure rate",
            "",
            "| attribute | bar now | proposed | meets target | unsure before | unsure after |",
            "|---|---|---|---|---|---|",
        ]
    )
    for result in results:
        b_unsure, total = before[result.attribute]
        a_unsure, _ = after[result.attribute]
        lines.append(
            f"| {result.attribute} | {result.current_bar:.2f} | {result.bar:.2f} | "
            f"{'yes' if result.meets_target else 'no: bar left'} | "
            f"{b_unsure}/{total} ({b_unsure / total:.1%}) | {a_unsure}/{total} ({a_unsure / total:.1%}) |"
        )
    return "\n".join(lines)


_COLOURS = ("#2a6fdb", "#d9480f", "#2b8a3e", "#ae3ec9", "#e67700", "#495057")


def render_svg(results: Sequence[Calibration]) -> str:
    """Accuracy against coverage, one line per attribute, a point per candidate bar."""
    width, height, pad = 640, 420, 50

    def x(coverage: float) -> float:
        return pad + coverage * (width - 2 * pad)

    def y(accuracy: float) -> float:
        low = 0.6
        return height - pad - (max(accuracy, low) - low) / (1 - low) * (height - 2 * pad)

    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" font-family="sans-serif" '
        'font-size="11">',
        f'<rect width="{width}" height="{height}" fill="white"/>',
        f'<line x1="{pad}" y1="{height - pad}" x2="{width - pad}" y2="{height - pad}" stroke="#333"/>',
        f'<line x1="{pad}" y1="{pad}" x2="{pad}" y2="{height - pad}" stroke="#333"/>',
        f'<text x="{width / 2}" y="{height - 12}" text-anchor="middle">coverage (share accepted)</text>',
        f'<text x="14" y="{height / 2}" transform="rotate(-90 14 {height / 2})" text-anchor="middle">accuracy</text>',
    ]
    for tick in (0.6, 0.7, 0.8, 0.9, 0.95, 1.0):
        parts.append(f'<text x="{pad - 6}" y="{y(tick) + 4}" text-anchor="end">{tick:.0%}</text>')
        parts.append(f'<line x1="{pad}" y1="{y(tick)}" x2="{width - pad}" y2="{y(tick)}" stroke="#eee"/>')
    parts.extend(
        f'<text x="{x(tick)}" y="{height - pad + 16}" text-anchor="middle">{tick:.0%}</text>'
        for tick in (0.0, 0.25, 0.5, 0.75, 1.0)
    )
    for index, result in enumerate(results):
        colour = _COLOURS[index % len(_COLOURS)]
        points = [(x(bar.coverage), y(bar.accuracy)) for bar in result.comparison.bars if bar.accepted]
        if points:
            path = " ".join(f"{px:.1f},{py:.1f}" for px, py in points)
            parts.append(f'<polyline points="{path}" fill="none" stroke="{colour}" stroke-width="2"/>')
            parts.extend(f'<circle cx="{px:.1f}" cy="{py:.1f}" r="2.5" fill="{colour}"/>' for px, py in points)
        parts.append(
            f'<text x="{width - pad - 120}" y="{pad + 14 * index}" fill="{colour}">'
            f"{result.attribute} (bar {result.bar:.2f})</text>"
        )
    parts.append("</svg>")
    return "\n".join(parts) + "\n"


# -- inputs ---------------------------------------------------------------------------------------


def _load(directory: Path) -> dict[str, Any]:
    try:
        return {
            "manifest": json.loads((directory / "manifest.json").read_text(encoding="utf-8")),
            **{
                name: [json.loads(line) for line in (directory / f"{name}.jsonl").read_text().splitlines() if line]
                for name in ("recipes", "answers", "labels")
            },
        }
    except (OSError, ValueError) as error:
        raise SystemExit(f"{directory} is not a calibration set: {error}") from error


def _parse_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Propose the V5 bars from a calibration set.", allow_abbrev=False)
    parser.add_argument("--set", type=Path, required=True, help="The exported calibration set directory.")
    parser.add_argument("--out", type=Path, default=None, help="Write curves.md and curves.svg here.")
    parser.add_argument("--step", type=float, default=BAR_STEP, help="How finely the bars are replayed.")
    parser.add_argument("--target", type=float, default=DEFAULT_TARGET_ACCURACY, help="Accuracy a bar must reach.")
    parser.add_argument("--min-accepted", type=int, default=DEFAULT_MIN_ACCEPTED, help="Answers a bar must accept.")
    parser.add_argument("--labeller", choices=LABELLERS, default="primary", help="Score against this labeller.")
    parser.add_argument("--agreed-only", action="store_true", help="Only labels both Opus passes agree on.")
    return parser.parse_args(argv)


if __name__ == "__main__":
    raise SystemExit(main())
