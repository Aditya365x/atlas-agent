"""Password hashing (bcrypt), stateless JWT auth and Google ID-token verification."""

from datetime import UTC, datetime, timedelta
from typing import Any

import bcrypt
import jwt
from fastapi import Depends, HTTPException, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy.ext.asyncio import AsyncSession

from app.config import get_settings
from app.db import get_session
from app.models import User

_bearer = HTTPBearer(auto_error=False)

NO_PASSWORD = "!"  # stored instead of a hash for Google-only accounts; never matches any password
GOOGLE_ISSUERS = ("accounts.google.com", "https://accounts.google.com")
GOOGLE_CERTS_URL = "https://www.googleapis.com/oauth2/v3/certs"
_google_jwks: jwt.PyJWKClient | None = None


def _google_keys() -> jwt.PyJWKClient:
    """Google's public signing keys, fetched once and cached (they rotate; unknown key ids trigger a refetch)."""
    global _google_jwks
    if _google_jwks is None:
        _google_jwks = jwt.PyJWKClient(GOOGLE_CERTS_URL, cache_keys=True, lifespan=3600, timeout=10)
    return _google_jwks


def verify_google_id_token(token: str, client_id: str) -> dict[str, Any]:
    """Verify a Google ID token as Google requires: signed by Google, issued for *our* client id, by Google's
    issuer, not expired, for a verified email. Returns the claims. Blocking (key fetch): call in a thread."""
    invalid = HTTPException(status.HTTP_401_UNAUTHORIZED, "Google sign-in could not be verified")
    try:
        key = _google_keys().get_signing_key_from_jwt(token).key
        claims = jwt.decode(
            token,
            key,
            algorithms=["RS256"],
            audience=client_id,
            options={"require": ["exp", "iat", "iss", "aud", "sub"]},
            leeway=30,
        )
    except jwt.PyJWKClientConnectionError as e:
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "Cannot reach Google to verify sign-in. Try again.") from e
    except jwt.PyJWTError as e:
        raise invalid from e
    if claims.get("iss") not in GOOGLE_ISSUERS:
        raise invalid
    if not claims.get("email") or claims.get("email_verified") is not True:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Your Google account's email address is not verified")
    return claims


def hash_password(password: str) -> str:
    return bcrypt.hashpw(password.encode(), bcrypt.gensalt(rounds=12)).decode()


def verify_password(password: str, hashed: str) -> bool:
    try:
        return bcrypt.checkpw(password.encode(), hashed.encode())
    except ValueError:
        return False


def create_token(user_id: str) -> str:
    s = get_settings()
    now = datetime.now(UTC)
    payload = {"sub": user_id, "iat": now, "exp": now + timedelta(minutes=s.jwt_ttl_minutes)}
    return jwt.encode(payload, s.jwt_secret, algorithm="HS256")


def decode_token(token: str) -> str:
    try:
        return jwt.decode(token, get_settings().jwt_secret, algorithms=["HS256"])["sub"]
    except jwt.PyJWTError as e:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Invalid or expired token") from e


async def current_user(
    creds: HTTPAuthorizationCredentials | None = Depends(_bearer),
    session: AsyncSession = Depends(get_session),
) -> User:
    if creds is None:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Missing bearer token")
    user = await session.get(User, decode_token(creds.credentials))
    if user is None:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "User not found")
    return user
