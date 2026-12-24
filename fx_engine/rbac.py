"""
Role-based access control (RBAC) for the autonomous-forever REST API.

Tokens are stored as SHA-256 hashes in .autonomous-team/config.json under
the ``rbac`` key. Each token maps to a role name; each role defines an
allow-list of ``METHOD /path-pattern`` rules.  Pattern matching uses fnmatch
so ``*`` is a single-segment wildcard and ``**`` is not needed — just use
``GET /agents/*`` to allow any GET under /agents/.

Backward-compatible: if no ``rbac`` section exists in config, every
authenticated request is allowed.

Usage::

    manager = RBACManager(config_path)
    ok = manager.check(token, "GET", "/budget/status")
    if not ok:
        # return 403
"""

from __future__ import annotations

import fnmatch
import hashlib
import json
import sys
from pathlib import Path
from typing import Any


# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

_BUILT_IN_ROLES: dict[str, dict[str, Any]] = {
    "admin": {
        "label": "Administrator",
        "allow": ["*"],           # matches everything
    },
    "agent": {
        "label": "Agent (internal)",
        "allow": [
            "GET /health",
            "GET /health/*",
            "GET /metrics",
            "GET /budget/*",
            "GET /registry",
            "GET /registry/*",
            "GET /agents",
            "GET /agents/*",
            "GET /kpi",
            "GET /kpi/*",
            "GET /stream/*",
            "GET /replays",
            "GET /replays/*",
            "GET /rbac/whoami",
            "POST /budget/init",
        ],
    },
    "viewer": {
        "label": "Read-only viewer",
        "allow": [
            "GET *",              # any GET is fine; POSTs are not listed
        ],
    },
}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


_UNREADABLE_ROLE = "(unreadable)"


def _rbac_problem(rbac: Any) -> str | None:
    """What is wrong with the section, naming the key, or None. Mirrors rbacProblem() in rbac.ts.

    "roles" and "keys" may be left out, not garbled.
    """
    if not isinstance(rbac, dict):
        return "rbac is not an object"
    roles = {} if rbac.get("roles") is None else rbac["roles"]
    keys = {} if rbac.get("keys") is None else rbac["keys"]
    if not isinstance(roles, dict):
        return "rbac.roles is not an object"
    if not isinstance(keys, dict):
        return "rbac.keys is not an object"
    if not all(isinstance(role, str) for role in keys.values()):
        return "rbac.keys has a value that is not a role name"
    for name, role_def in roles.items():
        if not isinstance(role_def, dict):
            return f"rbac.roles.{name} is not an object"
        allow = [] if role_def.get("allow") is None else role_def["allow"]
        if not isinstance(allow, list) or not all(isinstance(rule, str) for rule in allow):
            return f"rbac.roles.{name}.allow is not a list of rules"
    return None


def _sha256(token: str) -> str:
    """Return the hex-encoded SHA-256 digest of *token*."""
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _match_rule(rule: str, method: str, path: str) -> bool:
    """Return True if *method* + *path* matches the allow-list *rule*.

    Rule forms:
        ``*``              — matches everything (any method, any path)
        ``METHOD /glob``   — matches the given method and path glob
        ``GET *``          — matches any GET regardless of path

    Path matching uses :func:`fnmatch.fnmatch`.
    """
    rule = rule.strip()
    if rule == "*":
        return True
    parts = rule.split(" ", 1)
    if len(parts) != 2:
        return False
    rule_method, rule_path = parts
    if rule_method.upper() != method.upper():
        return False
    return fnmatch.fnmatch(path, rule_path)


# ---------------------------------------------------------------------------
# Public class
# ---------------------------------------------------------------------------


class RBACManager:
    """Load RBAC config and answer access-control queries.

    Parameters
    ----------
    config_path:
        Path to ``.autonomous-team/config.json``.
    """

    def __init__(self, config_path: Path | str) -> None:
        self._config_path = Path(config_path)
        self._roles: dict[str, dict[str, Any]] = {}
        self._token_hashes: dict[str, str] = {}   # hash → role name
        self._enabled: bool = False
        self._unreadable: bool = False
        self._load()

    # ------------------------------------------------------------------
    # Internal
    # ------------------------------------------------------------------

    def _load(self) -> None:
        """Parse config.json and populate internal tables."""
        try:
            raw = json.loads(self._config_path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return   # no config file at all → allow-all mode
        except (OSError, ValueError, RecursionError):
            self._refuse_all("cannot be read as JSON")
            return
        if not isinstance(raw, dict):
            self._refuse_all("does not hold a JSON object")
            return

        rbac = raw.get("rbac")
        if not rbac:
            return   # no rbac section → backward-compatible allow-all mode
        problem = _rbac_problem(rbac)
        if problem:
            self._refuse_all(f'has an "rbac" section of the wrong shape ({problem})')
            return

        self._enabled = True
        print(f"rbac: role rules read from {self._config_path}. Restart after changing them.", file=sys.stderr)

        # Merge built-in roles with any overrides from config.
        merged_roles: dict[str, dict[str, Any]] = dict(_BUILT_IN_ROLES)
        for role_name, role_def in (rbac.get("roles") or {}).items():
            merged_roles[role_name] = role_def
        self._roles = merged_roles

        # Index token hashes.
        for token_hash, role_name in (rbac.get("keys") or {}).items():
            self._token_hashes[token_hash] = role_name

    def _refuse_all(self, why: str) -> None:
        """Rules that cannot be read deny every token; they never allow."""
        self._enabled = True
        self._unreadable = True
        print(
            f"rbac: {self._config_path} {why}. Every request with a token is refused until it is repaired.",
            file=sys.stderr,
        )

    # ------------------------------------------------------------------
    # Public API
    # ------------------------------------------------------------------

    @property
    def enabled(self) -> bool:
        """True when an rbac section is present in config."""
        return self._enabled

    def get_role_for_token(self, token: str) -> str | None:
        """Return the role name for *token*, or None if unknown."""
        if not self._enabled:
            return None
        if self._unreadable:
            # A role no table holds, so callers go on to check() and are refused.
            return _UNREADABLE_ROLE
        h = _sha256(token)
        return self._token_hashes.get(h)

    def get_role_info(self, role_name: str) -> dict[str, Any] | None:
        """Return the role definition dict, or None if the role is unknown."""
        return self._roles.get(role_name)

    def check(self, token: str, method: str, path: str) -> bool:
        """Return True if *token* is allowed to call *method* on *path*.

        When RBAC is disabled (no ``rbac`` section in config), always returns
        True so callers with a valid bearer token continue to work unchanged.

        Returns False when:
        - RBAC is enabled and the token hash is not in the key table.
        - The resolved role has no matching allow rule for method + path.
        """
        if not self._enabled:
            return True

        role_name = self.get_role_for_token(token)
        if role_name is None:
            return False

        role = self._roles.get(role_name)
        if role is None:
            return False

        for rule in role.get("allow") or []:
            if _match_rule(rule, method, path):
                return True
        return False


class LazyRBACManager:
    """An RBACManager that reads its config on first use, not at import.

    ``path_fn`` returns the config path; it may raise (a broken project), and
    then the error surfaces at the first RBAC question, not at import.
    """

    def __init__(self, path_fn) -> None:
        self._path_fn = path_fn
        self._manager: RBACManager | None = None

    def __getattr__(self, name: str):
        if self._manager is None:
            manager = RBACManager(self._path_fn())
            if manager._unreadable:
                # Not kept: the next request reads the file again, so a repair counts at once.
                return getattr(manager, name)
            self._manager = manager
        return getattr(self._manager, name)
