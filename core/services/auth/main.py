#! /usr/bin/env python3

import asyncio
import hashlib
import hmac
import ipaddress
import logging
import secrets
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

from commonwealth.settings.manager import PydanticManager
from commonwealth.settings.settings import PydanticSettings
from commonwealth.utils.apis import (
    GenericErrorHandlingRoute,
    PrettyJSONResponse,
    use_local_docs_assets,
)
from commonwealth.utils.logs import InterceptHandler, init_logger
from commonwealth.utils.sentry_config import init_sentry_async
from fastapi import APIRouter, Cookie, FastAPI, Header, HTTPException, Response, status
from fastapi_versioning import VersionedFastAPI, versioned_api_route
from loguru import logger
from pydantic import BaseModel, Field
from uvicorn import Config, Server

SERVICE_NAME = "auth"
PORT = 9153
COOKIE_NAME = "ugv_session"
SESSION_DURATION_S = 7 * 24 * 60 * 60
MAX_SESSIONS = 32
HASH_ALGORITHM = "pbkdf2_sha256"
HASH_ITERATIONS = 200_000
MINIMUM_PASSWORD_LENGTH = 6
MAX_FAILED_LOGINS = 5
FAILED_LOGINS_WINDOW_S = 300
LOOPBACK_NETWORKS = [ipaddress.ip_network("127.0.0.0/8"), ipaddress.ip_network("::1/128")]
# Docker's default bridge, used by extensions that do not run in the host network
DOCKER_BRIDGE_NETWORK = ipaddress.ip_network("172.17.0.0/16")

logging.basicConfig(handlers=[InterceptHandler()], level=logging.DEBUG)
init_logger(SERVICE_NAME)
logger.info("Starting Auth service")


class SettingsV1(PydanticSettings):
    # Without a password every protected route stays locked until the operator account is created
    enabled: bool = True
    username: str = ""
    password_hash: str = ""
    # SHA-256 of each session token and the time it expires
    sessions: Dict[str, float] = Field(default_factory=dict)

    def migrate(self, data: Dict[str, Any]) -> None:
        if data["VERSION"] == SettingsV1.STATIC_VERSION:
            return

        if data["VERSION"] < SettingsV1.STATIC_VERSION:
            super().migrate(data)

        data["VERSION"] = SettingsV1.STATIC_VERSION


class AuthStatus(BaseModel):
    enabled: bool = Field(..., description="Whether the web interface requires a login")
    configured: bool = Field(..., description="Whether the operator account was already created")
    authenticated: bool = Field(..., description="Whether this client can use the web interface")
    username: Optional[str] = Field(None, description="Name of the logged in operator")


class Credentials(BaseModel):
    username: str = Field(..., min_length=1, max_length=64)
    password: str = Field(..., min_length=1, max_length=256)


class Account(BaseModel):
    username: str = Field(..., min_length=1, max_length=64)
    password: str = Field(..., min_length=MINIMUM_PASSWORD_LENGTH, max_length=256)


class PasswordChange(BaseModel):
    username: str = Field(..., min_length=1, max_length=64)
    current_password: str = Field(..., min_length=1, max_length=256)
    new_password: str = Field(..., min_length=MINIMUM_PASSWORD_LENGTH, max_length=256)


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, HASH_ITERATIONS)
    return f"{HASH_ALGORITHM}${HASH_ITERATIONS}${salt.hex()}${digest.hex()}"


def verify_password(password: str, password_hash: str) -> bool:
    try:
        algorithm, iterations, salt, digest = password_hash.split("$")
        if algorithm != HASH_ALGORITHM:
            return False
        candidate = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), int(iterations))
        return hmac.compare_digest(candidate, bytes.fromhex(digest))
    except ValueError:
        return False


def token_digest(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def is_trusted_client(client: Optional[str], server: Optional[str]) -> bool:
    try:
        client_address = ipaddress.ip_address(client or "")
        server_address = ipaddress.ip_address(server or "")
    except ValueError:
        return False
    if client_address == server_address or any(client_address in network for network in LOOPBACK_NETWORKS):
        return True
    return client_address in DOCKER_BRIDGE_NETWORK and server_address in DOCKER_BRIDGE_NETWORK


class Authenticator:
    def __init__(self, config_folder: Optional[Path] = None) -> None:
        self.manager = PydanticManager(SERVICE_NAME, SettingsV1, config_folder)
        # Keeps the password hash and session digests away from services running as a regular user
        self.manager.config_folder.chmod(0o700)
        self.failed_logins: Dict[str, List[float]] = {}

    @property
    def settings(self) -> SettingsV1:
        return self.manager.settings

    @property
    def configured(self) -> bool:
        return bool(self.settings.password_hash)

    def has_session(self, token: Optional[str]) -> bool:
        if not token:
            return False
        return self.settings.sessions.get(token_digest(token), 0) > time.time()

    def is_authorized(self, token: Optional[str], client: Optional[str], server: Optional[str]) -> bool:
        if not self.settings.enabled or is_trusted_client(client, server):
            return True
        return self.configured and self.has_session(token)

    def client_status(self, token: Optional[str], client: Optional[str], server: Optional[str]) -> AuthStatus:
        has_session = self.configured and self.has_session(token)
        return AuthStatus(
            enabled=self.settings.enabled,
            configured=self.configured,
            authenticated=self.is_authorized(token, client, server),
            username=self.settings.username if has_session else None,
        )

    def check_failed_logins(self, client: str) -> None:
        now = time.time()
        self.failed_logins = {
            address: recent
            for address, attempts in self.failed_logins.items()
            if (recent := [attempt for attempt in attempts if now - attempt < FAILED_LOGINS_WINDOW_S])
        }
        if len(self.failed_logins.get(client, [])) >= MAX_FAILED_LOGINS:
            raise HTTPException(status.HTTP_429_TOO_MANY_REQUESTS, "Too many failed logins, try again later.")

    async def check_credentials(self, username: str, password: str, client: str) -> None:
        self.check_failed_logins(client)
        valid_password = await asyncio.to_thread(verify_password, password, self.settings.password_hash)
        valid_username = hmac.compare_digest(username.encode(), self.settings.username.encode())
        if not self.configured or not valid_password or not valid_username:
            self.failed_logins.setdefault(client, []).append(time.time())
            logger.warning(f"Failed login from {client}")
            raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Wrong username or password.")
        self.failed_logins.pop(client, None)

    def start_session(self, response: Response) -> None:
        token = secrets.token_urlsafe(32)
        now = time.time()
        sessions = {digest: expiration for digest, expiration in self.settings.sessions.items() if expiration > now}
        sessions[token_digest(token)] = now + SESSION_DURATION_S
        newest = sorted(sessions.items(), key=lambda session: session[1])[-MAX_SESSIONS:]
        self.settings.sessions = dict(newest)
        self.manager.save()
        response.set_cookie(COOKIE_NAME, token, max_age=SESSION_DURATION_S, httponly=True, samesite="lax")

    def end_session(self, token: Optional[str], response: Response) -> None:
        if token and self.settings.sessions.pop(token_digest(token), None) is not None:
            self.manager.save()
        response.delete_cookie(COOKIE_NAME, httponly=True, samesite="lax")

    def store_credentials(self, username: str, password_hash: str) -> None:
        self.settings.username = username
        self.settings.password_hash = password_hash
        # Sessions opened with the previous password must not outlive it
        self.settings.sessions = {}
        self.manager.save()


authenticator = Authenticator()

auth_router = APIRouter(
    tags=["auth_v1"],
    route_class=versioned_api_route(1, 0),
    responses={status.HTTP_404_NOT_FOUND: {"description": "Not found"}},
)


@auth_router.get("/status", response_model=AuthStatus, summary="Login state of this client.")
async def get_status(
    session: Optional[str] = Cookie(None, alias=COOKIE_NAME),
    client: Optional[str] = Header(None, alias="X-Real-IP"),
    server: Optional[str] = Header(None, alias="X-Server-Addr"),
) -> AuthStatus:
    return authenticator.client_status(session, client, server)


@auth_router.post("/setup", response_model=AuthStatus, summary="Create the operator account.")
async def setup(
    account: Account,
    response: Response,
    client: Optional[str] = Header(None, alias="X-Real-IP"),
) -> AuthStatus:
    if authenticator.configured:
        raise HTTPException(status.HTTP_409_CONFLICT, "The operator account already exists.")
    password_hash = await asyncio.to_thread(hash_password, account.password)
    # Another client may have created the account while the password was hashed
    if authenticator.configured:
        raise HTTPException(status.HTTP_409_CONFLICT, "The operator account already exists.")
    authenticator.store_credentials(account.username, password_hash)
    authenticator.start_session(response)
    logger.info(f"Operator account '{account.username}' created from {client}")
    return AuthStatus(
        enabled=authenticator.settings.enabled,
        configured=True,
        authenticated=True,
        username=account.username,
    )


@auth_router.post("/login", response_model=AuthStatus, summary="Start a session.")
async def login(
    credentials: Credentials,
    response: Response,
    client: Optional[str] = Header(None, alias="X-Real-IP"),
) -> AuthStatus:
    await authenticator.check_credentials(credentials.username, credentials.password, client or "unknown")
    authenticator.start_session(response)
    logger.info(f"Operator '{credentials.username}' logged in from {client}")
    return AuthStatus(
        enabled=authenticator.settings.enabled,
        configured=True,
        authenticated=True,
        username=authenticator.settings.username,
    )


@auth_router.post("/logout", status_code=status.HTTP_204_NO_CONTENT, summary="End the session of this client.")
async def logout(response: Response, session: Optional[str] = Cookie(None, alias=COOKIE_NAME)) -> None:
    authenticator.end_session(session, response)


@auth_router.put(
    "/password",
    status_code=status.HTTP_204_NO_CONTENT,
    summary="Change the operator password, ending every open session.",
)
async def change_password(
    change: PasswordChange,
    response: Response,
    client: Optional[str] = Header(None, alias="X-Real-IP"),
) -> None:
    await authenticator.check_credentials(change.username, change.current_password, client or "unknown")
    authenticator.store_credentials(change.username, await asyncio.to_thread(hash_password, change.new_password))
    response.delete_cookie(COOKIE_NAME, httponly=True, samesite="lax")
    logger.info(f"Operator '{change.username}' changed the password from {client}")


fast_api_app = FastAPI(
    title="Auth API",
    description="Operator login for the web interface.",
    default_response_class=PrettyJSONResponse,
)
fast_api_app.router.route_class = GenericErrorHandlingRoute
fast_api_app.include_router(auth_router)

app = VersionedFastAPI(
    fast_api_app,
    version="1.0.0",
    prefix_format="/v{major}.{minor}",
    enable_latest=True,
)
use_local_docs_assets(app)


@app.get("/")
async def root() -> dict[str, str]:
    return {"service": SERVICE_NAME}


@app.get("/verify", status_code=status.HTTP_204_NO_CONTENT, include_in_schema=False)
async def verify(
    session: Optional[str] = Cookie(None, alias=COOKIE_NAME),
    client: Optional[str] = Header(None, alias="X-Real-IP"),
    server: Optional[str] = Header(None, alias="X-Server-Addr"),
) -> None:
    # Called by nginx before every protected request
    if not authenticator.is_authorized(session, client, server):
        raise HTTPException(status.HTTP_401_UNAUTHORIZED)


async def main() -> None:
    try:
        await init_sentry_async(SERVICE_NAME)

        # Only nginx may reach the service, it is the one setting the client address headers
        config = Config(app=app, host="127.0.0.1", port=PORT, log_config=None)
        server = Server(config)

        await server.serve()
    finally:
        logger.info("Auth service stopped")


if __name__ == "__main__":
    asyncio.run(main())
