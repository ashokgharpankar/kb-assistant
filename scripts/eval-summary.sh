#!/usr/bin/env bash
# Put the newest evaluation report on the GitHub Actions run page.
set -euo pipefail
latest=$(ls -t eval/results/*.md 2>/dev/null | head -1 || true)
if [[ -z "$latest" ]]; then
  echo "No evaluation report was written." | tee -a "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
  exit 0
fi
{
  cat "$latest"
  # The raw run as well, so a CI run can become the baseline (eval/baseline.json is the
  # same document) without downloading the artifact.
  json="${latest%.md}.json"
  if [[ -f "$json" ]]; then
    printf '\n<details><summary>Raw results (%s)</summary>\n\n```json\n' "$(basename "$json")"
    cat "$json"
    printf '\n```\n\n</details>\n'
  fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
