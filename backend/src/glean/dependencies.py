import json
import urllib.request
from collections.abc import Mapping
from functools import lru_cache
from typing import Annotated, Any

import jwt  # noqa: TID251
from fastapi import Depends, HTTPException, Request, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import SecretStr

from glean.config import Settings, get_settings
from glean.decisions import DecisionClient
from glean.llm import LLMRouter
from glean.observability import logger

security = HTTPBearer(auto_error=False)


def local_auth_bypass_enabled(environ: Mapping[str, str]) -> bool:
    """True only for a backend run locally with `ENVIRONMENT=dev`. A deployed function (`AWS_LAMBDA_FUNCTION_NAME`
    set) always verifies tokens, whatever its `ENVIRONMENT`, so a dev-stage deployment is never open."""
    return environ.get("ENVIRONMENT") == "dev" and not environ.get("AWS_LAMBDA_FUNCTION_NAME")


def get_llm_router(settings: Annotated[Settings, Depends(get_settings)]) -> LLMRouter:
    return LLMRouter.from_settings(settings)


def get_decision_client(settings: Annotated[Settings, Depends(get_settings)]) -> DecisionClient:
    return _decision_client_for(settings.openrouter_api_key)


@lru_cache(maxsize=1)
def _decision_client_for(api_key: SecretStr) -> DecisionClient:
    return DecisionClient(api_key=api_key)


@lru_cache(maxsize=1)
def _get_jwks(aws_region: str, user_pool_id: str) -> dict:
    url = f"https://cognito-idp.{aws_region}.amazonaws.com/{user_pool_id}/.well-known/jwks.json"
    with urllib.request.urlopen(url, timeout=5) as resp:  # noqa: S310
        return json.loads(resp.read())


def _decode_cognito_token(token: str, key: dict, *, audience: str, issuer: str) -> dict[str, Any]:
    """The claims of an RS256 token that `key` signed, from `issuer`, in date, and naming a subject.

    Cognito access tokens, which the app sends, carry no `aud`, so the audience is checked only when a token has one.
    """
    claims = jwt.decode(
        token,
        jwt.PyJWK.from_dict(key, algorithm="RS256"),
        algorithms=["RS256"],
        issuer=issuer,
        # Both are checked below: PyJWT would require `aud`, and refuse an `iat` ahead of our clock.
        options={"require": ["sub"], "verify_aud": False, "verify_iat": False},
    )
    if "aud" in claims:
        audiences = claims["aud"] if isinstance(claims["aud"], list) else [claims["aud"]]
        if audience not in audiences or not all(isinstance(name, str) for name in audiences):
            raise jwt.InvalidAudienceError("Invalid audience")
    if "iat" in claims:
        try:
            int(claims["iat"])
        except (TypeError, ValueError) as exc:
            raise jwt.InvalidIssuedAtError("Issued-at is not a number") from exc
    # An ID token bound to an access token cannot be checked without that token.
    if "at_hash" in claims:
        raise jwt.InvalidTokenError("Unverifiable at_hash")
    return claims


def verify_cognito_token(
    request: Request,
    credentials: HTTPAuthorizationCredentials | None = Depends(security),  # noqa: B008
    settings: Settings = Depends(get_settings),  # noqa: B008
) -> str:
    if credentials is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Missing token",
        )

    token = credentials.credentials
    try:
        header = jwt.get_unverified_header(token)
        kid = header.get("kid")

        jwks = _get_jwks(settings.aws_region, settings.cognito_user_pool_id)
        key = next((k for k in jwks["keys"] if k["kid"] == kid), None)
        if key is None:
            _get_jwks.cache_clear()
            jwks = _get_jwks(settings.aws_region, settings.cognito_user_pool_id)
            key = next((k for k in jwks["keys"] if k["kid"] == kid), None)
        if key is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Unknown signing key",
            )

        payload = _decode_cognito_token(
            token,
            key,
            audience=settings.cognito_app_client_id,
            issuer=f"https://cognito-idp.{settings.aws_region}.amazonaws.com/{settings.cognito_user_pool_id}",
        )
        user_sub: str = payload["sub"]
        request.state.user_sub = user_sub
        return user_sub

    except jwt.PyJWTError as exc:
        logger.info("Token refused", extra={"reason": type(exc).__name__})
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid token",
        ) from exc
