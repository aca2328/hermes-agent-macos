#!/bin/zsh
# Started at login by com.nousresearch.hermes-agent LaunchAgent.
# Starts (or recreates) the hermes gateway container.

# Canonical image tag + container run flags, shared with hermes-upgrade.sh.
# Resolved next to this script so the repo can live anywhere; exported as
# HERMES_CONF because hermes_set_tag() rewrites exactly the file we sourced,
# and because hermes-container.conf resolves site.conf off it.
HERMES_CONF="${0:A:h}/hermes-container.conf"
source "$HERMES_CONF" || { echo "FATAL: could not load $HERMES_CONF"; exit 1 }

echo "=== $(date) start-hermes.sh ==="

echo "Waiting for container system..."
/usr/local/bin/container system start >/dev/null 2>&1
for i in $(seq 1 30); do
  /usr/local/bin/container system status 2>/dev/null | grep -q "running" && break
  sleep 1
done


if /usr/local/bin/container list -a 2>/dev/null | awk '{print $1}' | grep -qx "hermes"; then
  echo "Starting existing hermes container..."
  # After a crash or power loss the old socket survives and breaks the gateway.
  /usr/local/bin/container list 2>/dev/null | awk '{print $1}' | grep -qx "hermes" \
    || hermes_clear_stale_socket
  /usr/local/bin/container start hermes
else
  echo "hermes container missing, recreating it on ${HERMES_IMAGE_TAG}..."
  hermes_container_create
fi

echo "=== $(date) done ==="
