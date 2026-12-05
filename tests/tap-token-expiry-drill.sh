#!/usr/bin/env bash
# Offline drill for scripts/tap-token-expiry.sh (issue #90, ruling xg).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/tap-token-expiry.sh"
if [[ ! -f "$script" ]]; then
  echo "FAIL: $script is missing" >&2
  exit 1
fi

fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

# Every run carries a sentinel token; it must never show up in any output.
export HOMEBREW_TAP_TOKEN="sentinel-xyz-tap-token"
unset GH_TOKEN
all_output="$fixture/all-output.log"
: >"$all_output"

DATE_LINE="Date: Sat, 05 Dec 2026 12:00:00 GMT"

write_headers() {
  local name="$1" status="$2" expiry="$3"
  {
    echo "HTTP/2 $status"
    echo "content-type: application/json; charset=utf-8"
    echo "$DATE_LINE"
    [[ -z "$expiry" ]] || echo "github-authentication-token-expiration: $expiry"
    echo
  } >"$fixture/$name"
}

run() {
  local file="$1" output rc=0
  output="$(bash "$script" --from-headers "$fixture/$file" 2>&1)" || rc=$?
  printf '%s\n' "$output" >>"$all_output"
  printf '%s\n%s' "$rc" "$output"
}

expect_ok() {
  local label="$1" file="$2" expected="$3" result rc output
  result="$(run "$file")"
  rc="${result%%$'\n'*}"
  output="${result#*$'\n'}"
  if [[ "$rc" != 0 ]]; then
    echo "FAIL: ${label}: expected exit 0, got ${rc}: ${output}" >&2
    exit 1
  fi
  if [[ "$output" != *"$expected"* ]]; then
    echo "FAIL: ${label}: expected '${expected}' in: ${output}" >&2
    exit 1
  fi
  echo "Verified arm: ${label} -> exit 0"
}

expect_failure() {
  local label="$1" file="$2" expected="$3" result rc output
  result="$(run "$file")"
  rc="${result%%$'\n'*}"
  output="${result#*$'\n'}"
  if [[ "$rc" == 0 ]]; then
    echo "FAIL: ${label}: expected non-zero exit, got 0: ${output}" >&2
    exit 1
  fi
  if [[ "$output" == *"ok:"* ]]; then
    echo "FAIL: ${label}: failure output says ok: ${output}" >&2
    exit 1
  fi
  if [[ "$output" != *"$expected"* ]]; then
    echo "FAIL: ${label}: expected '${expected}' in: ${output}" >&2
    exit 1
  fi
  echo "Verified arm: ${label} -> exit ${rc}"
}

write_headers d95 200 "2027-03-10 12:00:00 UTC"
write_headers d30-offset 200 "2027-01-04 13:00:00 +0100"
write_headers d11 200 "2026-12-16 12:00:00 UTC"
write_headers d10 200 "2026-12-15 12:00:00 UTC"
write_headers d3 200 "2026-12-08 12:00:00 UTC"
write_headers missing 200 ""
write_headers unparsable 200 "next tuesday"
write_headers equal-date 200 "2026-12-05 12:00:00 UTC"
write_headers http401 401 "2027-03-10 12:00:00 UTC"
write_headers d30-crlf 200 "2027-01-04 12:00:00 UTC"
sed -i 's/$/\r/' "$fixture/d30-crlf"

expect_ok "95 days left" d95 "ok: 95 days left"
expect_ok "30 days left, +HHMM offset form" d30-offset "ok: 30 days left"
expect_ok "30 days left, CRLF header dump" d30-crlf "ok: 30 days left"
expect_ok "11 days left" d11 "ok: 11 days left"
expect_failure "10 days left" d10 "HOMEBREW_TAP_TOKEN expires in 10 days"
expect_failure "3 days left" d3 "HOMEBREW_TAP_TOKEN expires in 3 days"
expect_failure "missing expiration header" missing "missing github-authentication-token-expiration"
expect_failure "unparsable expiration header" unparsable "unparsable"
expect_failure "expiry equal to Date" equal-date "within 1 minute"
expect_failure "non-200 response" http401 "HTTP 401"

# stdin form of --from-headers.
if ! bash "$script" --from-headers - <"$fixture/d95" >>"$all_output" 2>&1; then
  echo "FAIL: --from-headers - (stdin) did not exit 0 on the 95-day fixture" >&2
  exit 1
fi
echo "Verified arm: --from-headers - reads stdin"

# Issue arm: a stub gh records its argv; no issue exists yet, so one is created.
mkdir -p "$fixture/bin"
cat >"$fixture/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
STUB
chmod +x "$fixture/bin/gh"
export GH_STUB_LOG="$fixture/gh.log"
: >"$GH_STUB_LOG"
rc=0
PATH="$fixture/bin:$PATH" GH_TOKEN=dummy bash "$script" --from-headers "$fixture/d3" >>"$all_output" 2>&1 || rc=$?
if [[ "$rc" == 0 ]]; then
  echo "FAIL: issue arm: expected non-zero exit" >&2
  exit 1
fi
if [[ "$(grep -c '^issue create ' "$GH_STUB_LOG" || true)" != 1 ]]; then
  echo "FAIL: issue arm: expected exactly one 'gh issue create':" >&2
  cat "$GH_STUB_LOG" >&2
  exit 1
fi
create_line="$(grep '^issue create ' "$GH_STUB_LOG")"
if [[ "$create_line" != *"--title HOMEBREW_TAP_TOKEN expires in 3 days "* || "$create_line" != *"--label lane:product"* ]]; then
  echo "FAIL: issue arm: unexpected create call: $create_line" >&2
  exit 1
fi
echo "Verified arm: 3 days left with GH_TOKEN opens one lane:product issue"

# Update arm: an open issue exists, so it is edited instead of a second one created.
cat >"$fixture/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[[ "$1 $2" == "issue list" ]] && echo 4242
exit 0
STUB
: >"$GH_STUB_LOG"
PATH="$fixture/bin:$PATH" GH_TOKEN=dummy bash "$script" --from-headers "$fixture/d10" >>"$all_output" 2>&1 && {
  echo "FAIL: update arm: expected non-zero exit" >&2
  exit 1
}
if grep -q '^issue create ' "$GH_STUB_LOG" || ! grep -q '^issue edit 4242 .*--title HOMEBREW_TAP_TOKEN expires in 10 days' "$GH_STUB_LOG"; then
  echo "FAIL: update arm: expected 'gh issue edit 4242' and no create:" >&2
  cat "$GH_STUB_LOG" >&2
  exit 1
fi
echo "Verified arm: an open expiry issue is updated, not duplicated"

if grep -q "$HOMEBREW_TAP_TOKEN" "$all_output" "$GH_STUB_LOG"; then
  echo "FAIL: the token value appeared in the output" >&2
  exit 1
fi
echo "Verified arm: token value never printed"

echo "tap-token-expiry drill: all arms passed"
