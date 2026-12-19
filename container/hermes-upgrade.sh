#!/bin/zsh
# hermes-upgrade.sh — check for a newer Hermes Agent release, upgrade the Apple
# container, verify it, and roll back if verification fails.
#
#   hermes-upgrade.sh            check, and upgrade if a newer release exists
#   hermes-upgrade.sh --check    report only; never pull, recreate or test
#   hermes-upgrade.sh --force    run even if already current, or if this release
#                                was already tried and rolled back
#
# Only GitHub's latest stable release is considered, and only if it is newer than
# what is installed. A release that fails verification is not retried.
#
# Disk: only the host platform is pulled, the upgrade stops before touching
# anything if free space is low, and a verified upgrade deletes every hermes
# image except the new tag and the one it replaced (the rollback target).
#
# Exit: 0 = up to date or upgrade verified · 1 = upgrade failed, rolled back
#       2 = upgrade failed AND rollback failed (needs a human) · 3 = setup error

set -u

# Resolved next to this script so the repo can live anywhere. HERMES_CONF is
# what hermes_set_tag() rewrites -- it must name the file we actually sourced.
CONF="${0:A:h}/hermes-container.conf"
HERMES_CONF="$CONF"
LOG="$HOME/Library/Logs/hermes-upgrade.log"
# Runtime state, deliberately NOT in the repo: it would dirty the working tree.
STATE="$HOME/Library/Application Support/HermesAgent"
LOCK="$STATE/upgrade.lock"
FAILED_TAG="$STATE/failed-tag"
# Copied while the container is stopped, so the databases are consistent.
SAVED="$HOME/.hermes/backups/pre-upgrade"

MODE="run"
[ "${1:-}" = "--check" ] && MODE="check"
[ "${1:-}" = "--force" ] && MODE="force"

log() { print -r -- "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }
notify() { /usr/bin/osascript -e "display notification \"$2\" with title \"$1\"" 2>/dev/null || true; }

[ -r "$CONF" ] || { log "FATAL: missing $CONF"; exit 3; }
# Must be checked: the conf itself sources site.conf and returns non-zero if
# that is missing. Unchecked, this would continue with HERMES_NETWORK empty and
# recreate the container with `--network ""`.
source "$CONF" || { log "FATAL: could not load $CONF"; exit 3; }
[ -x "$CONTAINER_BIN" ] || { log "FATAL: $CONTAINER_BIN not executable"; exit 3; }

# One run at a time. The kernel drops the lock when this process ends, however it
# ends, so a crash cannot leave it behind.
zmodload zsh/system
/bin/mkdir -p "$STATE"; : >> "$LOCK"
if ! zsystem flock -t 0 -f LOCK_FD "$LOCK" 2>/dev/null; then
  log "another hermes-upgrade run holds the lock — exiting"
  exit 0
fi

HERMES_BIN=/opt/hermes/.venv/bin/hermes
cexec() { "$CONTAINER_BIN" exec -u hermes "$HERMES_CONTAINER" "$@"; }

# ---- current tag: the running container is authoritative, conf is the fallback
current_tag() {
  "$CONTAINER_BIN" inspect "$HERMES_CONTAINER" 2>/dev/null \
    | /usr/bin/jq -r '.[0].configuration.image.reference // "" | split(":") | last // ""' 2>/dev/null
}

# ---- newest stable release (GitHub excludes pre-releases and drafts here)
latest_tag() {
  /usr/bin/curl -sf -m 30 "https://api.github.com/repos/NousResearch/hermes-agent/releases/latest" \
    | /usr/bin/jq -r '.tag_name // ""' 2>/dev/null
}

CUR="$(current_tag)"
[ -n "$CUR" ] || CUR="$HERMES_IMAGE_TAG"
NEW="$(latest_tag)"
if [ -z "$NEW" ]; then
  log "could not read the latest release from GitHub — leaving $CUR in place"; exit 0
fi
if ! print -r -- "$NEW" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
  log "WARNING: unexpected release tag '$NEW' — tag scheme changed? leaving $CUR in place"
  notify "Hermes upgrade check" "Unexpected release tag on GitHub"
  exit 0
fi

log "installed=$CUR  latest_release=$NEW  mode=$MODE"

if [ "$CUR" = "$NEW" ] && [ "$MODE" != "force" ]; then
  log "up to date"
  # A run killed between creating the container and recording its tag.
  if [ "$MODE" = "run" ] && [ "$HERMES_IMAGE_TAG" != "$CUR" ]; then
    log "WARNING: config said $HERMES_IMAGE_TAG but $CUR is running — recording $CUR"
    hermes_set_tag "$CUR"
  fi
  [ "$MODE" = "check" ] && notify "Hermes" "Up to date ($CUR)"
  exit 0
fi

autoload -Uz is-at-least
if [ "$CUR" != "$NEW" ] && is-at-least "${NEW#v}" "${CUR#v}"; then
  log "latest release $NEW is older than $CUR — leaving $CUR in place"
  exit 0
fi

if [ "$MODE" = "check" ]; then
  log "UPDATE AVAILABLE: $CUR -> $NEW (check mode, nothing changed)"
  notify "Hermes update available" "$CUR → $NEW"
  exit 0
fi

if [ "$MODE" = "run" ] && [ "$(/bin/cat "$FAILED_TAG" 2>/dev/null)" = "$NEW" ]; then
  log "$NEW already failed verification — waiting for the next release (--force retries it)"
  exit 0
fi


# ---------------------------------------------------------------- upgrade
# A pull that runs out of disk takes the live gateway's writes down with it.
MIN_FREE_KB=$((10 * 1024 * 1024))
FREE_KB="$(/bin/df -k "$HOME" | /usr/bin/awk 'NR==2 {print $4}')"
if (( ${FREE_KB:-0} < MIN_FREE_KB )); then
  log "FAILED: only $((${FREE_KB:-0} / 1024 / 1024)) GiB free, need 10 — nothing was changed"
  notify "Hermes upgrade blocked" "Less than 10 GiB free — $NEW not installed"
  exit 1
fi

log "saving a state snapshot before upgrading"
cexec "$HERMES_BIN" backup --quick >>"$LOG" 2>&1 || log "WARNING: hermes backup --quick failed"

log "pulling ${HERMES_IMAGE_REPO}:${NEW}"
# Without --platform, every architecture in the manifest is unpacked (~4.7 GB each).
if ! "$CONTAINER_BIN" image pull --platform linux/arm64 "${HERMES_IMAGE_REPO}:${NEW}" >>"$LOG" 2>&1; then
  log "FAILED: pull — nothing was changed"
  notify "Hermes upgrade failed" "Could not pull $NEW"
  exit 1
fi

remove_container() {  # fails if the container is still there afterwards
  "$CONTAINER_BIN" stop "$HERMES_CONTAINER" >>"$LOG" 2>&1
  sleep 3
  "$CONTAINER_BIN" rm "$HERMES_CONTAINER" >>"$LOG" 2>&1
  sleep 1
  ! "$CONTAINER_BIN" list -a 2>/dev/null | /usr/bin/awk '{print $1}' | grep -qx "$HERMES_CONTAINER"
}

# Both only run with the container removed: nothing has these files open.
save_state() {
  /bin/rm -rf "$SAVED" && /bin/mkdir -p -m 700 "$SAVED" \
    && /bin/cp -p "$HOME/.hermes/config.yaml" "$HOME"/.hermes/*.db(N) "$SAVED/"
}
restore_state() {
  local f
  for f in "$SAVED"/*; do
    # A journal left by the newer version must not be replayed into the old file.
    /bin/rm -f "$HOME/.hermes/${f:t}"-{journal,wal,shm}
    /bin/cp -p "$f" "$HOME/.hermes/${f:t}" || return 1
  done
}

# Every port that answered before the upgrade has to answer after it.
PORTS=()
for p in api webapp; do hermes_port_ok $p && PORTS+=($p); done
log "ports to check afterwards: ${PORTS[*]:-none}"

wait_ready() {  # gateway running and its ports answering, up to ~90s
  local i p ok
  for i in $(seq 1 30); do
    sleep 3
    cexec "$HERMES_BIN" gateway status 2>/dev/null | grep -q "Gateway is running" || continue
    ok=1
    for p in $PORTS; do hermes_port_ok $p || ok=0; done
    [ $ok -eq 1 ] && return 0
  done
  return 1
}

rollback() {  # $1 = why; exits
  trap '' INT TERM
  log "$1 — rolling back to $CUR"
  if ! remove_container; then
    log "ROLLBACK FAILED — could not remove the $NEW container, manual recovery required"
    notify "Hermes needs attention" "Could not remove the $NEW container"
    exit 2
  fi
  restore_state || log "WARNING: could not restore all saved state from $SAVED"
  hermes_container_create "$CUR" >>"$LOG" 2>&1
  if wait_ready; then
    log "rolled back to $CUR successfully"
    notify "Hermes upgrade rolled back" "$NEW: $1"
    exit 1
  fi
  log "ROLLBACK ALSO FAILED — container is down, manual recovery required"
  notify "Hermes DOWN" "Upgrade and rollback both failed — needs attention"
  exit 2
}

log "recreating container on $NEW"
trap '' INT TERM   # no stopping between removing the container and saving its state
if ! remove_container; then
  log "FAILED: could not remove the container — restarting it on $CUR"
  "$CONTAINER_BIN" start "$HERMES_CONTAINER" >>"$LOG" 2>&1
  notify "Hermes upgrade failed" "Could not remove the old container"
  wait_ready && exit 1 || exit 2
fi
if ! save_state; then
  log "FAILED: could not save state — going back to $CUR"
  hermes_container_create "$CUR" >>"$LOG" 2>&1
  notify "Hermes upgrade blocked" "Could not save state — $NEW not installed"
  wait_ready && exit 1
  log "container did not come back up, manual recovery required"
  notify "Hermes DOWN" "Could not restart $CUR — needs attention"
  exit 2
fi
trap 'rollback "upgrade interrupted"' INT TERM
hermes_container_create "$NEW" >>"$LOG" 2>&1

# ---------------------------------------------------------------- verify
FAIL=""
wait_ready || FAIL="gateway or its ports did not come up"

if [ -z "$FAIL" ]; then
  V="$(cexec "$HERMES_BIN" --version 2>/dev/null | head -1)"
  log "version: $V"
  print -r -- "$V" | grep -q "${NEW#v}" || FAIL="version string does not match $NEW"
fi

if [ -z "$FAIL" ]; then
  OUT="$(cexec "$HERMES_BIN" -z 'What is 17 * 23? Reply with just the number. Do not use any tools.' 2>&1 | tail -1)"
  log "text check: $OUT"
  print -r -- "$OUT" | grep -q "391" || FAIL="text inference check failed"
fi

if [ -z "$FAIL" ]; then
  OUT="$(cexec "$HERMES_BIN" -z 'Use your terminal tool to run: echo HUP-OK . Report the exact output.' 2>&1)"
  log "tool check: $(print -r -- "$OUT" | tail -3)"
  print -r -- "$OUT" | grep -q "HUP-OK" || FAIL="tool-calling check failed"
fi

if [ -z "$FAIL" ]; then
  # Resolver probes: these, not the -z runs, are what verify the gateway's own
  # request shape (reasoning effort + vision routing).
  OUT="$("$CONTAINER_BIN" exec -u hermes "$HERMES_CONTAINER" \
        /opt/hermes/.venv/bin/python -c '
from agent.auxiliary_client import resolve_vision_provider_client as r
from hermes_constants import resolve_reasoning_config
from hermes_cli.config import load_config_readonly
from providers import get_provider_profile
p,c,m = r()
cfg = load_config_readonly()
model = (cfg.get("model") or {}).get("default","")
prof = get_provider_profile((cfg.get("model") or {}).get("provider",""))
eb, tl = prof.build_api_kwargs_extras(reasoning_config=resolve_reasoning_config(cfg, model), model=model)
print("VISION", p, m)
print("PAYLOAD", eb, tl)
' 2>&1)"
  log "probes: $(print -r -- "$OUT" | tr '\n' ' ')"
  print -r -- "$OUT" | grep -q "^VISION" || FAIL="resolver probe failed"
fi

if [ -n "$FAIL" ]; then
  print -r -- "$NEW" > "$FAILED_TAG"
  rollback "VERIFICATION FAILED: $FAIL"
fi

trap - INT TERM
/bin/rm -f "$FAILED_TAG"
hermes_set_tag "$NEW"
log "UPGRADE OK: $CUR -> $NEW (all checks passed)"

# The pm store persists under /opt/data, but each image ships its own lock.json:
# a new or re-pinned required tool (e.g. pnpm) shows as "✗ NAME: not installed"
# or "outdated" and nothing installs it. Optional tools print "?" and are left alone.
PM_MISSING=(${(f)"$(cexec "$HERMES_BIN" pm doctor 2>/dev/null \
  | /usr/bin/sed -nE 's/^✗ ([^ :]+): (not installed|outdated|legacy fact).*/\1/p')"})
if (( ${#PM_MISSING} )); then
  log "pm: installing missing/outdated tools: ${PM_MISSING[*]}"
  cexec "$HERMES_BIN" pm install "${PM_MISSING[@]}" >>"$LOG" 2>&1 \
    || { log "WARNING: hermes pm install ${PM_MISSING[*]} failed"
         notify "Hermes upgraded with warnings" "pm install failed: ${PM_MISSING[*]}"; }
fi

# Keep $NEW and its rollback target. On --force CUR = NEW, so the previous tag
# is unknown: delete nothing rather than lose it.
if [ "$CUR" != "$NEW" ]; then
  "$CONTAINER_BIN" image list \
    | /usr/bin/awk -v repo="$HERMES_IMAGE_REPO" -v a="$NEW" -v b="$CUR" \
        '$1 == repo && $2 != a && $2 != b {print $1 ":" $2}' \
    | while read -r OLD_IMAGE; do
        log "deleting old image $OLD_IMAGE"
        "$CONTAINER_BIN" image delete "$OLD_IMAGE" >>"$LOG" 2>&1 \
          || log "WARNING: could not delete $OLD_IMAGE"
      done
fi

notify "Hermes upgraded" "$CUR → $NEW — all checks passed"
exit 0
