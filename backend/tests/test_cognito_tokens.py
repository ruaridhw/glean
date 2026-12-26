"""Cognito token verification against real RS256 tokens signed with a generated key.

Tokens are assembled here with `cryptography` alone, so these tests do not depend on the JWT library under them.
"""

import base64
import hashlib
import hmac
import io
import json
import time
import urllib.request
from typing import Any

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from fastapi import Depends, FastAPI
from fastapi.testclient import TestClient

from glean import dependencies
from glean.config import Settings, get_settings

REGION = "eu-west-2"
POOL = "eu-west-2_testpool"
CLIENT_ID = "app-client-id"
ISSUER = f"https://cognito-idp.{REGION}.amazonaws.com/{POOL}"

KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)
OTHER_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def jwk(key: rsa.RSAPrivateKey, kid: str) -> dict[str, str]:
    numbers = key.public_key().public_numbers()
    return {
        "kty": "RSA",
        "alg": "RS256",
        "use": "sig",
        "kid": kid,
        "n": b64(numbers.n.to_bytes((numbers.n.bit_length() + 7) // 8, "big")),
        "e": b64(numbers.e.to_bytes((numbers.e.bit_length() + 7) // 8, "big")),
    }


def claims(**changes: Any) -> dict[str, Any]:
    """An ID token's claims; a value of None drops the claim."""
    now = int(time.time())
    merged = {"sub": "user-1", "aud": CLIENT_ID, "iss": ISSUER, "iat": now, "exp": now + 3600, **changes}
    return {name: value for name, value in merged.items() if value is not None}


def signing_input(header: dict[str, Any], payload: dict[str, Any]) -> str:
    return f"{b64(json.dumps(header).encode())}.{b64(json.dumps(payload).encode())}"


def token(payload: dict[str, Any], key: rsa.RSAPrivateKey = KEY, kid: str = "kid-1") -> str:
    head = signing_input({"alg": "RS256", "kid": kid}, payload)
    return f"{head}.{b64(key.sign(head.encode(), padding.PKCS1v15(), hashes.SHA256()))}"


@pytest.fixture
def jwks(monkeypatch: pytest.MonkeyPatch):
    """The key sets Cognito serves, one per fetch (the last repeats). `fetches` records each request."""

    class Jwks:
        def __init__(self) -> None:
            self.served = [[jwk(KEY, "kid-1")]]
            self.fetches: list[str] = []

        def urlopen(self, url: str, timeout: float) -> io.BytesIO:
            keys = self.served[min(len(self.fetches), len(self.served) - 1)]
            self.fetches.append(url)
            return io.BytesIO(json.dumps({"keys": keys}).encode())

    served = Jwks()
    monkeypatch.setattr(urllib.request, "urlopen", served.urlopen)
    dependencies._get_jwks.cache_clear()
    yield served
    dependencies._get_jwks.cache_clear()


@pytest.fixture
def get(jwks):
    app = FastAPI()

    @app.get("/me")
    def me(sub: str = Depends(dependencies.verify_cognito_token)) -> str:
        return sub

    settings = Settings.model_construct(aws_region=REGION, cognito_user_pool_id=POOL, cognito_app_client_id=CLIENT_ID)
    app.dependency_overrides[get_settings] = lambda: settings
    client = TestClient(app, raise_server_exceptions=False)

    def call(bearer: str | None):
        headers = {} if bearer is None else {"Authorization": f"Bearer {bearer}"}
        return client.get("/me", headers=headers)

    return call


def assert_refused(response, detail: str = "Invalid token") -> None:
    assert response.status_code == 401
    assert response.json() == {"detail": detail}


@pytest.mark.parametrize(
    "payload",
    [
        pytest.param(claims(), id="id-token"),
        # A Cognito access token, which is what the app sends, names its client in `client_id` and has no `aud`.
        pytest.param(claims(aud=None, client_id=CLIENT_ID), id="access-token"),
        pytest.param(claims(aud=["someone-else", CLIENT_ID]), id="audience-list"),
        pytest.param(claims(exp=None), id="no-expiry"),
        # The issuer's clock may run ahead of ours.
        pytest.param(claims(iat=int(time.time()) + 120), id="issued-slightly-in-the-future"),
    ],
)
def test_valid_tokens_are_accepted(get, payload) -> None:
    response = get(token(payload))
    assert (response.status_code, response.json()) == (200, "user-1")


@pytest.mark.parametrize(
    "changes",
    [
        pytest.param({"exp": int(time.time()) - 60}, id="expired"),
        pytest.param({"nbf": int(time.time()) + 86_400}, id="not-yet-valid"),
        pytest.param({"aud": "someone-else"}, id="wrong-audience"),
        pytest.param({"aud": ""}, id="empty-audience"),
        pytest.param({"aud": [CLIENT_ID, 1]}, id="malformed-audience"),
        pytest.param({"iss": "https://evil.example"}, id="wrong-issuer"),
        pytest.param({"iss": None}, id="no-issuer"),
        pytest.param({"sub": None}, id="no-subject"),
        pytest.param({"sub": 42}, id="subject-not-a-string"),
        pytest.param({"jti": 42}, id="token-id-not-a-string"),
        pytest.param({"iat": "yesterday"}, id="issued-at-not-a-number"),
        pytest.param({"at_hash": "abc"}, id="at-hash-without-access-token"),
    ],
)
def test_bad_claims_are_refused(get, changes) -> None:
    assert_refused(get(token(claims(**changes))))


def test_no_token_is_refused(get) -> None:
    assert_refused(get(None), "Missing token")


@pytest.mark.parametrize("bearer", ["not-a-token", "a.b.c", "eyJhbGciOiJSUzI1NiJ9..", "W10.e30.sig"])
def test_malformed_tokens_are_refused(get, bearer) -> None:
    response = get(bearer)
    assert response.status_code == 401
    assert response.json()["detail"] in {"Invalid token", "Unknown signing key"}


def test_a_token_signed_by_another_key_is_refused(get) -> None:
    assert_refused(get(token(claims(), key=OTHER_KEY)))


def test_an_unsigned_token_is_refused(get) -> None:
    assert_refused(get(signing_input({"alg": "none", "kid": "kid-1"}, claims()) + "."))


@pytest.mark.parametrize("form", ["pem", "jwk"])
def test_a_token_signed_with_the_public_key_as_an_hmac_secret_is_refused(get, form) -> None:
    secret = (
        KEY.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
        if form == "pem"
        else json.dumps(jwk(KEY, "kid-1")).encode()
    )
    head = signing_input({"alg": "HS256", "kid": "kid-1"}, claims())
    assert_refused(get(f"{head}.{b64(hmac.new(secret, head.encode(), hashlib.sha256).digest())}"))


def test_the_key_set_is_fetched_once_and_cached(get, jwks) -> None:
    for _ in range(3):
        assert get(token(claims())).status_code == 200
    assert jwks.fetches == [f"{ISSUER}/.well-known/jwks.json"]


def test_an_unknown_kid_refreshes_the_key_set_and_is_then_accepted(get, jwks) -> None:
    jwks.served = [[jwk(KEY, "kid-1")], [jwk(OTHER_KEY, "kid-2")]]
    assert get(token(claims())).status_code == 200

    assert get(token(claims(), key=OTHER_KEY, kid="kid-2")).status_code == 200
    assert len(jwks.fetches) == 2


def test_a_kid_still_unknown_after_one_refresh_is_refused(get, jwks) -> None:
    assert get(token(claims())).status_code == 200

    assert_refused(get(token(claims(), kid="kid-9")), "Unknown signing key")
    assert len(jwks.fetches) == 2
