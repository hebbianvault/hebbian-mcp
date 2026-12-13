#!/usr/bin/env bash
# Drill for scripts/tap-token-expiry.sh (ruling xg, issue #90). Offline: header
# fixtures go through --from-headers, and live mode runs against stub curl/gh.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/tap-token-expiry.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

sentinel="sentinel-xyz-tap-token"
export HOMEBREW_TAP_TOKEN="$sentinel"
all_output="$fixture/all-output"
: >"$all_output"

date_hdr="Sun, 13 Dec 2026 12:00:00 GMT"
now="$(date -u -d "$date_hdr" +%s)"

# Offline arms must never reach the network or gh: these stubs fail loudly.
mkdir -p "$fixture/offline-bin"
for tool in curl gh; do
  printf '#!/usr/bin/env bash\necho "STUB %s CALLED IN OFFLINE MODE"\nexit 97\n' "$tool" >"$fixture/offline-bin/$tool"
  chmod +x "$fixture/offline-bin/$tool"
done
offline_path="$fixture/offline-bin:$PATH"

# expiry_in DAYS [utc|+0000|+0200]
expiry_in() {
  local ts=$((now + $1 * 86400))
  case "${2:-utc}" in
    utc) date -u -d "@$ts" '+%Y-%m-%d %H:%M:%S UTC' ;;
    +0000) date -u -d "@$ts" '+%Y-%m-%d %H:%M:%S +0000' ;;
    +0200) date -u -d "@$((ts + 7200))" '+%Y-%m-%d %H:%M:%S +0200' ;;
  esac
}

# make_headers NAME STATUS EXPIRATION-VALUE-OR-EMPTY [DATE-OR-EMPTY]
make_headers() {
  local file="$fixture/$1.headers"
  {
    printf 'HTTP/2 %s\r\n' "$2"
    printf 'content-type: application/json; charset=utf-8\r\n'
    if [[ $# -ge 4 ]]; then
      [[ -z "$4" ]] || printf 'date: %s\r\n' "$4"
    else
      printf 'date: %s\r\n' "$date_hdr"
    fi
    [[ -z "$3" ]] || printf 'github-authentication-token-expiration: %s\r\n' "$3"
    printf 'x-github-request-id: 0000:1111:2222\r\n\r\n'
  } >"$file"
  echo "$file"
}

run_offline() {
  PATH="$offline_path" bash "$script" --from-headers "$@" 2>&1
}

expect_ok() {
  local label="$1" expected="$2" file="$3" output
  if ! output="$(run_offline "$file")"; then
    printf '%s\n' "$output" >>"$all_output"
    echo "Expected exit 0 for ${label}, got:" >&2
    echo "$output" >&2
    exit 1
  fi
  printf '%s\n' "$output" >>"$all_output"
  if [[ "$output" != *"$expected"* ]]; then
    echo "${label} passed without the expected output '${expected}':" >&2
    echo "$output" >&2
    exit 1
  fi
  echo "Verified arm: ${label}"
}

expect_failure() {
  local label="$1" expected="$2" file="$3" output
  if output="$(run_offline "$file")"; then
    printf '%s\n' "$output" >>"$all_output"
    echo "Expected non-zero exit for ${label}, got ok:" >&2
    echo "$output" >&2
    exit 1
  fi
  printf '%s\n' "$output" >>"$all_output"
  if [[ "$output" != *"$expected"* ]]; then
    echo "${label} failed with an unexpected diagnostic:" >&2
    echo "$output" >&2
    exit 1
  fi
  echo "Verified arm: ${label}"
}

# ── More than 10 days left: exit 0 ────────────────────────────────────────────
expect_ok "95 days left (UTC form)" "95 days left (expires" "$(make_headers d95 200 "$(expiry_in 95)")"
expect_ok "30 days left (UTC form)" "30 days left (expires" "$(make_headers d30 200 "$(expiry_in 30)")"
expect_ok "11 days left (UTC form)" "11 days left (expires" "$(make_headers d11 200 "$(expiry_in 11)")"
expect_ok "95 days left (+0000 form)" "95 days left" "$(make_headers d95z 200 "$(expiry_in 95 +0000)")"
expect_ok "30 days left (+0000 form)" "30 days left" "$(make_headers d30z 200 "$(expiry_in 30 +0000)")"
expect_ok "11 days left (+0000 form)" "11 days left" "$(make_headers d11z 200 "$(expiry_in 11 +0000)")"
expect_ok "30 days left (+0200 offset)" "30 days left" "$(make_headers d30o 200 "$(expiry_in 30 +0200)")"
expected_day="$(date -u -d "@$((now + 30 * 86400))" +%Y-%m-%d)"
expect_ok "expiry date printed in UTC" "(expires $expected_day)" "$(make_headers d30date 200 "$(expiry_in 30)")"

output="$(PATH="$offline_path" bash "$script" --from-headers - <"$(make_headers stdin 200 "$(expiry_in 30)")" 2>&1)"
printf '%s\n' "$output" >>"$all_output"
[[ "$output" == *"30 days left"* ]] || { echo "--from-headers - did not read stdin: $output" >&2; exit 1; }
echo "Verified arm: --from-headers - reads stdin"

# ── 10 days or fewer, or anything doubtful: non-zero ─────────────────────────
expect_failure "10 days left" "10 days left, at or under" "$(make_headers d10 200 "$(expiry_in 10)")"
expect_failure "3 days left" "3 days left, at or under" "$(make_headers d3 200 "$(expiry_in 3 +0000)")"
expect_failure "10 days left, offline issue untouched" "(offline: issue not touched)" "$(make_headers d10b 200 "$(expiry_in 10)")"
expect_failure "missing expiration header" "missing expiration header" "$(make_headers missing 200 "")"
expect_failure "unparsable expiration header" "unparsable expiration header: next tuesday" "$(make_headers junk 200 "next tuesday")"
expect_failure "date-only expiration header" "unparsable expiration header" "$(make_headers dateonly 200 "2027-03-01")"
expect_failure "expiry equal to Date" "within 1 minute of Date" "$(make_headers same 200 "$(expiry_in 0)")"
expect_failure "already expired" "token expired on" "$(make_headers expired 200 "$(expiry_in -2)")"
expect_failure "401 response" "non-200 response: 401" "$(make_headers unauth 401 "$(expiry_in 30)")"
expect_failure "missing Date header" "missing Date header" "$(make_headers nodate 200 "$(expiry_in 30)" "")"
expect_failure "unparsable Date header" "unparsable Date header" "$(make_headers baddate 200 "$(expiry_in 30)" "not a date")"
: >"$fixture/empty.headers"
expect_failure "empty header dump" "no HTTP status line" "$fixture/empty.headers"
expect_failure "unreadable header file" "cannot read headers" "$fixture/does-not-exist"

if grep -q "STUB .* CALLED" "$all_output"; then
  echo "Offline mode called curl or gh." >&2
  exit 1
fi
echo "Verified arm: offline mode never calls curl or gh"

# ── Live mode against stub curl/gh: token via stdin, issue opened or updated ──
mkdir -p "$fixture/live-bin"
cat >"$fixture/live-bin/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$STUB_LOG"
cat >"$STUB_CURL_STDIN"
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-D" ]]; then out="$2"; shift; fi
  shift
done
cp "$STUB_HEADERS" "$out"
EOF
cat >"$fixture/live-bin/gh" <<'EOF'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$STUB_LOG"
if [[ "$1 $2" == "issue list" ]]; then printf '%s\n' "${STUB_EXISTING:-}"; fi
exit 0
EOF
chmod +x "$fixture/live-bin/curl" "$fixture/live-bin/gh"

# run_live HEADERS-FILE [EXISTING-ISSUE-NUMBER]; sets live_status and live_output.
run_live() {
  : >"$fixture/stub.log"
  live_status=0
  live_output="$(PATH="$fixture/live-bin:$PATH" STUB_LOG="$fixture/stub.log" \
    STUB_CURL_STDIN="$fixture/curl-stdin" STUB_HEADERS="$1" STUB_EXISTING="${2:-}" \
    GITHUB_REPOSITORY=hebbianvault/hebbian-mcp bash "$script" 2>&1)" || live_status=$?
  printf '%s\n' "$live_output" >>"$all_output"
  cat "$fixture/stub.log" >>"$all_output"
}

run_live "$(make_headers live30 200 "$(expiry_in 30)")"
[[ "$live_status" == 0 && "$live_output" == *"30 days left"* ]] || { echo "live 30 days: $live_status $live_output" >&2; exit 1; }
if grep -q '^gh ' "$fixture/stub.log"; then echo "live mode touched an issue with 30 days left" >&2; exit 1; fi
grep -q "Authorization: Bearer $sentinel" "$fixture/curl-stdin" || { echo "token not sent on curl stdin" >&2; exit 1; }
grep -q 'api.github.com/repos/hebbianvault/homebrew-tap' "$fixture/stub.log" || { echo "live mode hit the wrong URL" >&2; exit 1; }
echo "Verified arm: live mode, 30 days left, token sent on stdin, no issue"

run_live "$(make_headers live3 200 "$(expiry_in 3)")"
[[ "$live_status" != 0 ]] || { echo "live 3 days exited 0" >&2; exit 1; }
grep -q '^gh issue create .*--title HOMEBREW_TAP_TOKEN expires in 3 days --label lane:product' "$fixture/stub.log" ||
  { echo "live 3 days did not create the issue:" >&2; cat "$fixture/stub.log" >&2; exit 1; }
echo "Verified arm: live mode, 3 days left, opens the issue and exits non-zero"

run_live "$(make_headers live7 200 "$(expiry_in 7)")" 42
[[ "$live_status" != 0 ]] || { echo "live 7 days exited 0" >&2; exit 1; }
grep -q '^gh issue edit 42 .*--title HOMEBREW_TAP_TOKEN expires in 7 days' "$fixture/stub.log" ||
  { echo "live 7 days did not retitle issue 42:" >&2; cat "$fixture/stub.log" >&2; exit 1; }
grep -q '^gh issue comment 42 ' "$fixture/stub.log" || { echo "live 7 days did not comment on 42" >&2; exit 1; }
if grep -q '^gh issue create' "$fixture/stub.log"; then echo "live 7 days opened a second issue" >&2; exit 1; fi
echo "Verified arm: live mode, existing issue updated, not duplicated"

live_status=0
live_output="$(env -u HOMEBREW_TAP_TOKEN PATH="$offline_path" bash "$script" 2>&1)" || live_status=$?
[[ "$live_status" != 0 && "$live_output" == *"HOMEBREW_TAP_TOKEN not set"* ]] ||
  { echo "unset token: $live_status $live_output" >&2; exit 1; }
echo "Verified arm: live mode without HOMEBREW_TAP_TOKEN exits non-zero"

# ── The token never appears in output, and never on curl's argv ──────────────
if grep -qF "$sentinel" "$all_output"; then
  echo "The token value was printed." >&2
  exit 1
fi
echo "Verified arm: token never printed nor passed on argv"

echo "All tap-token-expiry arms were verified."
