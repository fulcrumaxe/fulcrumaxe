/**
 * Role-based access control (RBAC) for the TypeScript backend.
 *
 * Ports fx_engine/rbac.py to TypeScript with exact behavioral parity.
 *
 * Tokens are stored as SHA-256 hashes in .autonomous-team/config.json under
 * the "rbac" key. Each token maps to a role name; each role defines an
 * allow-list of "METHOD /path-pattern" rules. Pattern matching uses the
 * fnmatch.ts port (SPIKE-2 proven: 0 divergences vs Python across 534 cases).
 *
 * LOAD-BEARING FALLTHROUGH (security-critical — must replicate exactly):
 *   - When rbac section is ABSENT from config: always allow (backward compat)
 *   - When rbac IS present but token hash NOT in key table: DENY (return false)
 *   - When rbac IS present but rbac section empty/null: allow-all mode
 *
 * This is the exact semantics of Python rbac.py check():
 *   if not self._enabled: return True       ← no rbac section → allow-all
 *   role_name = get_role_for_token(token)
 *   if role_name is None: return False      ← token not in key table → DENY
 *
 * Optional: memoize compiled regex per pattern for hot-path performance.
 * The fnmatch.ts fnmatchTranslate() compiles a RegExp — memoizing it avoids
 * recompilation on repeated RBAC checks for the same pattern.
 */

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { fnmatch } from "./fnmatch.js";

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

interface RoleDefinition {
  label?: string;
  allow: string[];
}

interface RbacConfig {
  roles?: Record<string, RoleDefinition>;
  keys?: Record<string, string>; // hash → role name
}

interface ConfigJson {
  rbac?: RbacConfig;
  [key: string]: unknown;
}

// ---------------------------------------------------------------------------
// Built-in roles — mirrors Python _BUILT_IN_ROLES in fx_engine/rbac.py exactly
// ---------------------------------------------------------------------------
const BUILT_IN_ROLES: Record<string, RoleDefinition> = {
  admin: {
    label: "Administrator",
    allow: ["*"], // matches everything
  },
  agent: {
    label: "Agent (internal)",
    allow: [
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
  viewer: {
    label: "Read-only viewer",
    allow: [
      "GET *", // any GET is fine; POSTs are not listed
    ],
  },
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/** Return the hex-encoded SHA-256 digest of token. Mirrors Python _sha256(). */
export function sha256(token: string): string {
  return createHash("sha256").update(token, "utf8").digest("hex");
}

/**
 * Return True if method + path matches the allow-list rule.
 *
 * Rule forms (exact port of Python _match_rule()):
 *   "*"              — matches everything (any method, any path)
 *   "METHOD /glob"   — matches the given method and path glob
 *   "GET *"          — matches any GET regardless of path
 *
 * Path matching uses fnmatch (Python-equivalent semantics).
 */
export function matchRule(rule: string, method: string, path: string): boolean {
  rule = rule.trim();
  if (rule === "*") return true;

  const spaceIdx = rule.indexOf(" ");
  if (spaceIdx < 0) return false;

  const ruleMethod = rule.slice(0, spaceIdx);
  const rulePath = rule.slice(spaceIdx + 1);

  if (ruleMethod.toUpperCase() !== method.toUpperCase()) return false;
  return fnmatch(path, rulePath);
}

const UNREADABLE_ROLE = "(unreadable)";

function isObject(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/**
 * What is wrong with the section, naming the key, or null. Mirrors Python _rbac_problem():
 * "roles" and "keys" may be left out, not garbled.
 */
function rbacProblem(rbac: unknown): string | null {
  if (!isObject(rbac)) return "rbac is not an object";
  const roles = rbac["roles"] ?? {};
  const keys = rbac["keys"] ?? {};
  if (!isObject(roles)) return "rbac.roles is not an object";
  if (!isObject(keys)) return "rbac.keys is not an object";
  if (!Object.values(keys).every((role) => typeof role === "string")) {
    return "rbac.keys has a value that is not a role name";
  }
  for (const [name, def] of Object.entries(roles)) {
    if (!isObject(def)) return `rbac.roles.${name} is not an object`;
    const allow = def["allow"] ?? [];
    if (!Array.isArray(allow) || !allow.every((rule) => typeof rule === "string")) {
      return `rbac.roles.${name}.allow is not a list of rules`;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// RBACManager
// ---------------------------------------------------------------------------

export class RBACManager {
  private readonly configPath: string;
  private roles: Record<string, RoleDefinition> = {};
  private tokenHashes: Map<string, string> = new Map(); // hash → role name
  private _enabled = false;
  private unreadable = false;

  constructor(configPath: string) {
    this.configPath = configPath;
    this.load();
  }

  /** Rules that cannot be read deny every token; they never allow. */
  private refuseAll(why: string): void {
    this._enabled = true;
    this.unreadable = true;
    console.error(`rbac: ${this.configPath} ${why}. Every request with a token is refused until it is repaired.`);
  }

  private load(): void {
    let raw: ConfigJson;
    try {
      raw = JSON.parse(readFileSync(this.configPath, "utf8")) as ConfigJson;
    } catch (err) {
      // No config file at all → backward-compatible allow-all mode.
      if ((err as { code?: string }).code === "ENOENT") return;
      this.refuseAll("cannot be read as JSON");
      return;
    }
    if (!isObject(raw)) {
      this.refuseAll("does not hold a JSON object");
      return;
    }

    const rbac = raw.rbac;
    if (!rbac || (Array.isArray(rbac) && rbac.length === 0)) {
      return; // No rbac section → backward-compatible allow-all mode
    }
    const problem = rbacProblem(rbac);
    if (problem !== null) {
      this.refuseAll(`has an "rbac" section of the wrong shape (${problem})`);
      return;
    }

    this._enabled = true;
    console.error(`rbac: role rules read from ${this.configPath}. Restart after changing them.`);

    // Merge built-in roles with any overrides from config
    this.roles = { ...BUILT_IN_ROLES };
    if (rbac.roles) {
      for (const [roleName, roleDef] of Object.entries(rbac.roles)) {
        this.roles[roleName] = roleDef;
      }
    }

    // Index token hashes
    if (rbac.keys) {
      for (const [tokenHash, roleName] of Object.entries(rbac.keys)) {
        this.tokenHashes.set(tokenHash, roleName);
      }
    }
  }

  get enabled(): boolean {
    return this._enabled;
  }

  /** True when the rules could not be read, so every token is refused. */
  get isUnreadable(): boolean {
    return this.unreadable;
  }

  /** Return the role name for token, or null if unknown. */
  getRoleForToken(token: string): string | null {
    if (!this._enabled) return null;
    // A role no table holds, so callers go on to check() and are refused.
    if (this.unreadable) return UNREADABLE_ROLE;
    const h = sha256(token);
    return this.tokenHashes.get(h) ?? null;
  }

  /** Return the role definition dict, or null if unknown. */
  getRoleInfo(roleName: string): RoleDefinition | null {
    return this.roles[roleName] ?? null;
  }

  /**
   * Return true if token is allowed to call method on path.
   *
   * LOAD-BEARING FALLTHROUGH (must match Python rbac.py check() exactly):
   *   - When RBAC is disabled (no rbac section): always returns true
   *   - When RBAC is enabled AND token hash NOT in key table: returns false (DENY)
   *   - When role has a matching allow rule: returns true
   *   - Otherwise: returns false
   */
  check(token: string, method: string, path: string): boolean {
    if (!this._enabled) return true; // No rbac section → allow-all

    const roleName = this.getRoleForToken(token);
    if (roleName === null) return false; // Token not in key table → DENY

    const role = this.roles[roleName];
    if (!role) return false; // Unknown role → DENY

    for (const rule of role.allow ?? []) {
      if (matchRule(rule, method, path)) return true;
    }
    return false;
  }
}
