#!/usr/bin/env bash
# http.sh — Shared HTTP + redaction helpers for runir hooks
# Source this file, then call `runir_post_json` or pipe data through `runir_redact_bearer`.
#
# Environment:
#   RUNIR_HOOK_TOKEN — scoped hook bearer token (`rhk_<64-hex>`). Read from
#                      process env first, then explicit RUNIR_ENV_FILE if set.
#                      Never falls back to owner RUNIR_API_KEY and never reads
#                      a default repo .env path. If unset or malformed, no
#                      Authorization header is attached and the server returns 401.
#   RUNIR_ENV_FILE   — optional explicit path to a scoped dotenv file.
#
# WARNING: `runir_post_json` sets RUNIR_LAST_HTTP_CODE in the caller's shell.
# It MUST be invoked DIRECTLY — never via `$(...)`. Command substitution creates
# a subshell and the status global will not propagate to the caller.
#
# Correct usage (body-to-file pattern):
#   BODY=$(mktemp)
#   runir_post_json "$URL" "$TIMEOUT" "$BODY" -d "$PAYLOAD"
#   case "$RUNIR_LAST_HTTP_CODE" in
#     2*) cat "$BODY" | jq ... ;;
#     *)  : ;;  # caller decides logging / skip
#   esac
#   rm -f "$BODY"
#
# Incorrect usage (BREAKS — subshell loses RUNIR_LAST_HTTP_CODE):
#   RESULT=$(runir_post_json ...)   # don't do this

# Strip `Bearer <token>` occurrences and raw scoped token literals from stdin.
# Case-insensitive for Bearer. Matches a run of non-whitespace/non-quote
# characters after `Bearer ` so a token embedded in a JSON echo or an
# `Authorization` header line gets neutralised before hitting a log file.
runir_redact_bearer() {
  sed -E \
    -e 's/[Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+[^[:space:]"'"'"']+/Bearer [REDACTED]/g' \
    -e 's/(rhk|rst|rctx)_[0-9a-f]{64}/[REDACTED]/g'
}

# Resolve a validated scoped hook token (`rhk_<64-hex>`) from process env first,
# then explicit RUNIR_ENV_FILE. Never falls back to RUNIR_API_KEY.
runir_resolve_hook_token() {
  local raw=""
  if [ -n "${RUNIR_HOOK_TOKEN:-}" ]; then
    raw="$(printf '%s' "$RUNIR_HOOK_TOKEN" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
  elif [ -n "${RUNIR_ENV_FILE:-}" ] && [ -f "$RUNIR_ENV_FILE" ]; then
    raw="$(awk '
      {
        line = $0
        sub(/\r$/, "", line)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") next
        if (index(line, "RUNIR_HOOK_TOKEN=") == 1) {
          v = substr(line, 18)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
          if (length(v) >= 2 && ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") || (substr(v, 1, 1) == "\047" && substr(v, length(v), 1) == "\047"))) {
            v = substr(v, 2, length(v) - 2)
          }
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
          print v
          exit
        }
      }
    ' "$RUNIR_ENV_FILE" 2>/dev/null || true)"
  fi
  if [[ "$raw" =~ ^rhk_[0-9a-f]{64}$ ]]; then
    printf '%s' "$raw"
  fi
}

# runir_post_json <url> <timeout_secs> <body_out_path> <payload_args...>
#
# POSTs JSON to <url> with Content-Type: application/json and, if a valid
# scoped RUNIR_HOOK_TOKEN (`rhk_<64-hex>`) is configured, Authorization: Bearer
# <token>. Writes the response body to <body_out_path> (truncating any existing
# contents). Sets RUNIR_LAST_HTTP_CODE to the HTTP status on success, or "000"
# on any transport failure. Always returns 0 so `set -e` callers are not killed
# on a 4xx/5xx / network error.
#
# <payload_args> are passed verbatim to curl as argv. Typical shapes:
#   -d '{"key":"value"}'
#   --data-binary @/tmp/payload.json
runir_post_json() {
  local url="$1"
  local timeout="$2"
  local body_path="$3"
  shift 3

  # Start with the common curl args as an argv array. Building by appending to
  # an array (not string concatenation) preserves whitespace, `$`, quotes, and
  # other shell metacharacters in the bearer token value byte-for-byte.
  local curl_args=(
    -sS
    --max-time "$timeout"
    -X POST
    -o "$body_path"
    -w '%{http_code}'
    -H 'Content-Type: application/json'
  )

  # Attach the Authorization header as TWO separate argv elements (-H and the
  # value). Never interpolate the token into a single string — that would let
  # a backtick/`$` in the token be re-interpreted by the shell at expansion.
  local hook_token
  hook_token="$(runir_resolve_hook_token)"
  if [ -n "$hook_token" ]; then
    curl_args+=(-H "Authorization: Bearer ${hook_token}")
  fi

  # Caller's payload args (-d "..." or --data-binary @file) come last so they
  # can override / extend anything above if a future call needs to.
  curl_args+=("$@")

  # Make sure the body file exists BEFORE curl runs so a transport failure
  # that never calls `-o` still leaves a valid empty file for the caller to read.
  : > "$body_path" 2>/dev/null || true

  # `2>/dev/null` silences curl's own transport-error chatter. `|| status="000"`
  # catches DNS / TLS / connection-refused / timeout — we surface failure via
  # RUNIR_LAST_HTTP_CODE=000, not stderr.
  local status
  status=$(curl "${curl_args[@]}" "$url" 2>/dev/null) || status="000"

  # Defensive: treat an empty status as transport failure so state-advancement
  # checks fail closed rather than accidentally matching an empty string.
  if [ -z "$status" ]; then
    status="000"
  fi

  RUNIR_LAST_HTTP_CODE="$status"
  return 0
}
