"""Settings parsing: database URLs exactly as hosting providers hand them out."""

import pytest

from app.config import Settings


@pytest.mark.parametrize(
    ("given", "expected"),
    [
        # Neon: libpq options asyncpg does not understand are dropped, sslmode becomes ssl
        (
            "postgresql://u:p@ep-x.aws.neon.tech/neondb?sslmode=require&channel_binding=require",
            "postgresql+asyncpg://u:p@ep-x.aws.neon.tech/neondb?ssl=require",
        ),
        ("postgres://u:p@host/db?channel_binding=require", "postgresql+asyncpg://u:p@host/db"),  # Render/Heroku style
        ("postgresql+asyncpg://u:p@host:5432/db", "postgresql+asyncpg://u:p@host:5432/db"),  # already async
        ("sqlite+aiosqlite:///./atlas.db", "sqlite+aiosqlite:///./atlas.db"),
    ],
)
def test_database_url_is_normalised_for_asyncpg(given, expected):
    assert Settings(database_url=given).database_url == expected
