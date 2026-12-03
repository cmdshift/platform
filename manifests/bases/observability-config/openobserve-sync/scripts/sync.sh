#!/bin/sh -eu
# Reconcile destinations, dashboards, and alerts into OpenObserve via its
# REST API (OSS has no CRDs/CLI for these). Git is the source of truth:
# each object is diffed against live (Git-owned, O2-storable fields only)
# and PUT/deleted/created per object — never wiped — so a no-op run
# changes nothing and alert state (level_since, silence) survives.
# Streams stay seed-only: data-plane names, not config.

O2_URL="${O2_URL:-http://openobserve.observability.svc:5080}"
ORG="${ORG:-default}"
AUTH="$O2_USER:$O2_PASS"
MAX_STREAM_RETRIES="${MAX_STREAM_RETRIES:-10}"

log() { echo "openobserve-sync: $*" >&2; }
log "target=$O2_URL org=$ORG user=${O2_USER:-unset}"

# req METHOD PATH [BODY_FILE] -> writes response BODY to stdout, and logs
# everything (status + body) to stderr; sets $REQ_STATUS
# PATH is appended under /api/$ORG/ — EXCEPT when it starts with "//", which
# nests at /api/ directly (the v2 alerts API lives at /api/v2/{org}/alerts:
# v2 before org, so org-first spelling 404s)
REQ_STATUS=0
req() {
  method=$1; path=$2; body=${3:-}
  case "$path" in
    //*) url="$O2_URL/api${path#/}" ;;
    *)   url="$O2_URL/api/$ORG/$path" ;;
  esac
  tmp_body=$(mktemp)
  tmp_hdr=$(mktemp)
  if [ -n "$body" ]; then
    curl -s -D "$tmp_hdr" -o "$tmp_body" -u "$AUTH" -X "$method" \
      -H 'Content-Type: application/json' -d @"$body" "$url" || true
  else
    curl -s -D "$tmp_hdr" -o "$tmp_body" -u "$AUTH" -X "$method" "$url" || true
  fi
  REQ_STATUS=$(head -n1 "$tmp_hdr" | awk '{print $2}')
  log "REQ $method $path -> status=${REQ_STATUS:-none}"
  if [ "${REQ_STATUS:-none}" = "none" ] || [ "$REQ_STATUS" -ge 400 ] 2>/dev/null; then
    log "REQ $url failed, response body:"
    log "$(cat "$tmp_body" | head -c 500)"
  fi
  cat "$tmp_body"
  rm -f "$tmp_body" "$tmp_hdr"
}

req_ok() {
  req "$@"
  [ "$REQ_STATUS" -ge 200 ] && [ "$REQ_STATUS" -lt 300 ] 2>/dev/null
}

# Compare a live object against its Git payload: 0 = equal, 1 = differs,
# 2 = jq error. Semantic equality — null-valued keys are dropped on both
# sides (O2 omits them on store) and numbers compare by value, not text
# (O2 re-serializes 1 as 1.0).
alerts_eq() {
  live_alert=$1; git_file=$2
  rc=0
  printf '%s' "$live_alert" | jq -e --slurpfile g "$git_file" '
    ($g[0] | walk(if type == "object" then with_entries(select(.value != null)) else . end)
              | del(.title, .severity, .docs_url, .source)) as $gn
    | walk(if type == "object" then with_entries(select(.value != null)) else . end)
    | with_entries(select(.key as $k | ($gn | keys) | index($k)))
    | . == $gn' >/dev/null || rc=$?
  [ "$rc" -le 1 ] || return 2
  return "$rc"
}

# Same contract; dashboardId/owner/created/role are server-assigned, and
# panel config.min is stripped on both sides — O2 drops it on store (the
# walk is shape-agnostic: panels nest differently per dashboard version).
dashboards_eq() {
  live_body_file=$1; git_file=$2
  rc=0
  jq -e -n --slurpfile a "$live_body_file" --slurpfile b "$git_file" '
    def norm: walk(if type == "object" then with_entries(select(.value != null)) else . end)
      | del(.dashboardId, .owner, .created, .role)
      | walk(if type == "object" and has("config") then .config |= del(.min?) else . end);
    ($a[0] | norm) == ($b[0] | norm)' >/dev/null || rc=$?
  [ "$rc" -le 1 ] || return 2
  return "$rc"
}

# Same contract; the live entry is projected onto the Git keys because the
# server defaults (metadata, method, skip_tls_verify, url) are absent from
# Git payloads.
dest_eq() {
  live_entry=$1; git_file=$2
  rc=0
  printf '%s' "$live_entry" | jq -e --slurpfile g "$git_file" '
    ($g[0] | walk(if type == "object" then with_entries(select(.value != null)) else . end)) as $gn
    | walk(if type == "object" then with_entries(select(.value != null)) else . end)
    | with_entries(select(.key as $k | ($gn | keys) | index($k)))
    | . == $gn' >/dev/null || rc=$?
  [ "$rc" -le 1 ] || return 2
  return "$rc"
}

# ---------- destinations first (alerts reference them) ----------
sync_destinations() {
  log "destinations dir contents: $(ls /destinations 2>&1)"
  for f in /destinations/*.json; do
    [ -f "$f" ] || { log "missing $f"; exit 1; }
  done
  live_destinations=$(req_ok GET "alerts/destinations") ||
    { log "destinations list GET failed"; exit 1; }
  git_dest_names=$(jq -sr 'map(.name)' /destinations/*.json) ||
    { log "jq failed reading /destinations"; exit 1; }
  # removals first: live names absent from Git are deleted — nothing
  # Git-desired is touched in this pass
  removals_file=$(mktemp)
  printf '%s' "$live_destinations" | jq -r --argjson g "$git_dest_names" \
    '.[]? | .name as $n | select(($g | index($n)) | not)' > "$removals_file" ||
    { rm -f "$removals_file"; log "jq failed computing destination removals"; exit 1; }
  while read -r name; do
    [ -n "$name" ] || continue
    req_ok DELETE "alerts/destinations/$name" >/dev/null ||
      { rm -f "$removals_file"; log "destination delete failed: $name"; exit 1; }
    log "destination deleted: $name"
  done < "$removals_file"
  rm -f "$removals_file"
  for f in /destinations/*.json; do
    log "destination file head: $(head -c 120 "$f")"
    name=$(jq -r '.name' "$f") || { log "jq failed on $f"; exit 1; }
    live_entry=$(printf '%s' "$live_destinations" | jq -c --arg n "$name" \
      '[.. | objects | select(.name? == $n)] | first // empty') ||
      { log "jq failed selecting destination: $name"; exit 1; }
    if [ -n "$live_entry" ]; then
      rc=0
      dest_eq "$live_entry" "$f" || rc=$?
      case $rc in
        0) log "destination up to date: $name" ;;
        1) req_ok PUT "alerts/destinations/$name" "$f" >/dev/null ||
             { log "destination update failed: $name"; exit 1; }
           log "destination updated: $name" ;;
        *) log "destination compare failed: $name"; exit 1 ;;
      esac
    else
      req_ok POST "alerts/destinations" "$f" >/dev/null && log "destination created: $name"
    fi
  done
}

stream_exists() {
  stream_name=$1; stream_type=$2
  streams_list=$(req_ok GET "streams?type=$stream_type" || echo '{}')
  echo "$streams_list" | jq -r --arg s "$stream_name" \
    '[.. | objects | select(.name? == $s) | .name] | first // empty' || true
}

seed_metrics_stream() {
  stream_name=$1
  seed_value=0
  [ "${2:-0}" = "now" ] && seed_value=$(date +%s)
  seed_file=$(mktemp)
  echo "[{\"__name__\": \"$stream_name\", \"__type__\": \"gauge\", \"value\": $seed_value, \"_timestamp\": $(date +%s)000000}]" > "$seed_file"
  req_ok POST "ingest/metrics/_json" "$seed_file" >/dev/null && log "stream seeded: $stream_name (metrics)"
  rm -f "$seed_file"
}

seed_logs_stream() {
  stream_name=$1
  seed_file=$(mktemp)
  echo "[{\"_timestamp\": $(date +%s)000000, \"message\": \"seed\"}]" > "$seed_file"
  req_ok POST "$stream_name/_json" "$seed_file" >/dev/null && log "stream seeded: $stream_name (logs)"
  rm -f "$seed_file"
}

# /streams holds per-dashboard manifests, each a JSON array of
# {"stream": "<name>", "type": "metrics"|"logs"} — seed only missing streams,
# so dashboards render instead of showing empty until real data arrives.
# "seed": "now" seeds the CURRENT epoch instead of 0 — required for
# timestamp-style gauges (velero_backup_last_successful_timestamp): a 0 value
# reads as "last success at epoch 0" and would fire the staleness alert.
seed_streams() {
  for f in /streams/*.json; do
    [ -f "$f" ] || return 0
    entries=$(jq 'length' "$f")
    i=0
    while [ "$i" -lt "$entries" ]; do
      entry=$(jq -c ".[$i]" "$f")
      stream_name=$(echo "$entry" | jq -r '.stream')
      stream_type=$(echo "$entry" | jq -r '.type')
      seed=$(echo "$entry" | jq -r '.seed // "0"')
      [ -n "$stream_name" ] && [ "$stream_name" != "null" ] || { log "no stream in $f"; exit 1; }
      # the `up` stream must never be touched here (no fake up=1 rows)
      if [ "$stream_name" = "up" ]; then
        log "refusing to seed protected stream: up"
        i=$((i + 1))
        continue
      fi
      if [ -n "$(stream_exists "$stream_name" "$stream_type")" ]; then
        log "stream exists: $stream_name"
      else
        case $stream_type in
          metrics) seed_metrics_stream "$stream_name" "$seed" ;;
          logs) seed_logs_stream "$stream_name" ;;
          *) log "unknown stream_type for $f: $stream_type"; exit 1 ;;
        esac
      fi
      i=$((i + 1))
    done
  done
}

dashboard_id_for_title() {
  title=$1
  existing_dashboards=$(req_ok GET "dashboards" || echo '{}')
  # v1.0 list shape: each entry carries dashboard_id (snake, entry level) and a
  # version-nested body (v5.dashboardId, camel) — walk every object with a
  # matching title and take whichever id field exists
  echo "$existing_dashboards" | jq -r --arg t "$title" \
    '[.. | objects | select(.title? == $t) | (.dashboardId // .dashboard_id // empty)] | first // empty'
}

# PUT requires ?folder= (the folder ID), which GET-by-id does not return —
# looked up from a fresh list entry right before the update
dashboard_folder_for_id() {
  id=$1
  existing_dashboards=$(req_ok GET "dashboards") ||
    { log "dashboards list GET failed"; exit 1; }
  echo "$existing_dashboards" | jq -r --arg i "$id" \
    '[.dashboards[]? | select(.dashboard_id == $i) | .folder_id] | first // empty' ||
    { log "jq failed selecting dashboard folder: $id"; exit 1; }
}

create_dashboard() {
  f=$1
  req_ok POST "dashboards" "$f" >/dev/null
  log "dashboard created: $(jq -r '.title' "$f")"
}

# dashboards: reconcile per object; the list is re-fetched per file —
# concurrent sync runs (Job retries) race the snapshot and create
# duplicates otherwise
sync_dashboards() {
  # ! -path '*/..*' skips kubelet's projected-volume internals (..data /
  # ..20xx_* symlink targets) — without it every dashboard is walked twice
  dash_files=$(find /dashboards -name '*.json' ! -path '*/..*' | sort)
  [ -n "$dash_files" ] || return 0
  live_dashboards=$(req_ok GET "dashboards") ||
    { log "dashboards list GET failed"; exit 1; }
  git_dash_titles=$(jq -sr 'map(.title)' $dash_files) ||
    { log "jq failed reading /dashboards"; exit 1; }
  # removals first: live titles absent from Git are deleted by dashboard_id
  removals_file=$(mktemp)
  printf '%s' "$live_dashboards" | jq -r --argjson g "$git_dash_titles" \
    '.dashboards[]? | .title as $t | select(($g | index($t)) | not) | [.dashboard_id, .title] | @tsv' \
    > "$removals_file" ||
    { rm -f "$removals_file"; log "jq failed computing dashboard removals"; exit 1; }
  while IFS="$(printf '\t')" read -r dash_id dash_title; do
    [ -n "$dash_id" ] || continue
    req_ok DELETE "dashboards/$dash_id" >/dev/null ||
      { rm -f "$removals_file"; log "dashboard delete failed: $dash_title"; exit 1; }
    log "dashboard deleted: $dash_title"
  done < "$removals_file"
  rm -f "$removals_file"
  for f in $dash_files; do
    title=$(jq -r '.title' "$f") || { log "jq failed on $f"; exit 1; }
    dash_id=$(dashboard_id_for_title "$title")
    if [ -z "$dash_id" ]; then
      create_dashboard "$f"
      continue
    fi
    resp_file=$(mktemp)
    req_ok GET "dashboards/$dash_id" > "$resp_file" ||
      { rm -f "$resp_file"; log "dashboard GET failed: $title ($dash_id)"; exit 1; }
    dash_hash=$(jq -r '.hash // empty' "$resp_file") ||
      { rm -f "$resp_file"; log "jq failed on dashboard body: $title"; exit 1; }
    [ -n "$dash_hash" ] ||
      { rm -f "$resp_file"; log "dashboard body has no hash: $title"; exit 1; }
    body_file=$(mktemp)
    jq -c '.[("v" + (.version|tostring))]' "$resp_file" > "$body_file" ||
      { rm -f "$resp_file" "$body_file"; log "jq failed extracting dashboard body: $title"; exit 1; }
    rm -f "$resp_file"
    rc=0
    dashboards_eq "$body_file" "$f" || rc=$?
    rm -f "$body_file"
    case $rc in
      0) log "dashboard up to date: $title ($dash_id)" ;;
      1) folder_id=$(dashboard_folder_for_id "$dash_id")
         [ -n "$folder_id" ] ||
           { log "dashboard folder not found: $title ($dash_id)"; exit 1; }
         # ?folder=&hash= are required by the update route; the hash rotates
         # on every update and is taken from the GET above
         req_ok PUT "dashboards/$dash_id?folder=$folder_id&hash=$dash_hash" "$f" >/dev/null ||
           { log "dashboard update failed: $title ($dash_id)"; exit 1; }
         log "dashboard updated: $title" ;;
      *) log "dashboard compare failed: $title ($dash_id)"; exit 1 ;;
    esac
  done
}

# POST with bounded retry: the alert's stream must exist first (O2 rejects
# creation with StreamNotFound until the collectors have registered it)
post_alert_with_retry() {
  f=$1; name=$2
  attempt=1
  while :; do
    if req_ok POST "//v2/$ORG/alerts" "$f" >/dev/null; then
      log "alert created: $name"
      return 0
    fi
    if [ "$attempt" -ge "$MAX_STREAM_RETRIES" ]; then
      log "alert FAILED (stream never appeared after $attempt attempts): $name"
      exit 1
    fi
    log "stream not ready for $name — retry $attempt/$MAX_STREAM_RETRIES"
    attempt=$((attempt + 1))
    sleep 30
  done
}

# alerts: the v2 API lives at /api/v2/{org}/alerts — v2 nests BEFORE the org
# segment in the router, so these calls use the "//"-prefixed path
sync_alerts() {
  for f in /alerts/*.json; do
    [ -f "$f" ] || return 0
  done
  live_alerts=$(req_ok GET "//v2/$ORG/alerts") ||
    { log "alerts list GET failed"; exit 1; }
  git_alert_names=$(jq -sr 'map(.name)' /alerts/*.json) ||
    { log "jq failed reading /alerts"; exit 1; }
  # removals first: live names absent from Git are deleted by alert_id —
  # never matched by filename
  removals_file=$(mktemp)
  printf '%s' "$live_alerts" | jq -r --argjson g "$git_alert_names" \
    '.list[]? | .name as $n | select(($g | index($n)) | not) | [.alert_id, .name] | @tsv' \
    > "$removals_file" ||
    { rm -f "$removals_file"; log "jq failed computing alert removals"; exit 1; }
  while IFS="$(printf '\t')" read -r alert_id name; do
    [ -n "$alert_id" ] || continue
    req_ok DELETE "//v2/$ORG/alerts/$alert_id" >/dev/null ||
      { rm -f "$removals_file"; log "alert delete failed: $name"; exit 1; }
    log "alert deleted: $name"
  done < "$removals_file"
  rm -f "$removals_file"
  for f in /alerts/*.json; do
    name=$(jq -r '.name' "$f") || { log "jq failed on $f"; exit 1; }
    # re-fetch the list each file: concurrent sync runs (Job retries) race
    # the snapshot and create duplicates otherwise
    existing_alerts=$(req_ok GET "//v2/$ORG/alerts") ||
      { log "alerts list GET failed: $name"; exit 1; }
    alert_id=$(printf '%s' "$existing_alerts" | jq -r --arg n "$name" \
      '[.. | objects | select(.name? == $n) | .alert_id?] | first // empty') ||
      { log "jq failed selecting alert: $name"; exit 1; }
    if [ -n "$alert_id" ]; then
      live_alert=$(req_ok GET "//v2/$ORG/alerts/$alert_id") ||
        { log "alert GET failed: $name"; exit 1; }
      rc=0
      alerts_eq "$live_alert" "$f" || rc=$?
      case $rc in
        0) log "alert up to date: $name" ;;
        1) req_ok PUT "//v2/$ORG/alerts/$alert_id" "$f" >/dev/null ||
             { log "alert update failed: $name"; exit 1; }
           log "alert updated: $name" ;;
        *) log "alert compare failed: $name"; exit 1 ;;
      esac
    else
      post_alert_with_retry "$f" "$name"
    fi
  done
}

main() {
  sync_destinations
  seed_streams
  sync_dashboards
  sync_alerts
  log "sync complete"
}

main "$@"
