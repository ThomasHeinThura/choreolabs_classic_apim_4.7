#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

bash check-tls.sh
python3 seed.py
python3 - <<'PY'
import base64
import json
import os
import time
import pathlib
import urllib.error
import urllib.request

import seed

state = pathlib.Path("state")
client = json.loads((state / "client.json").read_text())
basic = base64.b64encode(f"{client['clientId']}:{client['clientSecret']}".encode()).decode()
_, issued = seed.request("/oauth2/token", "POST", headers={"Authorization": "Basic " + basic}, form={
    "grant_type": "client_credentials",
})
token = issued["access_token"]
if len(token.split(".")) != 3:
    raise SystemExit("Expected a JWT access token")
token_file = state / "token"
token_file.write_text(token + "\n")
os.chmod(token_file, 0o600)

url = "https://api.classic.localhost:9444/echo/1.0/ping"

def invoke(authorization=None):
    headers = {} if authorization is None else {"Authorization": authorization}
    req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, context=seed.TLS, timeout=30) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, raw = error.code, error.read()
    return status, raw

for attempt in range(45):
    status, _ = invoke()
    if status not in (404, 502, 503, 504):
        break
    time.sleep(2)
if status != 401:
    raise SystemExit(f"Missing-token request returned HTTP {status}; expected 401")
print("PASS request without token is rejected (401)")

status, _ = invoke("Bearer invalid-token")
if status != 401:
    raise SystemExit(f"Invalid-token request returned HTTP {status}; expected 401")
print("PASS request with invalid token is rejected (401)")

for attempt in range(30):
    status, raw = invoke("Bearer " + token)
    if status == 200:
        break
    time.sleep(2)
if status != 200 or json.loads(raw) != {"message": "pong"}:
    raise SystemExit(f"Valid-token request returned HTTP {status}: {raw.decode('utf-8', 'replace')}")
print(f"PASS client-credentials JWT reaches {url} and returns pong (200)")
print(f"JWT saved to {token_file}")
PY
