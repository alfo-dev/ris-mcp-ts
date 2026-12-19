#!/usr/bin/env bash
#
# Re-applies the fork's customizations on top of upstream-owned files.
#
# Idempotent: safe to run on a fresh upstream checkout or on an already
# patched tree. Fails loudly (non-zero exit) when an anchor it relies on has
# moved upstream, so a silent half-patch can never be committed.
#
# Fork-only files that need no patching (never touched by upstream):
#   .github/workflows/publish-docker-image.yaml
#   .github/workflows/sync-upstream.yml, tag-synced-release.yml
#   src/proxy-fetch.ts, src/__tests__/proxy-fetch.test.ts
#   .github/fork/*
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

die() { echo "::error::apply-fork-changes: $*" >&2; exit 1; }

# ── 1. Docker image publishing replaces the upstream ECR deploy ──────────────
rm -f .github/workflows/deploy.yml

# ── 2. CI: Node 24 only ──────────────────────────────────────────────────────
ci=.github/workflows/ci.yml
[ -f "$ci" ] || die "$ci missing"
sed -i -E \
  -e 's/node-version: \[20, 22\]/node-version: [24]/' \
  -e 's/matrix\.node-version == 22/matrix.node-version == 24/' "$ci"
grep -q 'node-version: \[24\]' "$ci" || die "ci.yml: matrix anchor not found"
grep -q 'matrix.node-version == 24' "$ci" || die "ci.yml: coverage condition anchor not found"

# ── 3. Dockerfile: Node 24 base images ───────────────────────────────────────
sed -i -E 's/^FROM node:22-alpine/FROM node:24-alpine/' Dockerfile
[ "$(grep -c '^FROM node:24-alpine' Dockerfile)" -ge 2 ] || die "Dockerfile: expected 2 node:24-alpine stages"

# ── 4. release.yml: keep only the `release` job ─────────────────────────────
# Upstream's npm / MCP-registry publishing and ECR build+deploy jobs are
# dropped: this fork publishes its image via publish-docker-image.yaml.
rel=.github/workflows/release.yml
[ -f "$rel" ] || die "$rel missing"
python3 - "$rel" <<'PY2'
import re, sys
path = sys.argv[1]
drop = {"publish-npm", "publish-registry", "build-image", "deploy-gateway", "deploy-lightsail"}
out, skipping, seen = [], False, set()
for line in open(path).read().split("\n"):
    m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
    if m:                         # a top-level job starts
        seen.add(m.group(1))
        skipping = m.group(1) in drop
    elif re.match(r"^\S", line):   # left the `jobs:` block
        skipping = False
    if not skipping:
        out.append(line)
if "release" not in seen:
    sys.exit("release.yml: `release` job not found (upstream layout changed?)")
open(path, "w").write("\n".join(out).rstrip("\n") + "\n")
PY2
grep -q '^  release:' "$rel" || die "release.yml: release job lost"
if grep -qE '^  (publish-npm|publish-registry|build-image|deploy-gateway|deploy-lightsail):' "$rel"; then
  die "release.yml: a dropped job is still present"
fi

# ── 5. Proxy: route every RIS request through src/proxy-fetch.ts ────────────
# Upstream reaches the network in two places (v1.10.0+):
#   - fetch-context.ts  risFetch(): default when no per-call override is set
#   - http.ts           createSessionFetch(): the override used in HTTP mode,
#                       i.e. what the Docker image actually runs
# Both must be patched; patching only the first leaves the proxy bypassed in
# production. The guard below fails the sync if any other direct use appears.
[ -f src/proxy-fetch.ts ] || die "src/proxy-fetch.ts missing (fork-only file)"
for f in src/fetch-context.ts src/http.ts; do
  [ -f "$f" ] || die "$f missing (upstream layout changed? re-point the proxy patch)"
done
python3 - <<'PY'
import re, sys

IMPORT = "import { proxyFetch } from './proxy-fetch.js';"
SIBLING = "./proxy-fetch.js"

def add_import(s, where):
    """Insert the import in sorted position among './x.js' imports (the repo
    enforces import-x/order, alphabetized), else after the last import."""
    if IMPORT in s:
        return s
    lines = s.split("\n")
    stmts, i = [], 0                       # (start, end, module-path)
    while i < len(lines):
        if lines[i].startswith("import "):
            j = i
            while not lines[j].rstrip().endswith(";"):
                j += 1
            m = re.search(r"from\s+'([^']+)';\s*$", lines[j]) or re.search(r"^import\s+'([^']+)';", lines[j])
            stmts.append((i, j, m.group(1) if m else ""))
            i = j + 1
        else:
            i += 1
    if not stmts:
        sys.exit(f"{where}: no import statements found (upstream layout changed?)")
    siblings = [st for st in stmts if st[2].startswith("./")]
    after = [st for st in siblings if st[2].lower() > SIBLING]
    if after:                              # before the first sibling that sorts later
        lines.insert(after[0][0], IMPORT)
    elif siblings:                         # after the last sibling
        lines.insert(siblings[-1][1] + 1, IMPORT)
    else:                                  # new group after the last import
        lines[stmts[-1][1] + 1:stmts[-1][1] + 1] = ["", IMPORT]
    return "\n".join(lines)

def patch(path, pairs):
    s = open(path).read()
    if "proxyFetch" in s:
        return                             # already patched
    for old, new in pairs:
        if old in s:
            s = s.replace(old, new, 1)
            break
    else:
        sys.exit(f"{path}: no known fetch call form found (upstream layout changed?)")
    open(path, "w").write(add_import(s, path))

patch("src/fetch-context.ts", [
    # v1.10.0+
    ("(context?.fetchImpl ?? fetch)(url, init)", "(context?.fetchImpl ?? proxyFetch)(url, init)"),
    # v1.9.x
    ("override === undefined ? fetch(url, init) : override(url, init)",
     "override === undefined ? proxyFetch(url, init) : override(url, init)"),
])
patch("src/http.ts", [
    ("    return fetch(url, init);\n", "    return proxyFetch(url, init);\n"),
])
PY

# Guard: no other code in src/ may use the global fetch (call, bare reference
# or globalThis.fetch), otherwise it would silently bypass the proxy.
python3 - <<'PY'
import pathlib, re, sys
bad = []
call  = re.compile(r"(?<![.\w$])fetch\s*\(")                            # fetch(...)
bare  = re.compile(r"(\?\?|\|\||[=(,])\s*fetch\b(?!\s*[:?(\w])")        # ?? fetch) / = fetch;
glob  = re.compile(r"\bglobalThis\.fetch\b|\bwindow\.fetch\b")
for f in pathlib.Path("src").rglob("*.ts"):
    if "__tests__" in f.parts or f.name == "proxy-fetch.ts":
        continue
    in_block = False
    for n, line in enumerate(f.read_text().split("\n"), 1):
        t = line.strip()
        if in_block:
            in_block = "*/" not in t
            continue
        if t.startswith("/*"):
            in_block = "*/" not in t
            continue
        if t.startswith("//") or t.startswith("*"):
            continue
        code = line.split(" //")[0]
        if call.search(code) or bare.search(code) or glob.search(code):
            bad.append(f"{f}:{n}: {t}")
if bad:
    print("\n".join(bad))
    sys.exit("direct use of the global fetch found in src/ - route it through proxyFetch")
PY

# ── 6. package.json: undici dependency + security floor override ────────────
node - <<'JS'
const fs = require('node:fs');
const pkg = JSON.parse(fs.readFileSync('package.json', 'utf8'));
pkg.dependencies = { ...pkg.dependencies, undici: '^7.24.0' };
pkg.dependencies = Object.fromEntries(Object.entries(pkg.dependencies).sort(([a], [b]) => a.localeCompare(b)));
pkg.pnpm = pkg.pnpm ?? {};
pkg.pnpm.overrides = { ...(pkg.pnpm.overrides ?? {}), undici: '^7.24.0' };
fs.writeFileSync('package.json', JSON.stringify(pkg, null, 2) + '\n');
JS

# ── 7. Lockfile: regenerate instead of replaying a stale diff ───────────────
if command -v pnpm >/dev/null 2>&1; then
  pnpm install --lockfile-only --no-frozen-lockfile
else
  echo "pnpm not found - skipping lockfile refresh" >&2
fi

echo "apply-fork-changes: done"
