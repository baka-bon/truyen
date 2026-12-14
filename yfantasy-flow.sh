#!/usr/bin/env bash
#
# yfantasy-flow.sh — fetch the video information for one yfantasy.me video.
#
# Usage:   ./yfantasy-flow.sh <VIDEO_ID> [TOKEN] [SESSION]
# Example: ./yfantasy-flow.sh 10054
#          ./yfantasy-flow.sh 10055 <token> <sessionToken>
#
# The flow creates a fresh anonymous guest, claims the free first hidden
# segment (the session endpoint answers VIDEO_NOT_FOUND until something has
# been claimed), unlocks every further segment `continue` will give a guest,
# then reads the session state and strips it down to video information. The
# script aborts (non-zero exit) as soon as any step returns a non-2xx HTTP
# status (except the 402 paywall that ends the `continue` loop).
#
# The session keeps its original structure, but segment URLs (signedUrl /
# fallbackUrl / imageUrl) are signed with an expiry and asset keys rotate, so
# they are dropped. Only these fields are kept; a field the server omits (e.g.
# the audio fields on a locked segment) stays omitted:
#   video   : videoId, title, tags, currentSegment, unlockedHiddenSegmentCount,
#             hiddenSegments
#   segment : id, segmentIndex, visibility, locked, aspectRatio, width, height,
#             durationMs, audioLanguages, publishedAudioVariant,
#             speechLanguage, hasHumanSpeech
# Curly single quotes (‘ ’) in the title are normalized to a plain '.
#
# Requires: bash, curl, uuidgen (or Linux's /proc/sys/kernel/random/uuid), sed, jq
#
set -euo pipefail

# VERBOSE — set manually here (not a CLI flag).
#   1 = print each step's label, response body and HTTP status as it runs,
#       followed by the stripped session.
#   0 = stay quiet; print only the stripped session (just the JSON, no extra
#       framing) at the end.
VERBOSE=0

# Retry-with-backoff settings for steps that see transient (non-video-specific)
# failures: 1 (auth), 3 (continue) and 6 (session). Step 4 (claim) never
# retries — a non-2xx there means the videoId genuinely doesn't exist /
# mismatched segment, and must fail immediately, not be retried.
RETRY_MAX_ATTEMPTS=3   # total attempts, including the first
RETRY_BASE_DELAY=1     # seconds; doubles each retry (1s, 2s, 4s, ...)

# Upper bound on step 5 unlocks, so the `continue` loop can't run forever if
# the server never answers with a paywall. A guest only ever gets one.
CONTINUE_MAX_UNLOCKS=10

BASE="https://yfantasy.me"

# Browser-like headers to avoid Cloudflare bot detection on all requests.
# These match the headers observed when browsing yfantasy.me in HTTP Toolkit.
BROWSER_HEADERS=(
  -H "Accept: */*"
  -H "Accept-Encoding: gzip, deflate"
  -H "Accept-Language: en-US,en;q=0.9"
  -H "Connection: keep-alive"
  -H "Origin: https://yfantasy.me"
  -H "Referer: https://yfantasy.me/en"
  -H 'sec-ch-ua: "Google Chrome";v="159", "Not/A)Brand";v="8", "Chromium";v="159"'
  -H "sec-ch-ua-mobile: ?0"
  -H 'sec-ch-ua-platform: "macOS"'
  -H "Sec-Fetch-Dest: empty"
  -H "Sec-Fetch-Mode: cors"
  -H "Sec-Fetch-Site: same-origin"
  -H "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36"
)

VIDEO_ID="${1:-}"
TOKEN="${2:-}"       # optional: reuse existing buyer-token cookie (avoids re-registering)
SESSION="${3:-}"     # optional: reuse existing session token (skips /api/auth/anonymous)

if [[ -z "$VIDEO_ID" ]]; then
  echo "Usage: $0 <VIDEO_ID> [TOKEN] [SESSION]" >&2
  exit 1
fi

# A random per-guest token. It is sent both as a cookie and (at auth time) in the
# body, and it becomes the identity of the throwaway anonymous account.
# uuidgen isn't installed everywhere (e.g. GitHub's Ubuntu runners), so Linux's
# kernel UUID source is the fallback.
if [[ -z "$TOKEN" ]]; then
  if command -v uuidgen >/dev/null 2>&1; then
    TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  else
    TOKEN="$(cat /proc/sys/kernel/random/uuid)"
  fi
fi
COOKIE="your-fantasy-single-video-buyer-token=${TOKEN}"

if [[ "$VERBOSE" -eq 1 ]]; then
  echo "Video ID    : ${VIDEO_ID}"
  echo "Guest token : ${TOKEN}"
  echo
fi

# request RETRY_MODE LABEL -- <curl args...>
#   RETRY_MODE: "retry" = retry on non-2xx with exponential backoff, up to
#               RETRY_MAX_ATTEMPTS total attempts (for steps 1, 2, 3 and 6 —
#               those can hit transient server hiccups unrelated to the videoId).
#               "until-paywall" = like "retry", except HTTP 402 (the paywall)
#               is an expected answer: it returns 1 right away, without
#               retrying or exiting, so the step 5 loop can stop.
#               "no-retry" = fail immediately on the first non-2xx (for step
#               4 — a non-2xx there is a real, permanent rejection: the video
#               or segment doesn't exist, so retrying would be pointless).
# Runs curl and exits the script with an error if every attempt returns a
# non-2xx HTTP status; the error shows who answered (Cloudflare or the site
# itself, from the response headers) and the start of the response body.
# When VERBOSE=1, also prints the label, response body and HTTP status for
# each attempt as it runs. On success the response body is left in the
# global $RESPONSE_BODY for the caller to parse.
HEADERS_FILE="$(mktemp)"
trap 'rm -f "$HEADERS_FILE"' EXIT
request() {
  local retry_mode="$1"; shift
  local label="$1"; shift

  local max_attempts=1
  if [[ "$retry_mode" != "no-retry" ]]; then
    max_attempts="$RETRY_MAX_ATTEMPTS"
  fi

  local attempt raw status body delay
  for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
    if [[ "$VERBOSE" -eq 1 ]]; then
      if [[ "$attempt" -gt 1 ]]; then
        echo "--- ${label} (attempt ${attempt}/${max_attempts}) ---"
      else
        echo "--- ${label} ---"
      fi
    fi

    # The `|| true` keeps a curl-level failure (connection refused, DNS,
    # timeout — not just a bad HTTP status) from tripping `set -e` and
    # killing the script outright; it falls through to the same retry path
    # below as any other failed attempt instead.
    : > "$HEADERS_FILE"
    raw="$(curl -s --compressed -D "$HEADERS_FILE" -w '\n%{http_code}' "$@" || true)"
    status="${raw##*$'\n'}"
    body="${raw%$'\n'*}"
    # curl itself failing (connection refused, DNS, timeout) leaves $status
    # empty rather than a real HTTP code; label that case explicitly.
    local status_display="${status:-<curl error / no response>}"

    if [[ "$VERBOSE" -eq 1 ]]; then
      echo "$body"
      echo "HTTP $status_display"
      echo
    fi

    if [[ "$status" =~ ^2[0-9][0-9]$ ]]; then
      RESPONSE_BODY="$body"
      return 0
    fi

    if [[ "$retry_mode" == "until-paywall" && "$status" == "402" ]]; then
      RESPONSE_BODY="$body"
      return 1
    fi

    if [[ "$attempt" -lt "$max_attempts" ]]; then
      # Handle HTTP 429 rate limiting: honor the server's retryAfterSeconds
      # when provided, otherwise fall back to exponential backoff.
      local retry_after=0
      if [[ "$status" == "429" ]]; then
        retry_after="$(jq -r '.retryAfterSeconds // 0' <<< "$body" 2>/dev/null || echo 0)"
      fi
      if [[ "$retry_after" -gt 0 ]]; then
        delay="$retry_after"
      else
        delay=$(( RETRY_BASE_DELAY * (2 ** (attempt - 1)) ))
      fi
      echo "WARN: ${label} failed with HTTP ${status_display} (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..." >&2
      sleep "$delay"
    fi
  done

  echo "ERROR: ${label} failed with HTTP ${status_display} after ${max_attempts} attempt(s)" >&2
  local headers
  headers="$(grep -i -E '^(server|cf-mitigated|cf-ray|content-type):' "$HEADERS_FILE" | tr -d '\r' | tr '\n' ' ' || true)"
  echo "  response headers: ${headers:-<none>}" >&2
  echo "  response body: $(printf '%s' "$body" | tr -s '[:space:]' ' ' | cut -c1-300)" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# STEP 1 — Unlock the first segment (unauthenticated, guided)
#
# Calls /api/videos/{ID}/guest-first-unlock with just the buyer-token cookie.
# This primes the anonymous session before registering an account. The server
# returns the unlocked segment details without requiring a session token.
# Retries on failure since this is not tied to the videoId being invalid.
# ---------------------------------------------------------------------------
request retry "STEP 1: POST /api/videos/${VIDEO_ID}/guest-first-unlock" \
  -X POST "${BASE}/api/videos/${VIDEO_ID}/guest-first-unlock" \
  -H "Cookie: ${COOKIE}" \
  "${BROWSER_HEADERS[@]}" \
  --max-time 30

# ---------------------------------------------------------------------------
# STEP 2 — Create the anonymous account (skipped if SESSION was provided)
#
# Registers a guest user keyed by our token and returns a signed `sessionToken`
# (a ~1 year JWT-like bearer). We capture that token for the authenticated
# steps below. Retries on failure: a non-2xx here is not tied to the video
# being fetched, so it's worth a few attempts before giving up.
# ---------------------------------------------------------------------------
if [[ -z "$SESSION" ]]; then
  request retry "STEP 2: POST /api/auth/anonymous" \
    -X POST "${BASE}/api/auth/anonymous" \
    -H "Content-Type: application/json" \
    -H "Cookie: ${COOKIE}" \
    -d "{\"token\":\"${TOKEN}\",\"language\":\"en\",\"countryCode\":\"VN\"}" \
    "${BROWSER_HEADERS[@]}" \
    --max-time 30
  # Pull the bearer token out of the JSON for the next requests.
  SESSION="$(echo "$RESPONSE_BODY" | sed -n 's/.*"sessionToken":"\([^"]*\)".*/\1/p')"
fi
AUTH="Authorization: Bearer ${SESSION}"

# ---------------------------------------------------------------------------
# STEP 3 — Claim single-video purchases
#
# Claims any purchases associated with the buyer token. Returns claimed
# video count and unlocked segment count. Retries on failure since this is
# not tied to the videoId being invalid.
# ---------------------------------------------------------------------------
request retry "STEP 3: POST /api/me/single-video-purchases/claim" \
  -X POST "${BASE}/api/me/single-video-purchases/claim" \
  -H "Content-Type: application/json" \
  -H "$AUTH" \
  -H "Cookie: ${COOKIE}" \
  -d "{\"buyerToken\":\"${TOKEN}\"}" \
  "${BROWSER_HEADERS[@]}" \
  --max-time 30

# ---------------------------------------------------------------------------
# STEP 4 — Claim the free first segment onto the account
#
# Binds the anonymous "first free look" (segment_1) to the now-authenticated
# guest. Without this the session endpoint in step 6 returns 404
# VIDEO_NOT_FOUND. The server validates the segmentId: only the real first
# hidden segment is accepted (claiming e.g. segment_2 returns 400
# GUEST_FIRST_UNLOCK_SEGMENT_MISMATCH).
# Note: step 1 (guest-first-unlock, unauthenticated) already unlocks segment_1,
# so step 4 may return 409 ALREADY_CLAIMED when reusing a session across
# videos — that is not an error, we simply skip it.
# No retry here: other non-2xx responses mean the videoId doesn't exist / doesn't
# match — a real, permanent rejection, not a transient blip — so it must fail
# immediately.
# ---------------------------------------------------------------------------
: > "$HEADERS_FILE"
step4_raw="$(curl -s --compressed -D "$HEADERS_FILE" -w '\n%{http_code}' -X POST "${BASE}/api/me/guest-first-unlocks/claim" \
  -H "Content-Type: application/json" \
  -H "$AUTH" \
  -H "Cookie: ${COOKIE}" \
  -d "{\"videoId\":\"${VIDEO_ID}\",\"segmentId\":\"${VIDEO_ID}_segment_1\"}" \
  "${BROWSER_HEADERS[@]}" \
  --max-time 30 || true)"
step4_status="${step4_raw##*$'\n'}"
step4_body="${step4_raw%$'\n'*}"
if [[ "$step4_status" =~ ^2[0-9][0-9]$ ]]; then
  RESPONSE_BODY="$step4_body"
elif [[ "$step4_status" == "409" ]]; then
  echo "WARN: STEP 4: guest-first-unlocks/claim already claimed for this session (skipping; step 1 already unlocked segment_1)" >&2
else
  echo "ERROR: STEP 4: POST /api/me/guest-first-unlocks/claim failed with HTTP ${step4_status}" >&2
  echo "  response body: $(printf '%s' "$step4_body" | tr -s '[:space:]' ' ' | cut -c1-300)" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# STEP 5 — Continue through every unlockable hidden segment
#
# Each call advances playback and unlocks the next segment. It reports
# source:"coin", but a fresh guest starts with a 10-coin balance and the
# second unlock is a promo (balance stays 10). Once the balance can't cover
# the next segment the endpoint answers HTTP 402 with a paywall object, which
# ends the loop — in practice right after that one promo unlock. The loop also
# stops on any 2xx outcome other than "unlock", and after CONTINUE_MAX_UNLOCKS
# unlocks. Other non-2xx responses are retried, since transient ones have been
# observed here that clear up on a simple retry.
# ---------------------------------------------------------------------------
for (( unlock = 1; unlock <= CONTINUE_MAX_UNLOCKS; unlock++ )); do
  request until-paywall "STEP 5: POST /api/videos/${VIDEO_ID}/continue" \
    -X POST "${BASE}/api/videos/${VIDEO_ID}/continue" \
    -H "Content-Type: application/json" \
    -H "$AUTH" \
    -H "Cookie: ${COOKIE}" \
    "${BROWSER_HEADERS[@]}" \
    --max-time 30 || break
  [[ "$(jq -r '.outcome' <<< "$RESPONSE_BODY")" == "unlock" ]] || break
done

# ---------------------------------------------------------------------------
# STEP 6 — Read the session state
#
# Returns the whole video: title, tags, the current (public) segment_0 and the
# list of hidden segments. Every segment, locked or not, carries durationMs
# and dimensions; only unlocked ones (segment_0 and the segments unlocked in
# steps 4-5) carry the audio fields.
# Retries on failure, same rationale as step 2.
# ---------------------------------------------------------------------------
request retry "STEP 6: GET /api/videos/${VIDEO_ID}/session?language=en" \
  -X GET "${BASE}/api/videos/${VIDEO_ID}/session?language=en" \
  -H "$AUTH" \
  -H "Cookie: ${COOKIE}" \
  "${BROWSER_HEADERS[@]}" \
  --max-time 30

# Strip the session down to the kept fields (see header comment). Filtering
# entries instead of building new objects preserves the server's key order and
# leaves out keys the server didn't send rather than adding them as null.
jq -c --arg apostrophe "'" '
  def only($names): with_entries(select(.key | IN($names[])));
  ["id", "segmentIndex", "visibility", "locked", "aspectRatio", "width",
   "height", "durationMs", "audioLanguages", "publishedAudioVariant",
   "speechLanguage", "hasHumanSpeech"] as $segment_fields
  | only(["videoId", "title", "tags", "currentSegment",
          "unlockedHiddenSegmentCount", "hiddenSegments"])
  | (.title | strings) |= gsub("[‘’]"; $apostrophe)
  | .currentSegment |= only($segment_fields)
  | .hiddenSegments |= map(only($segment_fields))
' <<< "$RESPONSE_BODY"
