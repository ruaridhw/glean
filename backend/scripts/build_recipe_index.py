#!/usr/bin/env python3
"""Rebuild the recipe corpus search index — or, with `--table`, the S3 projection planning reads (F1/#162).

Run once after bulk-loading recipes into a corpus (for example, after copying a
local corpus to S3); `RecipeCorpusStore.save` keeps the index current after that.
In dynamo mode the same command rebuilds the projection from the table, which is the repair path when it
is missing or suspect.

It is also how a bar change reaches planning (#222): a bar is applied when answers are read, but planning reads
each recipe's attributes from the projection, where the last rebuild cached them. `--dry-run` (with `--table`)
computes the rebuild, prints how many recipes each attribute would relabel, and publishes nothing.

    uv run python scripts/build_recipe_index.py --bucket glean-recipe-cache-prod-040396448697
    uv run python scripts/build_recipe_index.py --cache-dir .cache/glean_recipe_cache
    uv run python scripts/build_recipe_index.py --table glean-recipes-dev --bucket glean-recipe-cache-dev-040396448697
    uv run python scripts/build_recipe_index.py --table glean-recipes-dev --bucket ... --dry-run
"""

from __future__ import annotations

import argparse
from pathlib import Path
from typing import TYPE_CHECKING

from glean.recipes.attributes import ATTRIBUTE_QUESTIONS, UNSURE
from glean.recipes.corpus import open_corpus

if TYPE_CHECKING:
    from collections.abc import Sequence

    from glean.recipes.projection import RecipeProjection


def main(argv: Sequence[str] | None = None) -> int:
    args = _parse_args(argv)
    store = open_corpus(table=args.table, bucket=args.bucket, cache_dir=args.cache_dir, region=args.region)
    if args.dry_run:
        if not args.table:
            raise SystemExit("--dry-run previews a projection rebuild, so it needs --table")
        backend = store.store
        before, after = backend.projection(), backend.rebuilt_projection()  # type: ignore[attr-defined]
        print(f"Dry run: {len(after.recipes)} recipes; nothing published. Attributes a rebuild would relabel:")
        for attribute, counts in attribute_changes(before, after).items():
            print(
                f"  {attribute}: {counts['changed']} changed "
                f"({counts['now_labelled']} unsure -> labelled, {counts['now_unsure']} labelled -> unsure)"
            )
        return 0
    count = store.rebuild_index()
    print(f"Indexed {count} recipes")
    return 0


def attribute_changes(before: RecipeProjection, after: RecipeProjection) -> dict[str, dict[str, int]]:
    """Per attribute, how many recipes a rebuild relabels, and how many of those move to or from `unsure`."""
    old = {entry.summary.external_id: entry.recipe_attributes.as_mapping() for entry in before.recipes}
    changes = {attribute: {"changed": 0, "now_labelled": 0, "now_unsure": 0} for attribute in ATTRIBUTE_QUESTIONS}
    for entry in after.recipes:
        new = entry.recipe_attributes.as_mapping()
        previous = old.get(entry.summary.external_id, {})
        for attribute, counts in changes.items():
            was, now = previous.get(attribute, UNSURE), new.get(attribute, UNSURE)
            if was == now:
                continue
            counts["changed"] += 1
            counts["now_labelled"] += was == UNSURE
            counts["now_unsure"] += now == UNSURE
    return changes


def _parse_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Rebuild the recipe corpus search index.")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--bucket", help="S3 recipe-cache bucket: the corpus/ prefix, or the projection with --table.")
    source.add_argument(
        "--cache-dir", type=Path, help="Local recipe cache root: corpus/, or the projection with --table."
    )
    parser.add_argument("--table", help="DynamoDB recipes table: rebuild its S3 projection (F1/#162).")
    parser.add_argument("--region", default="eu-west-2")
    parser.add_argument(
        "--dry-run", action="store_true", help="With --table: report what a rebuild would relabel; publish nothing."
    )
    return parser.parse_args(argv)


if __name__ == "__main__":
    raise SystemExit(main())
