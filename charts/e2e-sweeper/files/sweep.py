#!/usr/bin/env python3
"""Deletes the throwaway users the live e2e suites leave behind in non.

A user goes only if its address starts with e2e- or parity-, is at
example.com, is not a seeded account, and is at least SWEEP_MIN_AGE_HOURS old.
Nothing is deleted unless SWEEP_DRY_RUN is exactly "false".
"""
import base64
import http.client
import json
import os
import re
import socket
import ssl
import sys
from datetime import datetime, timedelta, timezone

# Named rather than pattern-matched: no spelling of another environment's host
# can get through.
ALLOWED_HOSTS = ("usersrole.non.jdwlabs.com",)
THROWAWAY = re.compile(r"(?:e2e|parity)-[A-Za-z0-9._-]+@example\.com")
# The long-lived accounts the gate logs in with carry the same prefix.
SEEDED = re.compile(r"e2e-seeded-.*", re.IGNORECASE)
MIN_AGE_FLOOR_HOURS = 24
PAGE_SIZE = 100
MAX_PAGES = 1000
TIMEOUT_SECONDS = 20


class Refused(Exception):
    pass


class GatewayConnection(http.client.HTTPSConnection):
    """Dials one host while verifying the certificate of another."""

    def __init__(self, connect_host, server_name):
        super().__init__(connect_host, 443, timeout=TIMEOUT_SECONDS, context=ssl.create_default_context())
        self.server_name = server_name

    def connect(self):
        raw = socket.create_connection((self.host, self.port), self.timeout)
        self.sock = self._context.wrap_socket(raw, server_hostname=self.server_name)


class Api:
    def __init__(self, host, connect_host):
        self.host, self.connect_host = host, connect_host

    def request(self, method, path, body=None, token=None):
        headers = {"Host": self.host, "Accept": "application/json"}
        if body is not None:
            headers["Content-Type"] = "application/json"
        if token:
            headers["Authorization"] = f"Bearer {token}"
        connection = GatewayConnection(self.connect_host, self.host)
        try:
            connection.request(method, path, None if body is None else json.dumps(body), headers)
            response = connection.getresponse()
            raw = response.read()
        finally:
            connection.close()
        try:
            return response.status, json.loads(raw) if raw else None
        except ValueError:
            return response.status, None


def parse_time(value):
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (AttributeError, ValueError):
        return None
    return parsed if parsed.tzinfo else None


def is_stale(user, *, now, min_age, protected):
    """True only when every condition is positively met; anything unreadable keeps the user."""
    email = user.get("emailAddress")
    if not isinstance(email, str) or not THROWAWAY.fullmatch(email):
        return False
    if SEEDED.fullmatch(email) or email.lower() in protected:
        return False
    created = parse_time(user.get("createdTime"))
    if created is None or not isinstance(user.get("id"), int):
        return False
    return now - created >= min_age


def issuer_host(token):
    try:
        payload = token.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        return claims["iss"].split("//", 1)[1].split("/", 1)[0].split(":", 1)[0]
    except (IndexError, KeyError, ValueError, AttributeError):
        return None


def list_users(api, token):
    users = []
    for page in range(MAX_PAGES):
        status, body = api.request("GET", f"/api/users?page={page}&size={PAGE_SIZE}", token=token)
        if status != 200 or not isinstance(body, list):
            raise RuntimeError(f"listing users failed: HTTP {status}")
        users.extend(body)
        if len(body) < PAGE_SIZE:
            return users
    raise RuntimeError(f"more than {MAX_PAGES} pages of users")


def sweep(api, email, password, *, now, min_age, dry_run, log=print):
    """Returns the number of users that could not be removed."""
    status, body = api.request("POST", "/auth/authenticate", {"emailAddress": email, "password": password})
    if status != 200 or not body or "jwtToken" not in body:
        raise RuntimeError(f"admin login failed: HTTP {status}")
    token = body["jwtToken"]
    issuer = issuer_host(token)
    if issuer not in ALLOWED_HOSTS:
        raise Refused(f"the token was issued by {issuer!r}, not by non")

    # Listed in full before the first delete, which would otherwise shift the pages.
    users = list_users(api, token)
    stale = [u for u in users if is_stale(u, now=now, min_age=min_age, protected={email.lower()})]
    log(f"{len(users)} users, {len(stale)} stale{' (dry run)' if dry_run else ''}")

    failed = 0
    for user in stale:
        label = f"{user['emailAddress']} (id {user['id']}, created {user['createdTime']})"
        if dry_run:
            log(f"would delete {label}")
            continue
        status, _ = api.request("DELETE", f"/api/profiles/by-user/{user['id']}", token=token)
        if status in (204, 404):
            status, _ = api.request("DELETE", f"/api/users/{user['id']}", token=token)
        if status in (204, 404):
            log(f"deleted {label}")
        else:
            failed += 1
            log(f"FAILED {label}: HTTP {status}")
    return failed


def main(environ=os.environ, api=None, now=None, log=print):
    host = environ.get("SWEEP_API_HOST", "")
    if host not in ALLOWED_HOSTS:
        raise Refused(f"SWEEP_API_HOST {host!r} is not a non host")
    try:
        hours = int(environ.get("SWEEP_MIN_AGE_HOURS", MIN_AGE_FLOOR_HOURS))
    except ValueError:
        raise Refused("SWEEP_MIN_AGE_HOURS must be a whole number") from None
    if hours < MIN_AGE_FLOOR_HOURS:
        raise Refused(f"SWEEP_MIN_AGE_HOURS must be at least {MIN_AGE_FLOOR_HOURS}")
    email = environ.get("SWEEP_ADMIN_EMAIL")
    password = environ.get("SWEEP_ADMIN_PASSWORD")
    if not email or not password:
        raise Refused("SWEEP_ADMIN_EMAIL and SWEEP_ADMIN_PASSWORD are required")
    failed = sweep(
        api or Api(host, environ.get("SWEEP_CONNECT_HOST") or host),
        email,
        password,
        now=now or datetime.now(timezone.utc),
        min_age=timedelta(hours=hours),
        dry_run=environ.get("SWEEP_DRY_RUN", "true") != "false",
        log=log,
    )
    return 1 if failed else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Refused as error:
        sys.exit(f"refused: {error}")
