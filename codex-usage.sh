#!/usr/bin/env bash
# Display ChatGPT plan limits shared with Codex.
# Dependencies : curl, jq, date (GNU coreutils).
set -euo pipefail

for tool in curl jq date; do
  command -v "$tool" >/dev/null || { echo "Missing command : $tool" >&2; exit 1; }
done

auth_file="${CODEX_HOME:-$HOME/.codex}/auth.json"
if [[ ! -r "$auth_file" ]]; then
  echo "Codex login not found: run 'codex login' (with your ChatGPT account)." >&2
  exit 1
fi

token=$(jq -r '.tokens.access_token // .access_token // empty' "$auth_file")
account=$(jq -r '.tokens.account_id // .account_id // empty' "$auth_file")
if [[ -z "$token" ]]; then
  echo "No ChatGPT token in $auth_file : sign in to Codex with 'codex login'." >&2
  exit 1
fi

# Pass sensitive headers via stdin rather than visible curl arguments.
if ! response=$(
  {
    printf 'header = "Authorization: Bearer %s"\n' "$token"
    if [[ -n "$account" ]]; then
      printf 'header = "ChatGPT-Account-Id: %s"\n' "$account"
    fi
  } | curl -fsS --max-time 15 --config - -H 'Accept: application/json' \
    'https://chatgpt.com/backend-api/wham/usage'
); then
  echo "Unable to retrieve usage limits (connection failed or session expired)." >&2
  exit 1
fi

plan=$(jq -r '.plan_type // "ChatGPT"' <<< "$response")
rows=$(jq -r '
  (.rate_limit // .rate_limits // {}) as $limits
  | [
      {window: $limits.primary_window, name: "5-hour limit"},
      {window: $limits.secondary_window, name: "Weekly limit"},
      {window: $limits.five_hour, name: "5-hour limit"},
      {window: $limits.weekly, name: "Weekly limit"}
    ][]
  | select(.window != null)
  | . as $entry
  | $entry.window as $w
  | select($w.used_percent != null or $w.percent_left != null)
  | (if ($w.limit_window_seconds // 0) >= 172800 then "Weekly limit"
     elif ($w.limit_window_seconds // 0) > 0 then "5-hour limit"
     else $entry.name end) as $window_label
  | (if $w.percent_left != null then $w.percent_left
     else 100 - $w.used_percent end) as $left
  | [$window_label, ($left | if . < 0 then 0 elif . > 100 then 100 else . end | round),
     ($w.reset_after_seconds // ""),
     ($w.reset_at // $w.resets_at // $w.reset_time_ms // "")]
  | join("|")
' <<< "$response")

if [[ -z "$rows" ]]; then
  echo "No rate limit windows returned by Codex." >&2
  exit 1
fi

printf 'Codex — Plan limits (%s)\n' "$plan"
while IFS='|' read -r window_label left reset_after reset_at; do
  filled=$((left / 5))
  printf -v bar '%*s' "$filled" ''
  bar=${bar// /█}
  printf -v rest '%*s' "$((20 - filled))" ''
  rest=${rest// /░}

  epoch=''
  if [[ "$reset_at" =~ ^[0-9]+$ ]]; then
    epoch=$reset_at
    (( epoch > 9999999999 )) && epoch=$((epoch / 1000))
  elif [[ -n "$reset_at" ]]; then
    epoch=$(date -d "$reset_at" +%s 2>/dev/null || true)
  elif [[ "$reset_after" =~ ^[0-9]+$ ]]; then
    epoch=$(($(date +%s) + reset_after))
  fi

  reset_text='Reset time unavailable'
  if [[ "$epoch" =~ ^[0-9]+$ ]]; then
    seconds=$((epoch - $(date +%s)))
    (( seconds < 0 )) && seconds=0
    days=$((seconds / 86400))
    hours=$(((seconds % 86400) / 3600))
    minutes=$(((seconds % 3600) / 60))
    if (( days > 0 )); then
      reset_text=$(printf 'Resets in %dd %dh' "$days" "$hours")
    else
      reset_text=$(printf 'Resets in %dh %dm' "$hours" "$minutes")
    fi
  fi

  printf '%-14s %s%s  %3d%% left — %s\n' \
    "$window_label" "$bar" "$rest" "$left" "$reset_text"
done <<< "$rows"
