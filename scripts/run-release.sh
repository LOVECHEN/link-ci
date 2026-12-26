#!/bin/bash
set -euo pipefail

case "$TARGET" in a|b) ;; *) exit 1 ;; esac
case "$MODE" in check|candidate|publish) ;; *) exit 1 ;; esac
script=$(realpath -e -- "$RUN_DIR/source/$RELEASE_SCRIPT")
[[ "$script" = "$RUN_DIR/source/"* && -f "$script" ]] || exit 1
export PANEL_DIR="$RUN_DIR/panel"
cd "$RUN_DIR/source"

stages='source-pins|inspect-latest|candidate-lookup|source-preparation|pro-panel-test|core-test|build-and-push-candidate|candidate-labels|platform-smoke|header-fallback|pro-upgrade-v2|pro-upgrade-both|link-upgrade|promote-latest'
classify_failure() {
  local log=$1 gate=$2
  if grep -Eqi 'no space left on device|disk quota exceeded' "$log"; then echo disk-space
  elif grep -Eqi 'signal: killed|exit code: 137|out of memory|cannot allocate memory' "$log"; then echo process-killed
  elif grep -Eqi 'too many requests|toomanyrequests|rate limit|429 Too Many' "$log"; then echo rate-limit
  elif grep -Eqi 'unauthorized|authentication required|insufficient_scope|denied: requested access' "$log"; then echo registry-auth
  elif grep -Eqi 'i/o timeout|TLS handshake timeout|context deadline exceeded|connection reset|network is unreachable|temporary failure in name resolution|failed to resolve source metadata|unexpected EOF|[[:space:]](502|503|504)[[:space:]]' "$log"; then echo network
  elif grep -Eqi 'permission denied|operation not permitted' "$log"; then echo permissions
  elif grep -Eqi 'checksum mismatch|digest mismatch' "$log"; then echo checksum
  elif grep -Eq 'error TS[0-9]{3,5}:' "$log"; then echo frontend-typecheck
  elif grep -Eqi 'requires go >=|unsupported go version|cannot find suitable toolchain' "$log"; then echo go-toolchain
  elif grep -Eq '(^|[ /])[^ ]+\.go:[0-9]+(:[0-9]+)?: (undefined|cannot use|not enough arguments|too many arguments|imported and not used|.*redeclared)' "$log"; then echo go-compile
  elif [[ "$gate" = pro-panel-test || "$gate" = core-test ]]; then echo regression-test
  elif [[ "$gate" = build-and-push-candidate ]]; then echo build-or-export
  else echo gate-failed
  fi
}

# Keep compiler messages and file names private. Emit only bounded identifiers.
report_ts_errors() {
  local file row col code fingerprint
  while read -r file row col code; do
    fingerprint=$(printf '%s' "$file" | sha256sum | cut -c1-12)
    printf '::notice title=Compiler diagnostic::target=%s diagnostic=%s unit=%s row=%s col=%s\n' \
      "$TARGET" "$code" "$fingerprint" "$row" "$col"
  done < <(sed -nE 's|^.*(src/[A-Za-z0-9_./-]+\.tsx?)\(([0-9]{1,6}),([0-9]{1,5})\): error (TS[0-9]{3,5}):.*$|\1 \2 \3 \4|p' "$1" | sort -u | sed -n '1,5p')
}

build_component() {
  awk '
    /^#[0-9]+ \[/ {
      id=$1
      for (i=2; i<=4; i++) {
        word=$i
        sub(/^\[/,"",word)
        if (word ~ /^(frontend|builder|ssmu-builder|panel-runtime|linkpro|link)$/) component[id]=word
      }
    }
    /^#[0-9]+ ERROR:/ && ($1 in component) { last=component[$1] }
    END { print last ? last : "not-reported" }
  ' "$1"
}

run_pipeline() {
  local mode=$1 log="$RUN_DIR/release-$1.log" rc=0 gate kind component
  local -a args=("--$mode" --only "$TARGET")
  if [[ "$TARGET" = b && "${LINK_REQUIRE_EXISTING_CANDIDATE:-false}" = true ]]; then
    # Retry the current private Pro revision's candidate, not a later upstream tip.
    args+=(--no-upstream)
    unset EXPECTED_UPSTREAM_SHA
  fi
  # The full compiler and test output stays on the runner.
  BUILDKIT_PROGRESS=plain bash "$script" "${args[@]}" > "$log" 2>&1 || rc=$?
  grep -Ex "release-decision: (unchanged|pending|merge-required)|release-stage: ($stages)|smoke-platform: (amd64|arm64)|smoke-stage: (version-and-binaries|panel-startup|frontend-asset)|fallback-stage: (seed-database|start-panel|loopback-only|tls-and-redaction|authenticated-vless|verify-persisted-rules)" "$log" || true
  gate=$(grep -Ex "release-stage: ($stages)" "$log" | tail -1 | sed 's/^release-stage: //' || true)
  if (( rc != 0 )); then
    kind=$(classify_failure "$log" "$gate")
    if [[ "$kind" = frontend-typecheck ]]; then report_ts_errors "$log"; fi
    component=not-reported
    if [[ "$gate" = build-and-push-candidate ]]; then component=$(build_component "$log"); fi
    printf '::error title=Release outcome::target=%s mode=%s result=failed gate=%s kind=%s component=%s rc=%d\n' \
      "$TARGET" "$mode" "${gate:-preflight}" "$kind" "$component" "$rc"
    return "$rc"
  fi
  if grep -Fxq 'release-decision: unchanged' "$log"; then kind=unchanged
  elif grep -Fxq 'release-decision: merge-required' "$log"; then kind=merge-required
  else kind=passed; fi
  printf '::notice title=Release outcome::target=%s mode=%s result=%s gate=%s kind=none component=not-reported rc=0\n' \
    "$TARGET" "$mode" "$kind" "${gate:-preflight}"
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
