"""The relay against a fake Jenkins."""

import hashlib
import hmac
import json
from pathlib import Path

import httpx
import pytest
from starlette.testclient import TestClient

from relay import Config, create_app, load_routes, signature_ok

SECRET = b"s" * 32
ROUTES = load_routes(Path(__file__).parent.parent / "routes.json")
PUSH = {"ref": "refs/tags/1.2.0-dev", "repository": {"full_name": "rdxtremeity-1/Greeter-Agent"}}


class FakeJenkins:
    def __init__(self, status: int = 200, fail: bool = False) -> None:
        self.requests: list[httpx.Request] = []
        self.status, self.fail = status, fail
        self.client = httpx.AsyncClient(transport=httpx.MockTransport(self._handle))

    def _handle(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if self.fail:
            raise httpx.ConnectError("no route")
        return httpx.Response(self.status, json={"jobs": {}})


def sign(body: bytes, secret: bytes = SECRET) -> str:
    return "sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest()


def post(jenkins: FakeJenkins, payload, *, event="push", signature=None, url="/github"):
    body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    app = create_app(Config(SECRET, "http://10.60.0.2:8080", ROUTES), jenkins.client)
    headers = {
        "X-GitHub-Event": event,
        "X-GitHub-Delivery": "d-1",
        "Content-Type": "application/json",
    }
    if signature is not False:
        headers["X-Hub-Signature-256"] = signature or sign(body)
    return TestClient(app).post(url, content=body, headers=headers)


def test_signed_push_goes_to_every_job_of_the_repository():
    jenkins = FakeJenkins()
    response = post(jenkins, PUSH, url="/github?token=terraform-agents&appName=evil")
    assert response.status_code == 200
    assert [str(r.url) for r in jenkins.requests] == [
        "http://10.60.0.2:8080/generic-webhook-trigger/invoke?token=cloudrun-service-build-dev&appName=aix-agent-greeter2",
        "http://10.60.0.2:8080/generic-webhook-trigger/invoke?token=cloudrun-service-build-prod&appName=aix-agent-greeter2",
    ]  # the query GitHub sent is ignored
    first = jenkins.requests[0]
    assert json.loads(first.content) == PUSH
    assert first.headers["X-GitHub-Event"] == "push"
    assert first.headers["X-GitHub-Delivery"] == "d-1"
    assert "X-Hub-Signature-256" not in first.headers
    assert response.json()["jenkins"] == {
        "cloudrun-service-build-dev": 200,
        "cloudrun-service-build-prod": 200,
    }


@pytest.mark.parametrize("signature", [False, "sha256=" + "0" * 64, "sha1=abc"])
def test_missing_or_wrong_signature_is_refused(signature):
    jenkins = FakeJenkins()
    assert post(jenkins, PUSH, signature=signature).status_code == 401
    assert jenkins.requests == []


def test_signature_with_another_secret_is_refused():
    body = json.dumps(PUSH).encode()
    jenkins = FakeJenkins()
    assert post(jenkins, body, signature=sign(body, b"x" * 32)).status_code == 401
    assert jenkins.requests == []


def test_ping_is_answered_and_not_forwarded():
    jenkins = FakeJenkins()
    response = post(jenkins, {"zen": "hi", "repository": PUSH["repository"]}, event="ping")
    assert (response.status_code, response.json()["message"]) == (200, "pong")
    assert jenkins.requests == []


def test_unknown_repository_is_ignored():
    jenkins = FakeJenkins()
    response = post(jenkins, {"repository": {"full_name": "someone/else"}})
    assert response.status_code == 202
    assert jenkins.requests == []


def test_body_without_repository_is_a_bad_request():
    assert post(FakeJenkins(), {"hello": 1}).status_code == 400
    assert post(FakeJenkins(), b"not json").status_code == 400


def test_jenkins_refusal_or_outage_is_502():
    payload = {"repository": {"full_name": "rdxtremeity-1/cloudrun-athena-dev"}}
    response = post(FakeJenkins(status=404), payload)
    assert response.status_code == 502
    assert response.json()["jenkins"] == {"cloudrun-deploy-dev": 404}
    response = post(FakeJenkins(fail=True), payload)
    assert response.status_code == 502
    assert response.json()["jenkins"] == {"cloudrun-deploy-dev": "unreachable: ConnectError"}


def test_large_body_is_refused():
    big = json.dumps({"repository": PUSH["repository"], "x": "a" * (5 * 1024 * 1024)}).encode()
    assert post(FakeJenkins(), big).status_code == 413


def test_routes_cover_every_pipeline_repository():
    assert set(ROUTES) == {
        "rdxtremeity-1/greeter-agent",
        "rdxtremeity-1/ofin-agent",
        "rdxtremeity-1/cloudrun-athena-dev",
        "rdxtremeity-1/cloudrun-athena-prod",
        "rdxtremeity-1/aix-terraform-agents",
    }


def test_short_secret_is_refused_at_start():
    with pytest.raises(ValueError):
        Config.from_env({"WEBHOOK_SECRET": "short", "JENKINS_URL": "http://j"})


def test_signature_helper():
    assert signature_ok(SECRET, b"x", sign(b"x"))
    assert not signature_ok(SECRET, b"x", None)


def test_health_answers_on_a_path_cloud_run_does_not_reserve():
    app = create_app(Config(SECRET, "http://j", ROUTES), FakeJenkins().client)
    assert TestClient(app).get("/health").json() == {"status": "ok"}
