#!/usr/bin/env python3
"""Create and publish the Echo API and a subscribed client-credentials app."""
import base64
import json
import os
import pathlib
import ssl
import urllib.error
import urllib.parse
import urllib.request
import uuid
os.umask(0o077)

ROOT = pathlib.Path(__file__).resolve().parent
STATE = ROOT / "state"
HOST = "classic.localhost:9444"
BASE = f"https://{HOST}"
ADMIN = "admin"


def load_env():
    values = {}
    for line in (ROOT / ".env").read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip().strip("\"'")
    return values


ENV = load_env()
PASSWORD = ENV.get("APIM_ADMIN_PASSWORD")
if not PASSWORD:
    raise SystemExit("APIM_ADMIN_PASSWORD is missing from .env")
CA = STATE / "nginx" / "ca.crt"
if not CA.is_file():
    raise SystemExit(f"Missing local TLS CA: {CA}")
TLS = ssl.create_default_context(cafile=str(CA))


def request(path, method="GET", data=None, headers=None, form=None, file=None):
    headers = dict(headers or {})
    body = None
    if form is not None:
        body = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif file is not None:
        boundary = "----classic" + uuid.uuid4().hex
        payload = ("--" + boundary + '\r\nContent-Disposition: form-data; name="file"; filename="echo.json"\r\n'
                   "Content-Type: application/json\r\n\r\n").encode() + file + (
            "\r\n--" + boundary + '\r\nContent-Disposition: form-data; name="additionalProperties"\r\n\r\n'
            + json.dumps(data) + "\r\n--" + boundary + "--\r\n").encode()
        body = payload
        headers["Content-Type"] = "multipart/form-data; boundary=" + boundary
    elif data is not None:
        body = json.dumps(data).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE + path, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, context=TLS, timeout=60) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, raw = error.code, error.read()
    text = raw.decode("utf-8", "replace")
    try:
        result = json.loads(text) if text else {}
    except json.JSONDecodeError:
        result = text
    if status >= 400:
        message = result.get("description", result.get("message")) if isinstance(result, dict) else "non-JSON response"
        raise RuntimeError(f"{method} {path} returned HTTP {status}: {message}")
    return status, result


def main():
    admin = "Basic " + base64.b64encode(f"{ADMIN}:{PASSWORD}".encode()).decode()
    auth = {"Authorization": admin}
    client_name = "classic-seed"
    registration = STATE / "registration.json"
    if registration.exists():
        client = json.loads(registration.read_text())
    else:
        status, client = request("/client-registration/v0.17/register", "POST", {
            "callbackUrl": "https://classic.localhost:9444",
            "clientName": client_name,
            "owner": ADMIN,
            "grantType": "password client_credentials",
            "saasApp": True,
        }, auth)
        if status not in (200, 201):
            raise RuntimeError(f"DCR registration returned HTTP {status}")
        registration.write_text(json.dumps(client))
    basic = "Basic " + base64.b64encode((client["clientId"] + ":" + client["clientSecret"]).encode()).decode()
    _, token = request("/oauth2/token", "POST", headers={"Authorization": basic}, form={
        "grant_type": "password", "username": ADMIN, "password": PASSWORD,
        "scope": "apim:api_create apim:api_view apim:api_publish apim:app_manage apim:subscribe",
    })
    bearer = {"Authorization": "Bearer " + token["access_token"]}

    spec = json.dumps({
        "openapi": "3.0.1",
        "info": {"title": "Echo", "version": "1.0", "description": "Local APIM routing check"},
        "servers": [{"url": "https://localhost:18443"}],
        "paths": {"/ping": {"get": {"operationId": "ping", "responses": {"200": {"description": "pong"}}}}},
    }).encode()
    pub = "/api/am/publisher/v4/apis"
    dev = "/api/am/devportal/v3"
    target = STATE / "client.json"
    if target.exists():
        _, api = request(pub + "/" + json.loads(target.read_text())["apiId"], headers=bearer)
    else:
        _, found = request(pub, headers=bearer)
        api = next((a for a in found["list"] if a["name"] == "Echo" and a["version"] == "1.0"), None)
    if not api:
        _, api = request(pub + "/import-openapi", "POST", {
            "name": "Echo", "context": "/echo", "version": "1.0", "type": "HTTP",
            "transport": ["https"], "policies": ["Unlimited"],
            "endpointConfig": {"endpoint_type": "http", "production_endpoints": {"url": "https://localhost:18443"}},
        }, bearer, file=spec)
    api_id = api["id"]
    rev = f"{pub}/{api_id}/revisions"
    _, revisions = request(rev, headers=bearer)
    if revisions["list"]:
        revision = revisions["list"][0]
    else:
        _, revision = request(rev, "POST", {"description": "Local Echo deployment"}, bearer)
    if not revision.get("deploymentInfo"):
        request(f"{pub}/{api_id}/deploy-revision?revisionId={revision['id']}", "POST",
                [{"name": "Default", "vhost": "api.classic.localhost", "displayOnDevportal": True}], bearer)
    if api.get("lifeCycleStatus") != "PUBLISHED":
        request(f"{pub}/change-lifecycle?action=Publish&apiId={api_id}", "POST", headers=bearer)

    _, apps = request(dev + "/applications", headers=bearer)
    app = next((a for a in apps["list"] if a["name"] == "ClassicEcho"), None)
    if not app:
        _, app = request(dev + "/applications", "POST", {
            "name": "ClassicEcho", "throttlingPolicy": "Unlimited", "tokenType": "JWT",
        }, bearer)
    app_id = app["applicationId"]
    _, subs = request(f"{dev}/subscriptions?applicationId={app_id}", headers=bearer)
    if not any(sub["apiId"] == api_id for sub in subs["list"]):
        request(dev + "/subscriptions", "POST", {
            "apiId": api_id, "applicationId": app_id, "throttlingPolicy": "Unlimited",
        }, bearer)
    if not target.exists() or json.loads(target.read_text())["applicationId"] != app_id:
        _, keys = request(f"{dev}/applications/{app_id}/generate-keys", "POST", {
            "keyType": "PRODUCTION", "grantTypesToBeSupported": ["client_credentials"],
        }, bearer)
        target.write_text(json.dumps({"apiId": api_id, "applicationId": app_id,
            "clientId": keys["consumerKey"], "clientSecret": keys["consumerSecret"]}))
    print("Echo API and ClassicEcho subscription configured.")


if __name__ == "__main__":
    main()
