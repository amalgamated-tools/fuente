#!/usr/bin/env bash
# Imports the Fuente dashboards into a Grafana instance through its HTTP API.
#
# Usage:
#   GRAFANA_URL=https://grafana.example.com GRAFANA_TOKEN=glsa_... ./import.sh
#
# Optional:
#   GRAFANA_DATASOURCE_UID  UID of the Fuente PostgreSQL data source. Without it,
#                           each dashboard starts on Grafana's default data source.
#   GRAFANA_FOLDER_UID      UID of the folder to put the dashboards in. Without it,
#                           dashboards already in Grafana stay in their folder and
#                           new ones go in the top-level folder.
#
# The token needs the Editor role (a service account token works). Running the
# script again updates the dashboards in place and replaces edits made in Grafana.
# Needs curl and jq.
set -euo pipefail

: "${GRAFANA_URL:?set GRAFANA_URL, e.g. https://grafana.example.com}"
: "${GRAFANA_TOKEN:?set GRAFANA_TOKEN to a service account token with the Editor role}"

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "import.sh: $tool is required" >&2; exit 1; }
done

dir="$(cd "$(dirname "$0")" && pwd)/grafana/dashboards"
url="${GRAFANA_URL%/}"

# Calls the Grafana API and prints the response body, then the HTTP status on
# its own line. The token is passed through a file descriptor rather than as an
# argument, so it doesn't show in process listings. Extra arguments go to curl.
api() {
  local method="$1" path="$2"
  shift 2
  curl -sS -w '\n%{http_code}' -X "$method" "$url/api/$path" \
    -H @<(printf 'Authorization: Bearer %s\n' "$GRAFANA_TOKEN") \
    -H "Content-Type: application/json" "$@"
}

fail() {
  echo "$1" >&2
  exit 1
}

for file in "$dir"/*.json; do
  name="$(basename "$file")"
  uid="$(jq -er '.uid' "$file")"

  # Without GRAFANA_FOLDER_UID, keep an existing dashboard in its folder, since
  # Grafana would otherwise move it to the top level, which may be visible to
  # more people. New dashboards go to the top level.
  folder="${GRAFANA_FOLDER_UID:-}"
  if [[ -z "$folder" ]]; then
    response="$(api GET "dashboards/uid/$uid")"
    status="${response##*$'\n'}"
    response="${response%$'\n'*}"
    case "$status" in
      200) folder="$(jq -er '.meta.folderUid // ""' <<<"$response" 2>/dev/null)" ||
             fail "$name: unexpected Grafana response: $response" ;;
      404) ;;
      *) fail "$name: looking it up failed with HTTP $status: $response" ;;
    esac
  fi

  # The body goes through stdin: the sleep dashboard is larger than Linux
  # allows for one command-line argument.
  response="$(jq --arg ds "${GRAFANA_DATASOURCE_UID:-}" --arg folder "$folder" '
    (.templating.list[] | select(.type == "datasource") | .current) |=
      (if $ds == "" then . else {text: $ds, value: $ds} end)
    | {dashboard: del(.id),
       overwrite: true,
       message: "Imported by dashboards/import.sh"}
    + (if $folder == "" then {} else {folderUid: $folder} end)' "$file" |
    api POST dashboards/db --data-binary @-)"
  status="${response##*$'\n'}"
  response="${response%$'\n'*}"

  if [[ "$status" != 200 ]]; then
    fail "$name: failed with HTTP $status: $response"
  fi
  # A proxy can answer 200 with a login page, so check it's Grafana's reply.
  dashboard_url="$(jq -er 'select(.status == "success") | .url | strings' \
    <<<"$response" 2>/dev/null)" ||
    fail "$name: unexpected Grafana response: $response"
  echo "$name: $dashboard_url"
done
