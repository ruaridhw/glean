# backend/src/glean/receipts/service.py
from __future__ import annotations

import json
import re
import uuid
from typing import TYPE_CHECKING

import boto3

from glean.catalogue.groups import GroupId
from glean.llm import Feature, ImagePart
from glean.observability import logger, tracer
from glean.receipts.schemas import INGREDIENT_CATEGORY_FOOD_GROUPS, DescribeRequest, ScanResponse

if TYPE_CHECKING:
    from glean.llm import LLMRouter

# Built from the catalogue and the legacy category dict, not hand-copied, so the prompt text can't drift from the
# enum and Literal the response schema actually enforces.
_GROUP_LIST = ", ".join(group.value for group in GroupId)
_CATEGORY_LIST = ", ".join(INGREDIENT_CATEGORY_FOOD_GROUPS)

QUANTITY_RULES = """- One line or phrase gives one item, holding the total: "two tins of chopped tomatoes" is
  one item of 800 g
- quantity: the total amount bought on the line or in the phrase, in the unit below
- unit: "g", "ml", or "units"
  - Household goods, toiletries and cleaning are always "units", whatever size is printed: a 500 ml bottle of washing
    up liquid is 1 unit.
  - Any other thing sold by weight or volume is "g" or "ml": return the total in g or ml across all packs. A pack, bag,
    tin, bottle or loaf is not a unit: a pack of sausages is grams, and so is "1 sausages".
  - For those, a printed size always wins, converted from kg or litres where needed: "HALLOUMI 225G" bought twice is
    450 g. Food with a weight or volume printed is never "units", however many were bought.
  - With no size printed or stated, estimate the usual UK supermarket pack for that product and multiply by the
    number bought, taking the name, brand words and price as clues: "BROWN SUGAR 1.35" is 500 g.
  - "units" is otherwise only for things bought and used one at a time: eggs (a box of 6 is 6), loose onions, lemons
    and avocados.
- size_estimated: true when you estimated the size; false when it was printed or stated, or the item is counted
- unit_price: price per returned unit, the line's total price divided by quantity, estimated or not (500 g for £3.50
  is 3.50/500 = 0.007)"""

NORMALISE_SYSTEM_PROMPT = f"""You are a grocery ingredient normaliser.
Given a list of receipt line items (name, quantity, price), return structured items with:
- name: canonical lowercase ingredient name (e.g. "chicken breast", "whole milk")
{QUANTITY_RULES}
- ingredient_group: exactly one of: {_GROUP_LIST}. Choose the single best fit; use null only if genuinely none apply
- category: the older label for the same item, exactly one of: {_CATEGORY_LIST}.
  Null where none fits (household goods, baking, drinks, snacks, nuts and seeds)
- confidence: 0.0-1.0 reflecting how certain you are about the normalisation"""

# Textract reads every line of a receipt but its table of items skips some and cuts wrapped names short: on a real
# 21-item receipt it lost four items and the size of a fifth.
RECEIPT_SYSTEM_PROMPT = f"""{NORMALISE_SYSTEM_PROMPT}

The input has `items`, a table read from the receipt, and `lines`, every line of text on it in order. The table can
miss items and cut names short, so take the items from `lines` and use the table to match prices. A name can run on to
the next line. Headings, totals, savings and payment lines are not items. Where `lines` is empty, use the table."""

VISION_SYSTEM_PROMPT = f"""You are a grocery receipt scanner and ingredient normaliser.
Given an image of a grocery receipt, extract all line items and return structured items with:
- name: canonical lowercase ingredient name (e.g. "chicken breast", "whole milk")
{QUANTITY_RULES}
- ingredient_group: exactly one of: {_GROUP_LIST}. Choose the single best fit; use null only if genuinely none apply
- category: the older label for the same item, exactly one of: {_CATEGORY_LIST}.
  Null where none fits (household goods, baking, drinks, snacks, nuts and seeds)
- confidence: 0.0-1.0 reflecting how certain you are about the extraction and normalisation"""


# Two asks fit Lambda's 30 s: Textract takes about 2.5 s and a reply cut off at the limit below about 7 s.
_NORMALISE_ATTEMPTS = 2
_REPLY_TOKENS_BASE = 512
_REPLY_TOKENS_PER_LINE = 200  # a 12-line receipt's reply measured 770-1,270 tokens, about 85 a line
_REPLY_TOKENS_MAX = 8_192


def reply_token_limit(*, line_count: int) -> int:
    """How many tokens the normalised reply to *line_count* receipt lines may take.

    At the default sampling about 1 call in 6 ran away until the model's own limit, 13-67 KB over 23-159 s (replayed
    from a real receipt), past Lambda's 30 s. The limit scales with the receipt so a long one is not cut off while
    a runaway still ends within seconds.
    """
    return min(_REPLY_TOKENS_MAX, _REPLY_TOKENS_BASE + _REPLY_TOKENS_PER_LINE * line_count)


def _extract_textract_lines(textract_response: dict) -> list[dict]:
    lines = []
    for doc in textract_response.get("ExpenseDocuments", []):
        for group in doc.get("LineItemGroups", []):
            for line in group.get("LineItems", []):
                item: dict = {}
                for field in line.get("LineItemExpenseFields", []):
                    field_type = field["Type"]["Text"]
                    value = field["ValueDetection"]["Text"]
                    confidence = field["ValueDetection"]["Confidence"]
                    if field_type == "ITEM":
                        item["name"] = value
                        item["confidence"] = confidence / 100
                    elif field_type == "QUANTITY":
                        item["quantity_raw"] = value
                    elif field_type == "PRICE":
                        item["price"] = value
                if "name" in item:
                    lines.append(item)
    return lines


# Lines about how the receipt was paid, and any long or masked number (a card, a loyalty account, a phone number). They
# say nothing about the shopping, so the model is not sent them. Narrow on purpose: a line dropped here is an item lost.
_PRIVATE_LINE = re.compile(
    r"\b(?:visa|mastercard|amex|american express|maestro|contactless|auth(?:orisation)? code|merchant id|terminal id)\b"
    r"|\*{3,}|x{4,}"
    r"|(?:\d[ -]?){9,}",
    re.IGNORECASE,
)


def _extract_textract_text(textract_response: dict) -> list[str]:
    """Every line of text Textract read, in order, without the payment details."""
    return [
        block["Text"]
        for doc in textract_response.get("ExpenseDocuments", [])
        for block in doc.get("Blocks", [])
        if block["BlockType"] == "LINE" and not _PRIVATE_LINE.search(block["Text"])
    ]


@tracer.capture_method
def _scan_via_textract(image_bytes: bytes, *, llm_router: LLMRouter, aws_region: str, s3_bucket: str) -> ScanResponse:
    """OCR via AWS Textract, then normalise extracted text with the LLM."""
    s3 = boto3.client("s3", region_name=aws_region)
    s3_key = f"receipts/tmp/{uuid.uuid4()}.jpg"
    logger.info("uploading receipt to s3", extra={"key": s3_key, "bytes": len(image_bytes)})
    s3.put_object(Bucket=s3_bucket, Key=s3_key, Body=image_bytes)

    textract = boto3.client("textract", region_name=aws_region)
    try:
        textract_response = textract.analyze_expense(Document={"S3Object": {"Bucket": s3_bucket, "Name": s3_key}})
        items = _extract_textract_lines(textract_response)
        text = _extract_textract_text(textract_response)
        logger.info("textract extracted lines", extra={"count": len(items), "text_lines": len(text)})
    finally:
        s3.delete_object(Bucket=s3_bucket, Key=s3_key)

    response = normalise_receipt(items, text, llm_router=llm_router)
    logger.info("llm normalised items", extra={"count": len(response.items)})
    return response


def normalise_receipt(items: list[dict], text: list[str], *, llm_router: LLMRouter) -> ScanResponse:
    """Turn what OCR read into parsed ingredients: its table of items (name, and quantity_raw and price where read) and
    every line of text on the receipt."""
    return llm_router.invoke(
        Feature.RECEIPT_SCAN,
        ScanResponse,
        system=RECEIPT_SYSTEM_PROMPT,
        user=json.dumps({"items": items, "lines": text}, ensure_ascii=False),
        temperature=0,
        # An item takes at least two lines of text, its name and its price, unless the table already has it.
        max_tokens=reply_token_limit(line_count=max(len(items), len(text) // 2)),
        attempts=_NORMALISE_ATTEMPTS,
    )


@tracer.capture_method
def _scan_via_vision(image_bytes: bytes, *, llm_router: LLMRouter) -> ScanResponse:
    """Send the receipt image directly to a vision-capable LLM for OCR + normalisation."""
    response = llm_router.invoke(
        Feature.RECEIPT_SCAN,
        ScanResponse,
        system=VISION_SYSTEM_PROMPT,
        user=[
            "Extract and normalise all items from this receipt.",
            ImagePart(data=image_bytes, mime_type="image/jpeg"),
        ],
    )
    logger.info("vision model scanned receipt")
    return response


@tracer.capture_method
def scan_receipt(
    image_bytes: bytes,
    *,
    ocr_mode: str,
    llm_router: LLMRouter,
    aws_region: str,
    s3_bucket: str,
) -> ScanResponse:
    if ocr_mode == "vision":
        return _scan_via_vision(image_bytes, llm_router=llm_router)
    return _scan_via_textract(image_bytes, llm_router=llm_router, aws_region=aws_region, s3_bucket=s3_bucket)


@tracer.capture_method
def describe_purchase(request: DescribeRequest, *, llm_router: LLMRouter) -> ScanResponse:
    return llm_router.invoke(
        Feature.PANTRY_PURCHASE_DESCRIPTION,
        ScanResponse,
        system=NORMALISE_SYSTEM_PROMPT,
        user=f"Parse this grocery purchase description: {request.text}",
        temperature=0,
    )
