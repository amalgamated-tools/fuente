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
#                           they go in the top-level folder.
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

for file in "$dir"/*.json; do
  name="$(basename "$file")"
  body="$(jq \
    --arg ds "${GRAFANA_DATASOURCE_UID:-}" \
    --arg folder "${GRAFANA_FOLDER_UID:-}" '
    (.templating.list[] | select(.type == "datasource") | .current) |=
      (if $ds == "" then . else {text: $ds, value: $ds} end)
    | {dashboard: del(.id),
       overwrite: true,
       message: "Imported by dashboards/import.sh"}
    + (if $folder == "" then {} else {folderUid: $folder} end)' "$file")"

  response="$(curl -sS -w '\n%{http_code}' -X POST "$url/api/dashboards/db" \
    -H "Authorization: Bearer $GRAFANA_TOKEN" \
    -H "Content-Type: application/json" \
    --data-binary "$body")"
  status="${response##*$'\n'}"
  response="${response%$'\n'*}"

  if [[ "$status" != 200 ]]; then
    echo "$name: failed with HTTP $status: $response" >&2
    exit 1
  fi
  echo "$name: $(jq -r '.url' <<<"$response")"
done
