#!/bin/bash
set -euo pipefail
umask 077

: "${SRC_TOKEN:?Missing source credential}"
for repo in "$SRC_REPO" "$PANEL_REPO" "$UPSTREAM_REPO"; do
  [[ "$repo" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] || exit 1
done
root="$RUNNER_TEMP/link-release-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
mkdir -- "$root"
printf 'RUN_DIR=%s\nTMPDIR=%s\n' "$root" "$root" >> "$GITHUB_ENV"
askpass="$root/git-askpass"
trap 'rm -f -- "$askpass"' EXIT
cat > "$askpass" <<'ASKPASS'
#!/bin/sh
case "$1" in
  *Username*) printf '%s\n' x-access-token ;;
  *Password*) printf '%s\n' "$SRC_TOKEN" ;;
  *) exit 1 ;;
esac
ASKPASS
chmod 0700 "$askpass"

export LC_ALL=C GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_TRACE GIT_TRACE_PACKET GIT_TRACE_CURL GIT_CURL_VERBOSE
private_git() {
  GIT_ASKPASS="$askpass" git -c credential.helper= -c http.followRedirects=false "$@"
}
public_git() {
  env -u SRC_TOKEN GIT_ASKPASS=/bin/false git -c credential.helper= -c http.followRedirects=false "$@"
}
revision() {
  local reader=$1 repo=$2 ref=$3 row hash actual_ref
  row=$("$reader" ls-remote --exit-code "https://github.com/$repo.git" "$ref") || return
  read -r hash actual_ref <<< "$row"
  [[ "$hash" =~ ^[a-f0-9]{40}$ && "$actual_ref" = "$ref" ]] || return 1
  printf '%s\n' "$hash"
}
checkout() {
  local repo=$1 pin=$2 to=$3
  [[ "$pin" =~ ^[a-f0-9]{40}$ ]] || return 1
  git init --quiet "$to" &&
    private_git -C "$to" fetch --quiet --no-tags "https://github.com/$repo.git" "$pin" &&
    git -C "$to" checkout --quiet --detach FETCH_HEAD &&
    [[ "$(git -C "$to" rev-parse HEAD)" = "$pin" ]]
}
pin_inputs() {
  local source panel upstream version
  version=${RELEASE_VERSION:-$(TZ=Asia/Singapore date +%y.%m.%d)}
  [[ "$version" =~ ^[0-9]{2}\.[0-9]{2}\.[0-9]{2}$ ]] || return 1
  source=$(revision private_git "$SRC_REPO" refs/heads/main) &&
    panel=$(revision private_git "$PANEL_REPO" refs/heads/snell) &&
    upstream=$(revision public_git "$UPSTREAM_REPO" refs/heads/main) &&
    printf 'source=%s\npanel=%s\nupstream=%s\nversion=%s\n' "$source" "$panel" "$upstream" "$version" >> "$GITHUB_OUTPUT"
}
checkout_inputs() {
  checkout "$SRC_REPO" "$SOURCE_SHA" "$root/source" &&
    checkout "$PANEL_REPO" "$PANEL_SHA" "$root/panel" &&
    git -C "$root/panel" update-ref refs/heads/snell "$PANEL_SHA" &&
    git -C "$root/panel" remote add origin "$root/panel" &&
    git -C "$root/panel" remote add upstream "https://github.com/$UPSTREAM_REPO.git"
}

case "${1:-}" in
  pin) operation=pin_inputs ;;
  checkout) operation=checkout_inputs ;;
  *) exit 1 ;;
esac
if ! "$operation" > "$root/checkout.log" 2>&1; then
  echo "::error::Could not $1 the release inputs."
  exit 1
fi
unset SRC_TOKEN
printf 'Release inputs: %s passed.\n' "$1"
