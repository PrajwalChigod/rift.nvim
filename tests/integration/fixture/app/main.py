"""Fixture module.

`requests` exists only inside the container image, so resolving it at all
proves the server is running next to the dependencies. `undefined_name` is
the one planted error the diagnostics test looks for.
"""

import requests

from app import greeting


def fetch(url: str) -> str:
    response = requests.get(url)
    return greeting() + response.text


def broken() -> str:
    return undefined_name
