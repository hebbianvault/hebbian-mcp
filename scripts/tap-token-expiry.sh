#!/usr/bin/env bash
# Warn before HOMEBREW_TAP_TOKEN (a 90-day fine-grained PAT, ruling xg) expires.
#
# Live mode (no args): GET the homebrew-tap repo with HOMEBREW_TAP_TOKEN and
# read the github-authentication-token-expiration response header.
# Offline mode: --from-headers FILE (or - for stdin) reads a `curl -D` header dump.
#
# Exit 0: more than 10 days left.
# Exit 1: 10 days or fewer left (day 80 of 90); opens or updates one issue when GH_TOKEN is set.
# Exit 2: cannot tell (non-200, missing or unparsable header, header bug go-github#3708).
# The token value is never printed.
set -euo pipefail

API_URL="https://api.github.com/repos/hebbianvault/homebrew-tap"
WARN_DAYS=10
ISSUE_LABEL="lane:product"
ISSUE_PREFIX="HOMEBREW_TAP_TOKEN expires in"

die() {
  echo "tap-token-expiry: $*" >&2
  exit 2
}

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

case "${1:-}" in
  --from-headers)
    [[ $# -eq 2 ]] || die "usage: $0 [--from-headers FILE|-]"
    if [[ "$2" == "-" ]]; then
      cat >"$tmp"
    else
      [[ -r "$2" ]] || die "cannot read header file: $2"
      cat -- "$2" >"$tmp"
    fi
    ;;
  "")
    [[ -n "${HOMEBREW_TAP_TOKEN:-}" ]] || die "HOMEBREW_TAP_TOKEN not set"
    # The auth header goes through a file descriptor so the token never lands in argv.
    curl -sS -o /dev/null -D "$tmp" \
      -H @<(printf 'Authorization: Bearer %s\n' "$HOMEBREW_TAP_TOKEN") \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "$API_URL" || die "request to api.github.com failed"
    ;;
  *)
    die "usage: $0 [--from-headers FILE|-]"
    ;;
esac

# Normalise CRLF; keep only the last response block (curl -D may record redirects).
headers="$(tr -d '\r' <"$tmp" | awk '/^HTTP\//{block=""} {block=block $0 "\n"} END{printf "%s", block}')"

status="$(printf '%s\n' "$headers" | awk 'NR==1 && /^HTTP\// {print $2}')"
[[ -n "$status" ]] || die "no HTTP status line in response"
[[ "$status" == "200" ]] || die "HTTP $status from api.github.com, expected 200"

header() {
  printf '%s\n' "$headers" | awk -v name="$1" '
    { i = index($0, ":") }
    i > 0 && tolower(substr($0, 1, i - 1)) == name {
      v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); print v; exit
    }'
}

expiry_raw="$(header github-authentication-token-expiration)"
[[ -n "$expiry_raw" ]] || die "missing github-authentication-token-expiration header"
date_raw="$(header date)"
[[ -n "$date_raw" ]] || die "missing Date header"

expiry_re='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} (UTC|[+-][0-9]{4})$'
[[ "$expiry_raw" =~ $expiry_re ]] || die "unparsable github-authentication-token-expiration header: $expiry_raw"
expiry_s="$(date -u -d "$expiry_raw" +%s 2>/dev/null)" \
  || die "unparsable github-authentication-token-expiration header: $expiry_raw"
now_s="$(date -u -d "$date_raw" +%s 2>/dev/null)" || die "unparsable Date header: $date_raw"

# "Now" is the server's Date header, not the runner clock.
diff=$((expiry_s - now_s))
if ((diff >= -60 && diff <= 60)); then
  die "expiry $expiry_raw is within 1 minute of Date $date_raw (fine-grained header bug, go-github#3708)"
fi

# Floor division, so an already-expired token yields negative days.
days=$((diff / 86400))
if ((diff < 0 && diff % 86400 != 0)); then
  days=$((days - 1))
fi
expiry_day="$(date -u -d "@$expiry_s" +%Y-%m-%d)"

if ((days > WARN_DAYS)); then
  echo "ok: $days days left, HOMEBREW_TAP_TOKEN expires $expiry_day"
  exit 0
fi

title="$ISSUE_PREFIX $days days"
echo "$title ($expiry_day)" >&2

if [[ -n "${GH_TOKEN:-}" ]]; then
  repo="${GITHUB_REPOSITORY:-hebbianvault/hebbian-mcp}"
  body="HOMEBREW_TAP_TOKEN (90-day fine-grained PAT, homebrew-tap only, Contents read/write) expires on $expiry_day: $days days left.

Rotate it per ruling (xg) RULING-homebrew-a-90-day-tap-token-20261127.md: create a new token, store it in Infisical and update the HOMEBREW_TAP_TOKEN repo secret. See hebbianvault/hebbian-mcp#76.

Opened by scripts/tap-token-expiry.sh."
  existing="$(gh issue list --repo "$repo" --state open --label "$ISSUE_LABEL" \
    --search "in:title \"$ISSUE_PREFIX\"" --json number --jq '.[0].number // empty' 2>/dev/null)" \
    || existing=""
  if [[ -n "$existing" ]]; then
    gh issue edit "$existing" --repo "$repo" --title "$title" --body "$body" >/dev/null \
      && echo "updated issue #$existing" >&2 \
      || echo "warning: could not update issue #$existing" >&2
  else
    gh issue create --repo "$repo" --title "$title" --label "$ISSUE_LABEL" --body "$body" >/dev/null \
      && echo "opened issue: $title" >&2 \
      || echo "warning: could not open the expiry issue" >&2
  fi
else
  echo "GH_TOKEN not set, skipping the issue step" >&2
fi
exit 1
