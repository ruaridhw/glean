#!/usr/bin/env python3
"""Export a versioned calibration set: the corpus's stored answers beside an independent labeller's labels (#222).

Read-only against the table. It writes four files into a directory that lives **outside** this repo, because
recipe content is third-party data (ADR 0016):

    uv run python -m scripts.export_calibration_set --table glean-recipes-prod \\
        --bucket glean-recipe-cache-prod-<account> \\
        --labels <archive>/v5-check/opus-labels-g1-all.json \\
        --check-labels <archive>/v5-check/opus-labels.json \\
        --alt-labels <archive>/corpus-labels-2026-10-24.json \\
        --labelled-corpus <archive>/prod-corpus-2026-10-24 \\
        --out <archive>/calibration/<date>

- `recipes.jsonl`: id, content hash, and the decision `state` a V5 request sends for that recipe.
- `answers.jsonl`: every ANSWER item in the table (every question, criteria hash and model), with the option
  the model chose and the probability that chose it. That is all the store keeps: the full distribution is not
  stored, and a bar only ever reads the top option's probability.
- `labels.jsonl`: one row per labelled recipe and attribute, keyed on the content hash the labeller saw, with
  the labeller's identity. Owner adjudications override the 50-recipe check, which overrides the 632-recipe
  pass; the other Opus pass rides along as `alt` so the two labellers' agreement can be measured.
- `manifest.json`: the snapshot date, counts, the decision model, each question's criteria hash and current
  bar, which labels are content-hash-current, and a sha256 per file.

`--upload` copies the set to `s3://<bucket>/calibration/<date>/`. That is a write, so without
`--i-am-the-owner` it only prints the command; the owner runs it.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from collections import Counter
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import TYPE_CHECKING, Any

from pydantic import ValidationError
from scripts.check_recipe_attributes import _LABEL_KEYS, ATTRIBUTES, load_labels, normalise_label

from glean.recipes.answers import content_fingerprint
from glean.recipes.attributes import ATTRIBUTE_QUESTIONS
from glean.recipes.corpus import open_corpus, recipe_blob_key
from glean.recipes.enrichment import ENRICHERS
from glean.recipes.enrichment.active_time import ACTIVE_TIME_ENRICHER
from glean.recipes.enrichment.attributes import ATTRIBUTE_ENRICHER
from glean.recipes.enrichment.enricher import ATTRIBUTE_BAR_MODEL, recipe_state
from glean.recipes.search_index import RecipeSummary
from glean.recipes.stored import StoredRecipe

if TYPE_CHECKING:
    from collections.abc import Callable, Iterable, Mapping, Sequence

    from glean.recipes.answers import RecipeAnswer

__all__ = ["CalibrationSet", "LabelSource", "build_calibration_set", "main", "write_calibration_set"]

FILES = ("recipes.jsonl", "answers.jsonl", "labels.jsonl")
SCHEMA = "glean calibration set v1"
# Half the table's 5 RCU: a full export takes longer, and the app's own reads keep the other half.
DEFAULT_READ_UNITS_PER_SECOND = 2.5

type Snapshot = Callable[[], tuple[list[StoredRecipe], list[RecipeAnswer]]]


@dataclass(frozen=True)
class LabelSource:
    """One labeller's labels, in the check tool's schema (recipe id -> attribute -> value, plus confidence)."""

    labeller: str
    path: Path
    labels: Mapping[str, Mapping[str, Any]]


@dataclass
class CalibrationSet:
    """The four files' contents, before they are written."""

    recipes: list[dict[str, Any]]
    answers: list[dict[str, Any]]
    labels: list[dict[str, Any]]
    manifest: dict[str, Any] = field(default_factory=dict)

    def rows(self, name: str) -> list[dict[str, Any]]:
        return {"recipes.jsonl": self.recipes, "answers.jsonl": self.answers, "labels.jsonl": self.labels}[name]


def main(argv: Sequence[str] | None = None, *, snapshot: Snapshot | None = None) -> int:
    args = _parse_args(argv)
    sources = _label_sources(args)
    labelled_hashes = _labelled_hashes(args.labelled_corpus)
    alt = _alt_labels(args.alt_labels) if args.alt_labels else {}

    if snapshot is None:
        snapshot = _table_snapshot(args.table, args.bucket, args.region, args.read_units_per_second)
    print(f"Reading {args.table} (read-only, {args.read_units_per_second} RCU/s)...", flush=True)
    recipes, answers = snapshot()

    calibration = build_calibration_set(
        recipes,
        answers,
        sources=sources,
        labelled_hashes=labelled_hashes,
        alt_labels=alt,
        snapshot_date=args.date,
        source={"table": args.table, "region": args.region},
    )
    write_calibration_set(calibration, args.out)
    counts = calibration.manifest["counts"]
    print(json.dumps(counts, indent=2))
    print(f"Wrote {args.out}")
    if args.upload:
        _upload(args.out, bucket=args.bucket, date=args.date, region=args.region, owner=args.i_am_the_owner)
    return 0


def build_calibration_set(
    recipes: Sequence[StoredRecipe],
    answers: Sequence[RecipeAnswer],
    *,
    sources: Sequence[LabelSource],
    labelled_hashes: Mapping[str, str],
    alt_labels: Mapping[str, Mapping[str, Mapping[str, Any]]] | None = None,
    snapshot_date: str,
    source: Mapping[str, str],
    exported_at: datetime | None = None,
) -> CalibrationSet:
    """The set for this snapshot of the corpus and these labels.

    `sources` is in increasing precedence: a later source's label for a (recipe, attribute) replaces an earlier
    one's. `labelled_hashes` is each labelled recipe's content hash as the labeller saw it; a label is current
    only while the corpus still holds that content.
    """
    current_hash = {recipe.external_id: _content_hash(recipe) for recipe in recipes}
    recipe_rows = [
        {"recipe_id": recipe.external_id, "content_hash": current_hash[recipe.external_id], "state": _state(recipe)}
        for recipe in recipes
    ]
    answer_rows = [_answer_row(answer) for answer in answers]
    label_rows = _label_rows(sources, labelled_hashes, alt_labels or {})

    currency = Counter(_currency(row, current_hash) for row in label_rows)
    labelled_recipes: dict[str, str] = {}
    for row in label_rows:
        labelled_recipes[row["recipe_id"]] = _currency(row, current_hash)
    manifest = {
        "schema": SCHEMA,
        "snapshot_date": snapshot_date,
        "exported_at": (exported_at or datetime.now(UTC)).isoformat(),
        "source": dict(source),
        "counts": {
            "recipes": len(recipe_rows),
            "answers": len(answer_rows),
            "answers_by_question": dict(sorted(Counter(row["question"] for row in answer_rows).items())),
            "labels": len(label_rows),
            "labels_by_labeller": dict(sorted(Counter(row["labeller"] for row in label_rows).items())),
            "labels_current": currency["current"],
            "labels_stale": currency["stale"],
            "labels_not_in_corpus": currency["missing"],
            "labelled_recipes": len(labelled_recipes),
            "labelled_recipes_current": sum(1 for state in labelled_recipes.values() if state == "current"),
            "labelled_recipes_stale": sum(1 for state in labelled_recipes.values() if state == "stale"),
            "labelled_recipes_not_in_corpus": sum(1 for state in labelled_recipes.values() if state == "missing"),
        },
        "decision_model": {
            "bar_model": ATTRIBUTE_BAR_MODEL.request,
            "served": sorted({answer.model for answer in answers}),
        },
        "answers_hold": "the option the model chose and its probability; the full distribution is not stored",
        "questions": _questions(),
        "label_sources": [
            {"labeller": label_source.labeller, "file": label_source.path.name, "sha256": _sha256(label_source.path)}
            for label_source in sources
        ],
        "stale_labels": sorted(
            {row["recipe_id"] for row in label_rows if _currency(row, current_hash) == "stale"},
        ),
    }
    return CalibrationSet(recipes=recipe_rows, answers=answer_rows, labels=label_rows, manifest=manifest)


def write_calibration_set(calibration: CalibrationSet, out: Path) -> None:
    """Write the three JSONL files, then the manifest that names each one's sha256."""
    out.mkdir(parents=True, exist_ok=True)
    digests: dict[str, str] = {}
    for name in FILES:
        path = out / name
        path.write_text(
            "".join(json.dumps(row, sort_keys=True, ensure_ascii=False) + "\n" for row in calibration.rows(name)),
            encoding="utf-8",
        )
        digests[name] = _sha256(path)
    calibration.manifest["files"] = digests
    (out / "manifest.json").write_text(json.dumps(calibration.manifest, indent=2, sort_keys=True) + "\n")


# -- rows -----------------------------------------------------------------------------------------


def _content_hash(recipe: StoredRecipe) -> str:
    return content_fingerprint(recipe.title, [ingredient.canonical_name for ingredient in recipe.ingredients])


def _state(recipe: StoredRecipe) -> dict[str, Any]:
    """The state a V5 request sends: title and ingredients, then each V5 enricher's own (as the runner merges it)."""
    summary = RecipeSummary.from_recipe(recipe, key=recipe_blob_key(recipe.external_id))
    return {**recipe_state(summary), **ATTRIBUTE_ENRICHER.state(recipe), **ACTIVE_TIME_ENRICHER.state(recipe)}


def _answer_row(answer: RecipeAnswer) -> dict[str, Any]:
    return {
        "recipe_id": answer.recipe_id,
        "content_hash": answer.content_hash,
        "question": answer.question,
        "criteria_hash": answer.criteria_hash,
        "model": answer.model,
        "value": answer.value,
        "probability": answer.probability,
        "computed_at": answer.computed_at.isoformat(),
    }


def _label_rows(
    sources: Sequence[LabelSource],
    labelled_hashes: Mapping[str, str],
    alt_labels: Mapping[str, Mapping[str, Mapping[str, Any]]],
) -> list[dict[str, Any]]:
    chosen: dict[tuple[str, str], dict[str, Any]] = {}
    for label_source in sources:
        for recipe_id, label in label_source.labels.items():
            confidence = label.get("confidence") or {}
            for attribute in ATTRIBUTES:
                key = _LABEL_KEYS.get(attribute, attribute)
                if (raw := label.get(key)) is None:
                    continue
                chosen[(recipe_id, attribute)] = {
                    "recipe_id": recipe_id,
                    "content_hash": labelled_hashes.get(recipe_id),
                    "attribute": attribute,
                    "value": normalise_label(attribute, raw),
                    "raw": raw,
                    "confidence": confidence.get(key) if isinstance(confidence, dict) else None,
                    "rationale": label.get("note") or None,
                    "labeller": label_source.labeller,
                }
    for (recipe_id, attribute), row in chosen.items():
        other = alt_labels.get(recipe_id, {}).get(_LABEL_KEYS.get(attribute, attribute))
        if other is not None:
            row["alt"] = {
                "value": normalise_label(attribute, other.get("value")),
                "confidence": other.get("confidence"),
                "rationale": other.get("rationale"),
                "labeller": "opus:corpus-labels-2026-10-24",
            }
    return [chosen[key] for key in sorted(chosen)]


def _currency(row: Mapping[str, Any], current_hash: Mapping[str, str]) -> str:
    """`current` when the corpus still holds the content the labeller saw, `stale` when it moved, else `missing`."""
    now = current_hash.get(row["recipe_id"])
    if now is None:
        return "missing"
    return "current" if row["content_hash"] == now else "stale"


def _questions() -> dict[str, dict[str, Any]]:
    """Every question a run asks, with the criteria hash its answers carry and the bar it is read at today."""
    attribute_of = {name: attribute for attribute, name in ATTRIBUTE_QUESTIONS.items()}
    return {
        question.name: {
            "attribute": attribute_of.get(question.name),
            "criteria_hash": question.criteria_hash,
            "bar": question.bar.threshold,
            "safe_side": question.bar.safe_side.value,
            "model": question.model.request,
        }
        for enricher in ENRICHERS.values()
        for question in enricher.questions()
    }


# -- inputs ---------------------------------------------------------------------------------------


def _label_sources(args: argparse.Namespace) -> list[LabelSource]:
    """The label files, lowest precedence first: the full pass, the 50-recipe check, the owner's adjudications."""
    sources = [LabelSource("opus:g1-pass-a-2026-10-24", args.labels, load_labels(args.labels))]
    if args.check_labels:
        sources.append(LabelSource("opus:v5-check-50-2026-10-24", args.check_labels, load_labels(args.check_labels)))
    if args.adjudications:
        sources.append(LabelSource("owner:adjudication", args.adjudications, load_labels(args.adjudications)))
    return sources


def _labelled_hashes(directory: Path) -> dict[str, str]:
    """Each labelled recipe's content hash, from the corpus snapshot the labeller was shown."""
    hashes: dict[str, str] = {}
    for path in sorted(directory.glob("*.json")):
        try:
            recipe = StoredRecipe.model_validate_json(path.read_text(encoding="utf-8"))
        except (OSError, ValueError, ValidationError) as error:
            raise SystemExit(f"{path} is not a readable exported recipe: {error}") from error
        hashes[recipe.external_id] = _content_hash(recipe)
    if not hashes:
        raise SystemExit(f"{directory} holds no *.json recipe bodies")
    return hashes


def _alt_labels(path: Path) -> dict[str, dict[str, dict[str, Any]]]:
    """The other Opus pass, whose rows carry value, confidence and rationale per attribute."""
    loaded = json.loads(path.read_text(encoding="utf-8"))
    recipes = loaded.get("recipes") if isinstance(loaded, dict) else None
    if not isinstance(recipes, dict):
        raise SystemExit(f"{path} is not a corpus-labels file: it needs a `recipes` mapping")
    return recipes


def _table_snapshot(table: str, bucket: str, region: str, read_units_per_second: float) -> Snapshot:
    store = open_corpus(table=table, bucket=bucket, region=region).store
    snapshot = getattr(store, "snapshot", None)
    if snapshot is None:
        raise SystemExit("--table must name a DynamoDB corpus table")
    return lambda: snapshot(read_units_per_second=read_units_per_second)


def _upload(out: Path, *, bucket: str, date: str, region: str, owner: bool) -> None:
    """Copy the set to the bucket's `calibration/<date>/` prefix, or say how to: it is an owner-run write."""
    prefix = f"calibration/{date}/"
    names = [*FILES, "manifest.json"]
    if not owner:
        print("Upload is an S3 write, so it is the owner's to run:")
        print(f"  aws s3 cp --recursive {out} s3://{bucket}/{prefix} --region {region} --dryrun")
        print(f"  aws s3 cp --recursive {out} s3://{bucket}/{prefix} --region {region}")
        return
    from glean.recipe_api.blob_store import S3BlobStore  # noqa: PLC0415 - boto3 only when uploading

    store = S3BlobStore(bucket, region=region, prefix=prefix)
    for name in names:
        store.write(name, (out / name).read_text(encoding="utf-8"))
        print(f"  s3://{bucket}/{prefix}{name}")


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _parse_args(argv: Iterable[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Export the calibration set (read-only).", allow_abbrev=False)
    parser.add_argument("--table", required=True, help="DynamoDB recipes table, e.g. glean-recipes-prod.")
    parser.add_argument("--bucket", required=True, help="Recipe-cache bucket: the projection, and the upload target.")
    parser.add_argument("--region", default="eu-west-2")
    parser.add_argument("--labels", type=Path, required=True, help="The full Opus pass, G1 vocabulary.")
    parser.add_argument("--check-labels", type=Path, default=None, help="The 50-recipe check's labels.")
    parser.add_argument("--adjudications", type=Path, default=None, help="The owner's adjudications, if any.")
    parser.add_argument("--alt-labels", type=Path, default=None, help="The other Opus pass (corpus-labels schema).")
    parser.add_argument(
        "--labelled-corpus", type=Path, required=True, help="The recipe bodies the labeller saw, for content hashes."
    )
    parser.add_argument("--out", type=Path, required=True, help="Output directory, outside the repo.")
    parser.add_argument("--date", default=datetime.now(UTC).date().isoformat(), help="Snapshot date (YYYY-MM-DD).")
    parser.add_argument(
        "--read-units-per-second",
        type=float,
        default=DEFAULT_READ_UNITS_PER_SECOND,
        help="Pace the scan to this many read units a second.",
    )
    parser.add_argument("--upload", action="store_true", help="Copy the set to s3://<bucket>/calibration/<date>/.")
    parser.add_argument("--i-am-the-owner", action="store_true", help="Actually perform --upload (an S3 write).")
    return parser.parse_args(argv)


if __name__ == "__main__":
    raise SystemExit(main())
