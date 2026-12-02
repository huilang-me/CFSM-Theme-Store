#!/bin/bash

# Refresh the GitHub star count of every theme repository in themes.json.
# All repositories are queried in a single batched GraphQL request.

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
PROJECT_ROOT=$(dirname "$SCRIPT_DIR")

THEMES_FILE=${THEMES_FILE:-"$PROJECT_ROOT/themes.json"}
GRAPHQL_URL=${GRAPHQL_URL:-"https://api.github.com/graphql"}

: "${GITHUB_TOKEN:?GITHUB_TOKEN is required for the GitHub GraphQL API}"

for cmd in jq curl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: $cmd is required" >&2
    exit 1
  fi
done

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# One alias per unique repository; aliases are index-based so any repo name is safe.
jq -r '
  def repo_path:
    sub("^https://github.com/"; "")
    | sub("/$"; "");

  [ .themes[].url | repo_path ] | unique
  | to_entries
  | map("r\(.key): repository(owner: \(.value | split("/")[0] | @json), name: \(.value | split("/")[1] | @json)) {\n    stargazerCount\n  }")
  | "query ThemeStars {\n" + join("\n") + "\n}"
' "$THEMES_FILE" >"$TMP_DIR/query.graphql"

jq -n --rawfile query "$TMP_DIR/query.graphql" '{query: $query}' >"$TMP_DIR/request.json"

curl --fail-with-body --silent --show-error \
  -X POST \
  -H "Authorization: Bearer ${GITHUB_TOKEN}" \
  -H "Accept: application/vnd.github+json" \
  -H "Content-Type: application/json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  --data-binary @"$TMP_DIR/request.json" \
  "$GRAPHQL_URL" >"$TMP_DIR/response.json"

# No data means a global failure (bad token, rate limit, malformed query, ...).
if ! jq -e '.data | type == "object"' "$TMP_DIR/response.json" >/dev/null; then
  echo "Error: GitHub GraphQL request failed:" >&2
  jq '.errors // .' "$TMP_DIR/response.json" >&2
  exit 1
fi

# Per-repository errors (e.g. a deleted or renamed repo) keep the previous value.
jq -r '.errors[]? | "Warning: \(.message) (field: \((.path // []) | join(".")))"' \
  "$TMP_DIR/response.json" >&2

jq --slurpfile response "$TMP_DIR/response.json" '
  def repo_path:
    sub("^https://github.com/"; "")
    | sub("/$"; "");

  ([ .themes[].url | repo_path ] | unique) as $repos
  | ($response[0].data // {}) as $data
  | ($repos
      | to_entries
      | map({
          key: .value,
          value: (($data["r\(.key)"] | select(. != null) | .stargazerCount) // null)
        })
      | from_entries) as $counts
  | .themes |= map(.stars = (($counts[(.url | repo_path)]) // .stars))
' "$THEMES_FILE" >"$TMP_DIR/themes.updated.json"

if cmp -s "$THEMES_FILE" "$TMP_DIR/themes.updated.json"; then
  echo "Star counts unchanged."
else
  cp "$TMP_DIR/themes.updated.json" "$THEMES_FILE"
  echo "Star counts updated in $THEMES_FILE"
fi
