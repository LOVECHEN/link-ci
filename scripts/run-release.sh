#!/bin/bash
set -euo pipefail

case "$TARGET" in a|b) ;; *) exit 1 ;; esac
case "$MODE" in check|candidate|publish) ;; *) exit 1 ;; esac
script=$(realpath -e -- "$RUN_DIR/source/$RELEASE_SCRIPT")
[[ "$script" = "$RUN_DIR/source/"* && -f "$script" ]] || exit 1
export PANEL_DIR="$RUN_DIR/panel"
cd "$RUN_DIR/source"

run_pipeline() {
  local mode=$1 log="$RUN_DIR/release-$1.log" rc=0
  # The full compiler and test output stays on the runner.
  bash "$script" "--$mode" --only "$TARGET" > "$log" 2>&1 || rc=$?
  grep -Ex 'release-decision: (unchanged|pending|merge-required)|release-stage: (source-pins|inspect-latest|candidate-lookup|source-preparation|pro-panel-test|core-test|build-and-push-candidate|candidate-labels|platform-smoke|header-fallback|pro-upgrade-v2|pro-upgrade-both|link-upgrade|promote-latest)|smoke-platform: (amd64|arm64)|smoke-stage: (version-and-binaries|panel-startup|frontend-asset)|fallback-stage: (seed-database|start-panel|loopback-only|tls-and-redaction|authenticated-vless|verify-persisted-rules)' "$log" || true
  if (( rc != 0 )); then
    printf '::error::Target %s: %s failed (exit %d; see the last verification stage).\n' "$TARGET" "$mode" "$rc"
    return "$rc"
  fi
}

case "${1:-}" in
  plan)
    run_pipeline check
    log="$RUN_DIR/release-check.log"
    if grep -Fxq 'release-decision: unchanged' "$log"; then
      printf 'Target %s: unchanged; build skipped.\n' "$TARGET"
      echo 'build=no' >> "$GITHUB_OUTPUT"
    elif grep -Fxq 'release-decision: merge-required' "$log"; then
      echo 'build=no' >> "$GITHUB_OUTPUT"
      if [[ "$MODE" != check ]]; then
        echo '::error::Merge the upstream revision into the private Pro branch before publishing.'
        exit 1
      fi
      printf 'Target %s: upstream merge required.\n' "$TARGET"
    elif grep -Fxq 'release-decision: pending' "$log"; then
      printf 'Target %s: source changes detected.\n' "$TARGET"
      if [[ "$MODE" = check ]]; then echo 'build=no'; else echo 'build=yes'; fi >> "$GITHUB_OUTPUT"
    else
      echo '::error::Release check did not return a decision.'
      exit 1
    fi
    ;;
  release)
    [[ "$MODE" != check ]] || exit 1
    run_pipeline "$MODE"
    if grep -Fxq 'release-decision: unchanged' "$RUN_DIR/release-$MODE.log"; then
      printf 'Target %s: unchanged; build skipped.\n' "$TARGET"
    else
      printf 'Target %s: %s passed.\n' "$TARGET" "$MODE"
    fi
    ;;
  *) exit 1 ;;
esac
