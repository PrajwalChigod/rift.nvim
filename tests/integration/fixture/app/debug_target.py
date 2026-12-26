"""What the debugging suite launches. The request fails on purpose: no network."""

import requests

from app.main import fetch

try:
    fetch("http://127.0.0.1:1")
except requests.ConnectionError:
    print("done")
