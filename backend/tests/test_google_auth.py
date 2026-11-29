"""Sign in with Google: ID-token verification and account linking, with real RS256 tokens from a throwaway key."""

import time

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa

from app import security
from app.config import get_settings
from tests.conftest import signup

CLIENT_ID = "1234-test.apps.googleusercontent.com"
GOOGLE_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)
OTHER_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)


class _SigningKey:
    key = GOOGLE_KEY.public_key()


class _FakeJWKS:
    def get_signing_key_from_jwt(self, token):
        return _SigningKey()


@pytest.fixture(autouse=True)
def google(monkeypatch):
    monkeypatch.setenv("GOOGLE_CLIENT_ID", CLIENT_ID)
    get_settings.cache_clear()
    monkeypatch.setattr(security, "_google_keys", lambda: _FakeJWKS())


def id_token(sub="g-111", email="asha@gmail.com", key=GOOGLE_KEY, **overrides) -> str:
    now = int(time.time())
    claims = {
        "iss": "https://accounts.google.com",
        "aud": CLIENT_ID,
        "sub": sub,
        "email": email,
        "email_verified": True,
        "iat": now,
        "exp": now + 600,
        **overrides,
    }
    return jwt.encode(claims, key, algorithm="RS256", headers={"kid": "test"})


async def google_login(client, token):
    return await client.post("/v1/auth/google", json={"credential": token})


async def test_new_google_user_signs_in_and_keeps_one_account(client):
    first = await google_login(client, id_token())
    assert first.status_code == 200, first.text
    h = {"Authorization": f"Bearer {first.json()['access_token']}"}
    assert (await client.get("/v1/me", headers=h)).json()["email"] == "asha@gmail.com"
    again = await google_login(client, id_token())
    assert again.json()["user_id"] == first.json()["user_id"]  # same Google account -> same Atlas account
    pw = await client.post("/v1/auth/login", json={"email": "asha@gmail.com", "password": "anything-at-all"})
    assert pw.status_code == 401 and "Google" in pw.json()["detail"]  # Google-only accounts have no password


@pytest.mark.parametrize(
    "token",
    [
        id_token(aud="someone-elses-client-id"),  # issued for another app
        id_token(exp=int(time.time()) - 3600),  # expired
        id_token(iss="https://evil.example.com"),  # not Google
        id_token(email_verified=False),  # unverified address
        id_token(key=OTHER_KEY),  # forged signature
    ],
    ids=["wrong-audience", "expired", "wrong-issuer", "unverified-email", "forged-signature"],
)
async def test_untrusted_tokens_are_rejected(client, token):
    r = await google_login(client, token)
    assert r.status_code == 401, r.text
    assert (await client.post("/v1/auth/login", json={"email": "asha@gmail.com", "password": "x" * 8})).status_code == 401


async def test_existing_password_account_is_linked_and_its_password_retired(client):
    h = await signup(client, email="asha@gmail.com", password="pre-registered-pw")
    run = (await client.post("/v1/runs", json={"message": "hello"}, headers=h)).json()

    r = await google_login(client, id_token())
    assert r.status_code == 200
    gh = {"Authorization": f"Bearer {r.json()['access_token']}"}
    convs = (await client.get("/v1/conversations", headers=gh)).json()
    assert [c["id"] for c in convs] == [run["conversation_id"]]  # same account, history kept
    # whoever set the password never proved they own the address: that password no longer works
    old = await client.post("/v1/auth/login", json={"email": "asha@gmail.com", "password": "pre-registered-pw"})
    assert old.status_code == 401


async def test_email_linked_to_another_google_account_is_refused(client):
    assert (await google_login(client, id_token(sub="g-111"))).status_code == 200
    assert (await google_login(client, id_token(sub="g-999"))).status_code == 409


async def test_google_login_is_off_without_a_client_id(client, monkeypatch):
    monkeypatch.delenv("GOOGLE_CLIENT_ID")
    get_settings.cache_clear()
    assert (await google_login(client, id_token())).status_code == 404
    assert (await client.get("/v1/info")).json()["google_client_id"] is None


async def test_info_tells_the_ui_which_client_id_to_use(client):
    info = (await client.get("/v1/info")).json()
    assert info["google_client_id"] == CLIENT_ID and info["password_login"] is True


async def test_google_only_mode_switches_off_email_sign_in(client, monkeypatch):
    monkeypatch.setenv("PASSWORD_LOGIN", "false")
    get_settings.cache_clear()
    creds = {"email": "asha@gmail.com", "password": "supersecret1"}
    assert (await client.post("/v1/auth/register", json=creds)).status_code == 403
    assert (await client.post("/v1/auth/login", json=creds)).status_code == 403
    assert (await client.get("/v1/info")).json()["password_login"] is False
    assert (await google_login(client, id_token())).status_code == 200  # Google still works
