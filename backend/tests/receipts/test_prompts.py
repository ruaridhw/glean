from __future__ import annotations

import pytest

from glean.catalogue.groups import GroupId
from glean.receipts.service import NORMALISE_SYSTEM_PROMPT, QUANTITY_RULES, VISION_SYSTEM_PROMPT


@pytest.mark.parametrize("prompt", [NORMALISE_SYSTEM_PROMPT, VISION_SYSTEM_PROMPT], ids=["describe_and_scan", "vision"])
def test_the_receipt_prompts_list_every_ingredient_group(prompt: str) -> None:
    for group in GroupId:
        assert group.value in prompt


@pytest.mark.parametrize("prompt", [NORMALISE_SYSTEM_PROMPT, VISION_SYSTEM_PROMPT], ids=["describe_and_scan", "vision"])
def test_the_receipt_prompts_ask_for_the_group_and_name_the_legacy_category(prompt: str) -> None:
    assert "- ingredient_group:" in prompt
    assert "- category:" in prompt


@pytest.mark.parametrize("prompt", [NORMALISE_SYSTEM_PROMPT, VISION_SYSTEM_PROMPT], ids=["describe_and_scan", "vision"])
@pytest.mark.parametrize(
    "rule",
    [
        "total in g or ml",
        "printed size always wins",
        "usual UK supermarket pack",
        "name, brand words and price",
        "bought and used one at a time",
        "a box of 6 is 6",
        "a pack of sausages",
        "size_estimated",
        "price per returned unit",
        "toiletries and cleaning",
        "whatever size is printed",
        "line or phrase gives one item, holding the total",
    ],
)
def test_the_receipt_prompts_ask_for_sizes(prompt: str, rule: str) -> None:
    assert rule in prompt


def test_the_receipt_prompts_share_the_quantity_rules() -> None:
    assert QUANTITY_RULES in NORMALISE_SYSTEM_PROMPT
    assert QUANTITY_RULES in VISION_SYSTEM_PROMPT
