"""GitHub webhook relay for the private Jenkins (Cloud Run, Direct VPC egress into cimb-ci-vpc).

GitHub -> POST https://<relay>/github     one URL and one secret for every repository
  1. X-Hub-Signature-256 must be the HMAC-SHA256 of the raw body with the webhook secret.
     A wrong or missing signature -> 401, nothing is forwarded.
  2. "ping" (sent when a webhook is created) -> 200, nothing is forwarded.
  3. repository.full_name -> the Jenkins jobs of that repository (routes.json).
     A repository that is not in routes.json -> 202 "ignored".
  4. The same body and the X-GitHub-* headers go to every job of the repository:
     <JENKINS_URL>/generic-webhook-trigger/invoke?token=<job>&<route query>
     All jobs answered 2xx -> 200. Else -> 502, so GitHub shows the delivery as failed.
The query string that GitHub sends is ignored: the signature covers the body only, so only
routes.json decides which job runs, and with which values (for example appName).

Settings: WEBHOOK_SECRET (Secret Manager), JENKINS_URL (http://10.60.0.2:8080),
ROUTES_FILE (default: routes.json next to this file).
"""

import hashlib
import hmac
import json
import logging
import os
import sys
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlencode

import httpx
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route

MAX_BODY_BYTES = 5 * 1024 * 1024
FORWARDED_HEADERS = ("X-GitHub-Event", "X-GitHub-Delivery", "X-GitHub-Hook-ID")
TRIGGER_PATH = "/generic-webhook-trigger/invoke"

log = logging.getLogger("relay")


@dataclass(frozen=True)
class JobRoute:
    job: str
    query: Mapping[str, str]

    def url(self, jenkins_url: str) -> str:
        query = urlencode({"token": self.job, **self.query})
        return f"{jenkins_url.rstrip('/')}{TRIGGER_PATH}?{query}"


@dataclass(frozen=True)
class Config:
    secret: bytes
    jenkins_url: str
    routes: Mapping[str, list[JobRoute]]  # lower-case owner/name -> jobs

    @classmethod
    def from_env(cls, environ: Mapping[str, str] = os.environ) -> "Config":
        secret = environ.get("WEBHOOK_SECRET", "")
        jenkins_url = environ.get("JENKINS_URL", "")
        if len(secret) < 20 or not jenkins_url:
            raise ValueError("WEBHOOK_SECRET (20+ characters) and JENKINS_URL are required")
        routes_file = Path(environ.get("ROUTES_FILE", Path(__file__).with_name("routes.json")))
        return cls(secret.encode(), jenkins_url, load_routes(routes_file))


def load_routes(path: Path) -> dict[str, list[JobRoute]]:
    data = json.loads(path.read_text())
    return {
        repo.lower(): [JobRoute(r["job"], r.get("query", {})) for r in jobs]
        for repo, jobs in data.items()
        if not repo.startswith("_")
    }


def signature_ok(secret: bytes, body: bytes, header: str | None) -> bool:
    if not header or not header.startswith("sha256="):
        return False
    expected = hmac.new(secret, body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, header.removeprefix("sha256="))


def create_app(config: Config, http: httpx.AsyncClient | None = None) -> Starlette:
    client = http or httpx.AsyncClient(timeout=8)

    async def github(request: Request) -> JSONResponse:
        delivery = request.headers.get("X-GitHub-Delivery", "-")
        event = request.headers.get("X-GitHub-Event", "")
        if int(request.headers.get("Content-Length") or 0) > MAX_BODY_BYTES:
            return _answer(413, "body too large", delivery=delivery)
        body = await request.body()
        if len(body) > MAX_BODY_BYTES:
            return _answer(413, "body too large", delivery=delivery)
        if not signature_ok(config.secret, body, request.headers.get("X-Hub-Signature-256")):
            return _answer(401, "bad signature", delivery=delivery, event=event)
        if event == "ping":
            return _answer(200, "pong", delivery=delivery)
        try:
            repo = str(json.loads(body)["repository"]["full_name"]).lower()
        except (ValueError, KeyError, TypeError):
            return _answer(400, "no repository.full_name in the body", delivery=delivery)
        jobs = config.routes.get(repo)
        if not jobs:
            return _answer(
                202,
                "ignored: repository not in routes.json",
                delivery=delivery,
                repo=repo,
                event=event,
            )

        headers = {"Content-Type": "application/json"}
        headers |= {h: request.headers[h] for h in FORWARDED_HEADERS if h in request.headers}
        results = {}
        for route in jobs:
            try:
                response = await client.post(
                    route.url(config.jenkins_url), content=body, headers=headers
                )
                results[route.job] = response.status_code
            except httpx.HTTPError as error:
                results[route.job] = f"unreachable: {type(error).__name__}"
        ok = all(isinstance(code, int) and 200 <= code < 300 for code in results.values())
        return _answer(
            200 if ok else 502,
            "forwarded" if ok else "Jenkins did not accept all",
            delivery=delivery,
            repo=repo,
            event=event,
            jenkins=results,
        )

    async def health(_: Request) -> JSONResponse:  # not /healthz: Cloud Run reserves it
        return JSONResponse({"status": "ok"})

    return Starlette(
        routes=[
            Route("/github", github, methods=["POST"]),
            Route("/health", health, methods=["GET"]),
        ]
    )


def _answer(status: int, message: str, **fields) -> JSONResponse:
    """Log one line (Cloud Logging reads JSON) and answer GitHub. Never logs the body."""
    entry = {
        "severity": "INFO" if status < 400 else "WARNING",
        "message": message,
        "status": status,
        **fields,
    }
    print(json.dumps(entry), file=sys.stdout, flush=True)
    return JSONResponse(
        {"message": message, **{k: v for k, v in fields.items() if k != "delivery"}},
        status_code=status,
    )


def main() -> Starlette:  # uvicorn --factory relay:main
    return create_app(Config.from_env())
