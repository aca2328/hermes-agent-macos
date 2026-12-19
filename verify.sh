#!/bin/zsh
# verify.sh — the drift guard this repo exists for.
#
# Checks, in order:
#   1. the symlinked host-only files still point into this repo
#   2. both LaunchAgents resolve to scripts inside this repo
#   3. hermes_set_tag() rewrites THIS repo's conf, not a stale path elsewhere
#   4. the run flags still resolve through site.conf, and the deprecated
#      dashboard stays off
#   5. the gateway answers on the Mac, the Webapp is what serves 9119, and the
#      control socket the CLI needs is there
#
# Exit 0 = everything green, 1 = at least one check failed.

set -u

REPO="${0:A:h}"
DOMAIN="gui/$(id -u)"
FAILED=0

pass() { print -r -- "  PASS  $*"; }
fail() { print -r -- "  FAIL  $*"; FAILED=1; }
section() { print -r -- ""; print -r -- "$*"; }

# ---------------------------------------------------------------- 1. symlinks
section "symlinked host-only files"
check_link() {  # $1 = link, $2 = expected target
  if [ ! -L "$1" ]; then
    fail "$1 is not a symlink into the repo"
  elif [ "$(/usr/bin/readlink "$1")" = "$2" ]; then
    pass "$1 -> repo"
  else
    fail "$1 -> $(/usr/bin/readlink "$1") (expected $2)"
  fi
}
check_link "$HOME/.local/bin/hermes" "$REPO/bin/hermes"
check_link "$HOME/.claude/skills/hermes-container-upgrade" "$REPO/skills/hermes-container-upgrade"

# ---------------------------------------------------------------- 2. launchd
section "LaunchAgents point into the repo"
for label in com.nousresearch.hermes-agent com.nousresearch.hermes-upgrade; do
  out="$(/bin/launchctl print "$DOMAIN/$label" 2>/dev/null)"
  if [ -z "$out" ]; then
    fail "$label is not loaded"
    continue
  fi
  if print -r -- "$out" | /usr/bin/grep -q "$REPO/container/"; then
    pass "$label -> repo"
  else
    fail "$label does not reference $REPO/container/ — still on the old path?"
    print -r -- "$out" | /usr/bin/grep -A4 'arguments' | /usr/bin/sed 's/^/        /'
  fi
done

# ---------------------------------------------------------------- 3. set_tag
section "hermes_set_tag() rewrites this repo's conf"
# This is the check that `hermes-upgrade.sh --check` can never make: --check
# exits at "up to date", long before set_tag runs. Writing the tag back over
# itself is a content no-op but proves the path resolved to the right file.
BEFORE="$(/sbin/md5 -q "$REPO/container/hermes-container.conf")"
PROBE="$(zsh -c '
  HERMES_CONF="'"$REPO"'/container/hermes-container.conf"
  source "$HERMES_CONF"
  hermes_set_tag "$HERMES_IMAGE_TAG"
' 2>&1)"
AFTER="$(/sbin/md5 -q "$REPO/container/hermes-container.conf")"
if [ -n "$PROBE" ]; then
  fail "set_tag errored: $PROBE"
elif [ "$BEFORE" != "$AFTER" ]; then
  fail "set_tag rewrote the conf with different content — inspect: git diff"
else
  pass "targets $REPO/container/hermes-container.conf"
fi

# ---------------------------------------------------------------- 4. run flags
section "run flags survive site.conf resolution"
# Asserts every flag that has gone missing before.
FLAGS="$(zsh -c '
  HERMES_CONF="'"$REPO"'/container/hermes-container.conf"
  source "$HERMES_CONF" || exit 1
  hermes_run_args "$HERMES_IMAGE_TAG" && print -r -- "${reply[@]}"
' 2>&1)"
if [ -z "$FLAGS" ]; then
  fail "could not resolve the run flags — is container/site.conf present?"
else
  missing=""
  print -r -- "$FLAGS" | /usr/bin/grep -q -- "-p 8642:8642"        || missing="$missing -p8642"
  print -r -- "$FLAGS" | /usr/bin/grep -q -- "-p 9119:9119"        || missing="$missing -p9119"
  print -r -- "$FLAGS" | /usr/bin/grep -q -- "/opt/data"           || missing="$missing mount"
  print -r -- "$FLAGS" | /usr/bin/grep -qE -- "--network [^ ]+"    || missing="$missing network"
  print -r -- "$FLAGS" | /usr/bin/grep -q -- "--network  *$"       && missing="$missing empty-network"
  if [ -n "$missing" ]; then
    fail "missing from the create:$missing"
    print -r -- "        $FLAGS"
  else
    pass "network, both ports and mount all present"
  fi
  # The old dashboard takes 9119 before the Webapp can; its / also answers 302,
  # so the probe below cannot tell them apart.
  if print -r -- "$FLAGS" | /usr/bin/grep -q -- "HERMES_DASHBOARD="; then
    fail "HERMES_DASHBOARD is set on the create — it blocks the Webapp on 9119"
  else
    pass "deprecated dashboard is off"
  fi
fi

# ---------------------------------------------------------------- 5. live
section "gateway is reachable on the Mac (published ports)"
HERMES_CONF="$REPO/container/hermes-container.conf"
source "$HERMES_CONF" || exit 1
for p in api webapp; do
  if hermes_port_ok $p; then
    pass "$p answers"
  else
    fail "$p does not answer as expected — are -p 8642 / -p 9119 on the create?"
  fi
done
# Both the Webapp and the old dashboard answer 302, so ask the gateway.
if "$CONTAINER_BIN" exec -u hermes "$HERMES_CONTAINER" /opt/hermes/.venv/bin/hermes webapp --status 2>/dev/null \
     | /usr/bin/grep -q '^Serving'; then
  pass "the Webapp is serving"
else
  fail "the Webapp is not serving — run: hermes webapp --status"
fi
if [ -S "$HOME/.hermes/gateway.sock" ]; then
  pass "control socket present"
else
  fail "~/.hermes/gateway.sock is missing — the hermes CLI will hang; restart the container"
fi

print -r -- ""
if [ $FAILED -eq 0 ]; then
  print -r -- "all checks passed"
else
  print -r -- "FAILURES above — see docs/traps.md"
fi
exit $FAILED
