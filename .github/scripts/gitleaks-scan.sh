#!/usr/bin/env bash
# Scans the commits a push or pull request adds for secrets with a pinned gitleaks binary (TIKI-2127).
# Prints file, line, commit and rule only, never a secret value or a matched line, and fails closed.
#   BASE=<sha> HEAD=<sha> bash .github/scripts/gitleaks-scan.sh
# BASE empty, all zeros or not in the clone (a new branch, a force push) scans HEAD's own commit only.
# The rules are .gitleaks.toml at the repository root (GITLEAKS_CONFIG to override; tikitrade-paperclip
# reads tools/gitleaks-hook/gitleaks.toml directly): gitleaks' built-in rules plus Tikitrade's.
# NOTE: The MIT gitleaks binary, not gitleaks/gitleaks-action, which needs a license key for an
# organization's repositories. It runs inside an existing job or on the self-hosted runner to avoid
# per-job billing overhead (D-081). Every repository copy of this script and .gitleaks.toml must change
# together in one set of PRs (B12); see tikitrade-docs Technical/gitleaks-ci.md for the canonical list.
set -euo pipefail

GITLEAKS_VERSION="8.30.1"
SHA256_LINUX_X64="551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb"
SHA256_LINUX_ARM64="e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080"

case "$(uname -s):$(uname -m)" in
  Linux:x86_64|Linux:amd64) plat=linux_x64; sha="$SHA256_LINUX_X64" ;;
  Linux:aarch64|Linux:arm64) plat=linux_arm64; sha="$SHA256_LINUX_ARM64" ;;
  *) echo "gitleaks scan: unsupported runner $(uname -s)/$(uname -m)" >&2; exit 1 ;;
esac

config="${GITLEAKS_CONFIG:-.gitleaks.toml}"
if [ ! -f "$config" ]; then
  echo "gitleaks scan: rules file $config not found" >&2
  exit 1
fi

head_sha="${HEAD:-}"
if [ -z "$head_sha" ] || ! git cat-file -e "${head_sha}^{commit}" 2>/dev/null; then
  echo "gitleaks scan: HEAD is not a commit in this clone" >&2
  exit 1
fi
base_sha="${BASE:-}"
if [ -n "$base_sha" ] && [ -z "${base_sha//0/}" ]; then
  base_sha=""
fi
if [ -n "$base_sha" ] && git cat-file -e "${base_sha}^{commit}" 2>/dev/null; then
  log_opts="${base_sha}..${head_sha}"
else
  log_opts="-1 ${head_sha}"
fi

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gitleaks.XXXXXX")"
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

bin="${GITLEAKS_BIN:-}"
if [ -n "$bin" ]; then
  # NOTE: Verify GITLEAKS_BIN matches our pinned GITLEAKS_VERSION before running it, so a pin bump
  # that lands before a runner-image rebuild still runs the pinned binary instead of silently using
  # the older cached one while logging the new version (TIKI-2826). Fall back to the SHA-256-verified
  # download (which still fails closed on download or checksum error) rather than failing closed
  # immediately, so CI stays green across repositories during the rebuild window.
  bin_ver=""
  if bin_ver_out="$({ "$bin" version; } 2>/dev/null)"; then
    bin_ver="${bin_ver_out%$'\r'}"
    bin_ver="${bin_ver#v}"
  fi
  if [ "$bin_ver" != "$GITLEAKS_VERSION" ]; then
    echo "gitleaks scan: GITLEAKS_BIN version mismatch; falling back to pinned download" >&2
    bin=""
  fi
fi
if [ -z "$bin" ]; then
  url="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${plat}.tar.gz"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$work/gitleaks.tar.gz" "$url"
  actual="$(sha256sum "$work/gitleaks.tar.gz" | awk '{print $1}')"
  if [ "$actual" != "$sha" ]; then
    echo "gitleaks scan: SHA-256 mismatch for gitleaks v${GITLEAKS_VERSION} ${plat}" >&2
    exit 1
  fi
  tar -xzf "$work/gitleaks.tar.gz" -C "$work" gitleaks
  bin="$work/gitleaks"
fi

# NOTE: --exit-code 3 marks findings, since gitleaks exits 1 on an error and a Go panic (such as a bad regex
# in the rules) exits 2. Exit 3 counts as findings only when the report lists them, so a crash always takes
# the error path (TIKI-2331). --redact keeps values out of the report too, and gitleaks' own output goes to
# files here, so no matched line reaches the log.
rc=0
"$bin" git \
  --log-opts="$log_opts" \
  --config "$config" \
  --redact \
  --no-banner \
  --log-level error \
  --exit-code 3 \
  --report-format json \
  --report-path "$work/report.json" \
  . >/dev/null 2>"$work/stderr.log" || rc=$?

if [ "$rc" -eq 0 ]; then
  echo "gitleaks v${GITLEAKS_VERSION}: no secrets in ${log_opts}"
  exit 0
fi

findings=""
if [ "$rc" -eq 3 ]; then
  # Prints one metadata line per finding and exits 1 unless the report is a non-empty list.
  findings="$(python3 -I - "$work/report.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        findings = json.load(f)
except (OSError, ValueError):
    sys.exit(1)
if not isinstance(findings, list) or not findings:
    sys.exit(1)
for item in findings:
    item = item if isinstance(item, dict) else {}
    loc = str(item.get("File") or "<unknown>")
    if item.get("StartLine"):
        loc += f":{item['StartLine']}"
    commit = str(item.get("Commit") or "")[:8]
    print(f"  - {loc} {commit} [{item.get('RuleID') or 'unknown-rule'}] {item.get('Description') or ''}".rstrip())
PY
)" || findings=""
fi

if [ -z "$findings" ]; then
  echo "gitleaks scan failed (exit $rc) on ${log_opts}; this is a scan error, not a finding" >&2
  if [ "$rc" -eq 3 ]; then
    echo "  exit 3 but the report lists no findings" >&2
  fi
  head -n 5 "$work/stderr.log" >&2 || true
  exit 1
fi

echo "gitleaks v${GITLEAKS_VERSION}: possible secrets in ${log_opts}:" >&2
printf '%s\n' "$findings" >&2
echo "Remove the secret from the branch's commits and rotate it; never paste its value. A reviewed false" >&2
echo "positive gets '# gitleaks:allow' on its line or its fingerprint in .gitleaksignore." >&2
exit 1
