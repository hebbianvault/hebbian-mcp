#!/usr/bin/env bash
# Warns before HOMEBREW_TAP_TOKEN (a 90-day fine-grained PAT, ruling xg) lapses.
#
#   tap-token-expiry.sh                      live: GET the tap repo with the token
#   tap-token-expiry.sh --from-headers FILE  offline: parse a raw header dump (- = stdin)
#
# Exits 0 only when more than 10 days are left. Everything else (10 days or
# fewer, a non-200, a missing or unparsable expiration header, an expiry within
# 1 minute of Date) exits non-zero with the reason. With 10 days or fewer, live
# mode also opens or updates one "HOMEBREW_TAP_TOKEN expires in N days" issue
# (gh, GH_TOKEN from env). Needs GNU date. Never prints the token.
set -euo pipefail

api_url="https://api.github.com/repos/hebbianvault/homebrew-tap"
warn_days=10
title_prefix="HOMEBREW_TAP_TOKEN expires in"

fail() {
  echo "tap-token-expiry: FAIL: $*" >&2
  exit 1
}

usage() {
  echo "usage: $0 [--from-headers FILE|-]" >&2
  exit 2
}

mode=live
src=""
case "${1:-}" in
  "") ;;
  --from-headers)
    [[ $# -eq 2 ]] || usage
    mode=offline
    src="$2"
    ;;
  *) usage ;;
esac

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

if [[ "$mode" == live ]]; then
  if [[ -z "${HOMEBREW_TAP_TOKEN:-}" ]]; then
    echo "tap-token-expiry: HOMEBREW_TAP_TOKEN not set" >&2
    exit 2
  fi
  # The token goes in on stdin (-H @-), never on argv, so ps cannot show it.
  if ! printf 'Authorization: Bearer %s\n' "$HOMEBREW_TAP_TOKEN" |
    curl -sS --max-time 30 -o /dev/null -D "$tmpdir/headers" -H @- \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "$api_url"; then
    fail "request to $api_url failed"
  fi
  src="$tmpdir/headers"
elif [[ "$src" == "-" ]]; then
  cat >"$tmpdir/headers"
  src="$tmpdir/headers"
fi
[[ -r "$src" ]] || fail "cannot read headers from $src"

# Keep only the last response block (a dump may hold redirects or 100s).
headers="$(tr -d '\r' <"$src" |
  awk '/^HTTP\/[0-9.]+ [0-9][0-9][0-9]/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }')"

status_line="${headers%%$'\n'*}"
if [[ ! "$status_line" =~ ^HTTP/[0-9.]+\ ([0-9]{3}) ]]; then
  fail "no HTTP status line in response"
fi
status="${BASH_REMATCH[1]}"
[[ "$status" == 200 ]] || fail "non-200 response: $status"

# Case-insensitive: HTTP/2 lowercases header names.
header() {
  printf '%s\n' "$headers" | awk -v want="$1" '
    !found && index($0, ":") {
      name = tolower(substr($0, 1, index($0, ":") - 1))
      if (name == want) {
        v = substr($0, index($0, ":") + 1)
        sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
        print v
        found = 1
      }
    }'
}

exp_raw="$(header github-authentication-token-expiration)"
[[ -n "$exp_raw" ]] || fail "missing expiration header (github-authentication-token-expiration)"
# GNU date -d accepts junk like "tomorrow", so the shape is checked first.
if [[ ! "$exp_raw" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\ (UTC|[+-][0-9]{4})$ ]] ||
  ! exp="$(date -u -d "$exp_raw" +%s 2>/dev/null)"; then
  fail "unparsable expiration header: $exp_raw"
fi

# The response Date is "now", so a header dump always gives the same answer.
date_raw="$(header date)"
[[ -n "$date_raw" ]] || fail "missing Date header"
now="$(date -u -d "$date_raw" +%s 2>/dev/null)" || fail "unparsable Date header: $date_raw"

left=$((exp - now))
if ((left < -60)); then
  fail "token expired on $(date -u -d "@$exp" +%Y-%m-%d)"
fi
if ((left <= 60)); then
  fail "expiration within 1 minute of Date (fine-grained header bug, go-github#3708)"
fi

days=$((left / 86400))
exp_day="$(date -u -d "@$exp" +%Y-%m-%d)"
echo "HOMEBREW_TAP_TOKEN: $days days left (expires $exp_day)"
((days <= warn_days)) || exit 0

upsert_issue() {
  local repo="${GITHUB_REPOSITORY:-hebbianvault/hebbian-mcp}"
  local title="$title_prefix $days days"
  local note="HOMEBREW_TAP_TOKEN expires on $exp_day ($days days left). Rotate the 90-day fine-grained PAT (homebrew-tap only, Contents read/write) per ruling (xg) and update the secret, or Homebrew users stay on an old version (see #76)."
  local existing
  existing="$(gh issue list --repo "$repo" --state open --label lane:product \
    --search "in:title \"$title_prefix\"" --json number,title \
    --jq "[.[] | select(.title | startswith(\"$title_prefix\"))][0].number // empty")" || return 1
  if [[ -n "$existing" ]]; then
    gh issue edit "$existing" --repo "$repo" --title "$title" || return 1
    gh issue comment "$existing" --repo "$repo" --body "$note" || return 1
  else
    gh issue create --repo "$repo" --title "$title" --label lane:product --body "$note" || return 1
  fi
}

if [[ "$mode" == offline ]]; then
  echo "(offline: issue not touched)"
elif ! upsert_issue; then
  echo "tap-token-expiry: could not open or update the expiry issue" >&2
fi
fail "$days days left, at or under the $warn_days-day warning (day 80 of 90)"
