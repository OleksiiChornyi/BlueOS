import sys
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent))
_saved = sys.modules.pop("main", None)

import main as auth

if _saved is not None:
    sys.modules["main"] = _saved
else:
    sys.modules.pop("main", None)

REMOTE_CLIENT = {"X-Real-IP": "192.168.2.10", "X-Server-Addr": "192.168.2.2"}
ACCOUNT = {"username": "operator", "password": "secret-password"}


@pytest.fixture(name="client")
def fixture_client(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> TestClient:
    monkeypatch.setattr(auth, "HASH_ITERATIONS", 1000)
    monkeypatch.setattr(auth, "authenticator", auth.Authenticator(tmp_path))
    return TestClient(auth.app, headers=REMOTE_CLIENT)


def create_account(client: TestClient) -> str:
    response = client.post("/v1.0/setup", json=ACCOUNT)
    assert response.status_code == 200
    return response.cookies[auth.COOKIE_NAME]


def test_password_hash() -> None:
    password_hash = auth.hash_password("secret-password")
    assert auth.verify_password("secret-password", password_hash)
    assert not auth.verify_password("wrong-password", password_hash)
    for invalid in ("", "plain", "md5$1$00$00", f"{auth.HASH_ALGORITHM}$x$00$00", f"{auth.HASH_ALGORITHM}$1$zz$00"):
        assert not auth.verify_password("secret-password", invalid)


@pytest.mark.parametrize(
    "client_address, server_address, trusted",
    [
        ("127.0.0.1", "127.0.0.1", True),
        ("::1", "::1", True),
        ("192.168.2.2", "192.168.2.2", True),
        ("172.17.0.5", "172.17.0.1", True),
        ("172.17.0.5", "192.168.2.2", False),
        ("192.168.2.10", "192.168.2.2", False),
        (None, "192.168.2.2", False),
        ("not-an-address", "192.168.2.2", False),
    ],
)
def test_trusted_clients(client_address: str | None, server_address: str, trusted: bool) -> None:
    assert auth.is_trusted_client(client_address, server_address) == trusted


def test_account_setup(client: TestClient) -> None:
    assert client.get("/v1.0/status").json() == {
        "enabled": True,
        "configured": False,
        "authenticated": False,
        "username": None,
    }
    assert client.get("/verify").status_code == 401
    assert client.post("/v1.0/setup", json={**ACCOUNT, "password": "short"}).status_code == 422

    create_account(client)

    assert client.get("/verify").status_code == 204
    assert client.get("/v1.0/status").json()["username"] == "operator"
    assert client.post("/v1.0/setup", json=ACCOUNT).status_code == 409


def test_login_and_logout(client: TestClient) -> None:
    create_account(client)
    client.cookies.clear()
    assert client.post("/v1.0/login", json={**ACCOUNT, "password": "wrong-password"}).status_code == 401
    assert client.post("/v1.0/login", json={**ACCOUNT, "username": "admin"}).status_code == 401

    token = client.post("/v1.0/login", json=ACCOUNT).cookies[auth.COOKIE_NAME]
    assert client.get("/verify").status_code == 204

    assert client.post("/v1.0/logout").status_code == 204
    assert client.get("/verify").status_code == 401
    client.cookies.set(auth.COOKIE_NAME, token)
    assert client.get("/verify").status_code == 401


def test_failed_logins_are_limited(client: TestClient) -> None:
    create_account(client)
    for _ in range(auth.MAX_FAILED_LOGINS):
        assert client.post("/v1.0/login", json={**ACCOUNT, "password": "wrong-password"}).status_code == 401
    assert client.post("/v1.0/login", json=ACCOUNT).status_code == 429

    other_client = {**REMOTE_CLIENT, "X-Real-IP": "192.168.2.11"}
    assert client.post("/v1.0/login", json=ACCOUNT, headers=other_client).status_code == 200


def test_password_change_ends_sessions(client: TestClient) -> None:
    token = create_account(client)
    change = {"username": "operator", "current_password": "secret-password", "new_password": "new-password"}
    assert client.put("/v1.0/password", json={**change, "current_password": "wrong-password"}).status_code == 401
    assert client.put("/v1.0/password", json=change).status_code == 204

    client.cookies.set(auth.COOKIE_NAME, token)
    assert client.get("/verify").status_code == 401
    assert client.post("/v1.0/login", json=ACCOUNT).status_code == 401
    assert client.post("/v1.0/login", json={**ACCOUNT, "password": "new-password"}).status_code == 200


def test_trusted_and_disabled_access(client: TestClient) -> None:
    assert client.get("/verify", headers={"X-Real-IP": "127.0.0.1"}).status_code == 204
    assert client.get("/v1.0/status", headers={"X-Real-IP": "127.0.0.1"}).json()["authenticated"]

    auth.authenticator.settings.enabled = False
    assert client.get("/verify").status_code == 204
    assert client.get("/v1.0/status").json()["enabled"] is False


def test_sessions_survive_restart(client: TestClient, tmp_path: Path) -> None:
    token = create_account(client)
    restarted = auth.Authenticator(tmp_path)
    assert restarted.is_authorized(token, REMOTE_CLIENT["X-Real-IP"], REMOTE_CLIENT["X-Server-Addr"])
    assert not restarted.is_authorized("forged", REMOTE_CLIENT["X-Real-IP"], REMOTE_CLIENT["X-Server-Addr"])
