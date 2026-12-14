#!/usr/bin/env bash
#
# yfantasy-collect.sh — fetch the yfantasy.me videos that yfantasy.json does
# not have yet through yfantasy-flow.sh, and re-fetch the stored videos whose
# audio languages changed.
#
# Usage: ./yfantasy-collect.sh [START_ID]
#
# Which videos exist is read from the public feed, in a single request that
# needs no guest account:
#   GET /api/videos/feed?limit=1000&language=en
# It lists every published video along with its publicSegment (the same
# segment_0 stored as currentSegment). Video IDs are not contiguous (e.g.
# 10088-10140 were skipped: 10087 is followed by 10141), so the IDs to fetch
# are taken from this list instead of counting up from the last stored ID.
# A video taken down from the site drops off the list (its session endpoint
# answers VIDEO_NOT_FOUND as well); its stored object is kept.
#
# Videos fetched, in ascending videoId order:
#   - START_ID given: every listed video with videoId >= START_ID, stored or
#     not (a way to force a re-fetch).
#   - Otherwise: every listed video not in yfantasy.json yet (all of them
#     when the file doesn't exist).
#   - Audio check: the site sometimes adds audio languages to existing
#     videos. Every other stored video whose listed publicSegment has
#     different audioLanguages or publishedAudioVariant from its stored
#     currentSegment is re-fetched, so the unlocked hidden segments' audio
#     fields are refreshed too.
#
# Each video is fetched with
#   ./yfantasy-flow.sh <ID> [TOKEN] [SESSION]
# which must be in quiet mode (VERBOSE=0), so its only stdout output is the
# one-line session JSON object, already stripped of segment playback URLs and
# asset keys. A video whose fetch fails is skipped with a warning: a new one
# is tried again on the next run, a re-fetched one keeps its stored object.
# After MAX_CONSECUTIVE_FAILURES failures in a row the run stops fetching,
# since the site is then most likely down or blocking requests.
#
# Registration is done ONCE per run (Option C): a single anonymous account is
# created and its buyer-token cookie + session token are reused for every
# video fetch, avoiding the per-registration rate limit. If the session fails
# mid-run, a new registration is attempted.
#
# On exit, the objects fetched THIS run are merged into yfantasy.json (a
# fetched object replaces the stored one with the same videoId), sorted by
# videoId, highest first.
#
# Exit status:
#   0  every planned fetch succeeded (or there was nothing to fetch).
#   1  nothing was done, yfantasy.json is untouched: the feed couldn't be
#      read, yfantasy.json exists but isn't a JSON array, or the merge failed.
#   2  some fetches failed or weren't tried; what was fetched is still
#      written to yfantasy.json.
#
# Requires: bash, curl, jq
#
set -uo pipefail   # no -e: each yfantasy-flow.sh call's exit status is
                    # inspected explicitly so one failure doesn't end the run

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_SCRIPT="${SCRIPT_DIR}/yfantasy-flow.sh"
OUTPUT_FILE="${SCRIPT_DIR}/yfantasy.json"

# The feed has no pagination: one request with a limit well above the number
# of published videos returns all of them.
FEED_LIMIT=1000
FEED_URL="https://yfantasy.me/api/videos/feed?limit=${FEED_LIMIT}&language=en"

MAX_CONSECUTIVE_FAILURES=3

if [[ ! -x "$FLOW_SCRIPT" ]]; then
  echo "ERROR: ${FLOW_SCRIPT} not found or not executable" >&2
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq is required but not found on PATH" >&2
  exit 1
fi

START_ID=""
if [[ $# -ge 1 ]]; then
  if [[ ! "$1" =~ ^[0-9]+$ ]]; then
    echo "ERROR: START_ID argument must be a non-negative integer, got: $1" >&2
    exit 1
  fi
  START_ID="$1"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR" "${OUTPUT_FILE}.new"' EXIT
STORED_FILE="${TMP_DIR}/stored.json"     # yfantasy.json, or [] if none yet
FEED_FILE="${TMP_DIR}/feed.json"
FETCHED_FILE="${TMP_DIR}/fetched.ndjson" # one fetched object per line
SESSION_FILE="${TMP_DIR}/session.txt"    # TOKEN and SESSION for reuse
: > "$FETCHED_FILE"
: > "$SESSION_FILE"

if [[ -f "$OUTPUT_FILE" ]]; then
  if ! jq -e 'type == "array"' "$OUTPUT_FILE" >/dev/null 2>&1; then
    echo "ERROR: ${OUTPUT_FILE} is not a JSON array; fix or remove it first" >&2
    exit 1
  fi
  cp "$OUTPUT_FILE" "$STORED_FILE"
  echo "Read $(jq 'length' "$STORED_FILE") stored video(s) from ${OUTPUT_FILE}" >&2
else
  echo "[]" > "$STORED_FILE"
  echo "No ${OUTPUT_FILE} found: fetching every listed video" >&2
fi

if ! curl -sf --retry 2 --max-time 60 "$FEED_URL" -o "$FEED_FILE" \
  || ! jq -e '.items | type == "array" and length > 0' "$FEED_FILE" >/dev/null 2>&1; then
  echo "ERROR: could not read the video list from ${FEED_URL}" >&2
  exit 1
fi
LISTED="$(jq '.items | length' "$FEED_FILE")"
echo "The feed lists ${LISTED} video(s)." >&2
if [[ "$LISTED" -ge "$FEED_LIMIT" ]]; then
  echo "WARN: the feed returned ${FEED_LIMIT} videos, its limit; the list may be cut short, raise FEED_LIMIT" >&2
fi

# The videos to fetch, one per line, in ascending videoId order:
#   <id> new                        listed, not stored (or >= START_ID)
#   <id> refetch                    stored, >= START_ID
#   <id> audio <stored> -> <listed> stored, audio fields changed
PLAN="$(jq -rn --slurpfile stored "$STORED_FILE" --slurpfile feed "$FEED_FILE" --arg start "$START_ID" '
  def audio: {audioLanguages: (.audioLanguages // []), publishedAudioVariant};
  ($stored[0] | map({key: .videoId, value: .}) | from_entries) as $have
  | $feed[0].items
  | sort_by(.id | tonumber)[]
  | .id as $id
  | $have[$id] as $old
  | if $start != "" and ($id | tonumber) >= ($start | tonumber) then
      "\($id) \(if $old == null then "new" else "refetch" end)"
    elif $old == null then
      if $start == "" then "\($id) new" else empty end
    elif ($old.currentSegment | audio) != (.publicSegment | audio) then
      "\($id) audio \($old.currentSegment | audio | tojson) -> \(.publicSegment | audio | tojson)"
    else
      empty
    end
')" || { echo "ERROR: could not compare the feed with ${OUTPUT_FILE}" >&2; exit 1; }

PLANNED="$(grep -c . <<< "$PLAN")"
NEW=0
REFETCHED=0
FAILED=0
CONSECUTIVE_FAILURES=0

# ---------------------------------------------------------------------------
# Option C: Register once, reuse session across all videos.
# We generate a buyer token, call guest-first-unlock + auth/anonymous once
# for the first planned video, then pass TOKEN+SESSION to every subsequent
# yfantasy-flow.sh call (which skips /api/auth/anonymous).
# ---------------------------------------------------------------------------
register_session() {
  local first_id="$1"
  local token cookie
  token="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  cookie="your-fantasy-single-video-buyer-token=${token}"

  # STEP 1: guest-first-unlock (unauthenticated, just cookie)
  local raw status body
  raw="$(curl -s --compressed -D - -w '\n%{http_code}' -X POST "https://yfantasy.me/api/videos/${first_id}/guest-first-unlock" \
    -H "Cookie: ${cookie}" \
    -H "Accept: */*" -H "Accept-Encoding: gzip, deflate" -H "Accept-Language: en-US,en;q=0.9" \
    -H "Connection: keep-alive" -H "Origin: https://yfantasy.me" -H "Referer: https://yfantasy.me/en" \
    -H 'sec-ch-ua: "Google Chrome";v="159", "Not/A)Brand";v="8", "Chromium";v="159"' \
    -H "sec-ch-ua-mobile: ?0" -H 'sec-ch-ua-platform: "macOS"' \
    -H "Sec-Fetch-Dest: empty" -H "Sec-Fetch-Mode: cors" -H "Sec-Fetch-Site: same-origin" \
    -H "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36" \
    --max-time 30 || true)"
  status="${raw##*$'\n'}"
  body="${raw%$'\n'*}"
  if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
    echo "WARN: registration STEP 1 failed for video ${first_id} with HTTP ${status}" >&2
    return 1
  fi

  # STEP 2: auth/anonymous (registers guest, returns sessionToken)
  raw="$(curl -s --compressed -D - -w '\n%{http_code}' -X POST "https://yfantasy.me/api/auth/anonymous" \
    -H "Content-Type: application/json" -H "Cookie: ${cookie}" \
    -H "Accept: */*" -H "Accept-Encoding: gzip, deflate" -H "Accept-Language: en-US,en;q=0.9" \
    -H "Connection: keep-alive" -H "Origin: https://yfantasy.me" -H "Referer: https://yfantasy.me/en" \
    -H 'sec-ch-ua: "Google Chrome";v="159", "Not/A)Brand";v="8", "Chromium";v="159"' \
    -H "sec-ch-ua-mobile: ?0" -H 'sec-ch-ua-platform: "macOS"' \
    -H "Sec-Fetch-Dest: empty" -H "Sec-Fetch-Mode: cors" -H "Sec-Fetch-Site: same-origin" \
    -H "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36" \
    -d "{\"token\":\"${token}\",\"language\":\"en\",\"countryCode\":\"VN\"}" --max-time 30 || true)"
  status="${raw##*$'\n'}"
  body="${raw%$'\n'*}"
  if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
    echo "WARN: registration STEP 2 (auth/anonymous) failed with HTTP ${status}" >&2
    echo "  body: $(printf '%s' "$body" | cut -c1-300)" >&2
    return 1
  fi

  local session
  session="$(echo "$body" | sed -n 's/.*"sessionToken":"\([^"]*\)".*/\1/p')"
  if [[ -z "$session" ]]; then
    echo "WARN: no sessionToken in auth/anonymous response" >&2
    return 1
  fi

  echo "${token}" > "$SESSION_FILE"
  echo "${session}" >> "$SESSION_FILE"
  echo "Registered guest session (token=${token}, session=${session:0:20}...)" >&2
  return 0
}

# Register once for the first planned video (if there is one).
FIRST_ID="$(echo "$PLAN" | head -1 | awk '{print $1}')"
SESSION=""
TOKEN=""
if [[ -n "$FIRST_ID" ]]; then
  if ! register_session "$FIRST_ID"; then
    echo "ERROR: could not register guest session; aborting." >&2
    exit 1
  fi
  TOKEN="$(head -1 "$SESSION_FILE")"
  SESSION="$(sed -n '2p' "$SESSION_FILE")"
fi

while read -r id reason detail; do
  [[ -n "$id" ]] || continue
  case "$reason" in
    new)     echo "Fetching new video ${id}..." >&2 ;;
    refetch) echo "Re-fetching video ${id}..." >&2 ;;
    audio)   echo "Audio info of video ${id} changed: ${detail}; re-fetching..." >&2 ;;
  esac

  # </dev/null: the loop's stdin is $PLAN, which the flow must not consume.
  RESPONSE="$("$FLOW_SCRIPT" "$id" "$TOKEN" "$SESSION" </dev/null)"
  STATUS=$?
  if [[ $STATUS -eq 0 ]] && jq -e --arg id "$id" '.videoId == $id' <<< "$RESPONSE" >/dev/null 2>&1; then
    echo "$RESPONSE" >> "$FETCHED_FILE"
    CONSECUTIVE_FAILURES=0
    if [[ "$reason" == "new" ]]; then
      NEW=$((NEW + 1))
    else
      REFETCHED=$((REFETCHED + 1))
    fi
    continue
  fi

  FAILED=$((FAILED + 1))
  CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES + 1))
  if [[ "$reason" == "new" ]]; then
    echo "WARN: yfantasy-flow.sh failed for video ${id} (exit ${STATUS}); it will be tried again next run." >&2
  else
    echo "WARN: yfantasy-flow.sh failed for video ${id} (exit ${STATUS}); keeping its stored object." >&2
  fi
  if [[ $CONSECUTIVE_FAILURES -ge $MAX_CONSECUTIVE_FAILURES ]]; then
    echo "STOP: ${CONSECUTIVE_FAILURES} fetches failed in a row — not fetching the remaining videos this run." >&2
    break
  fi
done <<< "$PLAN"

NOT_TRIED=$((PLANNED - NEW - REFETCHED - FAILED))
echo "Planned ${PLANNED} fetch(es): ${NEW} new and ${REFETCHED} re-fetched video(s), ${FAILED} failed, ${NOT_TRIED} not tried." >&2

if [[ $((NEW + REFETCHED)) -eq 0 && -f "$OUTPUT_FILE" ]]; then
  echo "Nothing new collected; ${OUTPUT_FILE} left unchanged." >&2
else
  # Merge: stored objects first, then the fetched ones, so a fetched object
  # overwrites the stored one with the same videoId; then sort highest first.
  if ! jq -s '
    reduce (.[0][], .[1:][]) as $video ({}; .[$video.videoId] = $video)
    | [.[]] | sort_by(.videoId | tonumber) | reverse
  ' "$STORED_FILE" "$FETCHED_FILE" > "${OUTPUT_FILE}.new"; then
    echo "ERROR: could not merge the fetched videos; ${OUTPUT_FILE} left unchanged." >&2
    exit 1
  fi
  mv "${OUTPUT_FILE}.new" "$OUTPUT_FILE"
  echo "Wrote $(jq 'length' "$OUTPUT_FILE") item(s) to ${OUTPUT_FILE}" >&2
fi

if [[ $((FAILED + NOT_TRIED)) -gt 0 ]]; then
  echo "ERROR: $((FAILED + NOT_TRIED)) of ${PLANNED} planned fetch(es) did not succeed; see the warnings above." >&2
  exit 2
fi
