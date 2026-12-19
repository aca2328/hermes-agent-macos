---
name: hermes-container-upgrade
description: "Upgrade, roll back, or version-check the Hermes Agent gateway running as an Apple `container` on this Mac. Use this whenever the user mentions upgrading/updating hermes, checking whether a newer hermes release exists, hermes being out of date, rolling hermes back, or recreating the hermes container — and also when they ask to change anything about how that container is created (image tag, ports, mounts, network), because the run flags live in one shared config that the boot script and the upgrade script both source. Reach for this skill even if the user just says 'update hermes' without mentioning containers."
---

# Upgrading Hermes Agent in an Apple container

Hermes here is **not** a normal install. It runs as an Apple `container` named `hermes`
from a published image, and `~/.hermes` is bind-mounted to `/opt/data` inside it. Two
consequences drive everything below:

- **`hermes update` does not work.** It's a published image with no git tree; the command
  says so and exits. Upgrading means pulling a new image and recreating the container.
- **Recreating is not restarting.** Apple's `container` can't swap the image under an
  existing container, so `stop`/`start` will never pick up a new pull. You must
  `stop` → `rm` → `run`.

## Do it with the script, not by hand

`~/GitHub/hermes-deploy/container/hermes-upgrade.sh` implements the whole
procedure — check, backup, pull, recreate, verify, roll back on failure.

```
hermes-upgrade.sh --check    # report only; touches nothing
hermes-upgrade.sh            # upgrade if a newer release exists
hermes-upgrade.sh --force    # re-run the upgrade even if already current
```

It also runs unattended each night at 04:30 via the `com.nousresearch.hermes-upgrade`
LaunchAgent. Log: `~/Library/Logs/hermes-upgrade.log`.

The script, the boot script and the run-flags config all live in the
`hermes-deploy` repo (`~/GitHub/hermes-deploy`), and this skill is a symlink into
it. After a successful upgrade the script rewrites `HERMES_IMAGE_TAG` in the
repo's `container/hermes-container.conf`, so **the repo will have an uncommitted
one-line diff** — that is the intended record of the version change. Commit it.
Run `./verify.sh` in the repo after anything that recreates the container.

Prefer the script over hand-rolling the steps. Doing it by hand is how the container
lost its published ports once already — see *The flags trap* below.

## The single source of truth

`~/GitHub/hermes-deploy/container/hermes-container.conf` holds the image tag and
a `hermes_container_create()` function with the canonical run flags. **Both** the login
boot script (`start-hermes.sh`) and the upgrade script source it.

When changing how the container is created — ports, mounts, network, tag — change it
*there*, never in one caller. The two paths drifting apart is the failure mode this
layout exists to prevent.

## The flags trap

The container must be created with its published ports:

```
-p 8642:8642    # API server (API_SERVER_ENABLED=true)
-p 9119:9119    # Webapp (webapp.enabled in ~/.hermes/config.yaml)
```

Omitting them is silent and nasty: the gateway starts, `hermes status` looks perfectly
healthy, the Webapp still answers on the *container* IP — but nothing is bound on the
Mac, so `localhost:8642` is dead. Nothing in the health checks catches it. After any
recreate, confirm with:

```
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8642/     # expect 404, not 000
```

`404` means the server is up and reachable. `000` means connection refused — the ports
were dropped.

## Which release gets installed

The script installs GitHub's latest stable release, only if it is newer than the running
version. Pre-releases and the rolling Docker tags (`latest`, `main`) are never used. A
release that failed verification is recorded in
`~/Library/Application Support/HermesAgent/failed-tag` and skipped until a newer one
appears; `--force` retries it.

## What rollback can and cannot undo

With the container removed, the script copies `config.yaml` and the top-level databases to
`~/.hermes/backups/pre-upgrade/`, and puts them back before starting the old version. That
undoes config and database migrations. Anything that happened on the new version (about a
minute) is lost, and files outside that set are not restored. Only the last upgrade's copy
is kept. `hermes backup --quick` also leaves a snapshot in `~/.hermes/state-snapshots/`
(config, `state.db`, `.env`, auth, cron).

## Verifying an upgrade

Version and gateway status are necessary but not sufficient. Run all of these:

1. `hermes --version` matches the tag you pulled.
2. `hermes gateway status` reports running.
3. Text: `hermes -z "What is 17 * 23? Reply with just the number. Do not use any tools."` → `391`
4. Tools: `hermes -z "Use your terminal tool to run: echo HUP-OK . Report the exact output."` → `HUP-OK`
5. Vision, if the setup uses it: generate a throwaway image with distinctive text and ask
   `vision_analyze` to describe it. Content the model could not guess is the point.

**Then the resolver probes, which matter more than the `-z` runs.** A `hermes -z` one-shot
does not carry `agent.reasoning_effort` the way the gateway loop does, so a passing `-z`
is *not* evidence the gateway's request shape is correct:

```python
from agent.auxiliary_client import resolve_vision_provider_client as r
from hermes_constants import resolve_reasoning_config
from hermes_cli.config import load_config_readonly
from providers import get_provider_profile
p, c, m = r()                      # -> provider, client, vision model actually used
cfg = load_config_readonly()
model = cfg["model"]["default"]
prof = get_provider_profile(cfg["model"]["provider"])
print(prof.build_api_kwargs_extras(
    reasoning_config=resolve_reasoning_config(cfg, model), model=model))
```

Run it with `container exec -u hermes hermes /opt/hermes/.venv/bin/python -c '...'`.

Note the log line `Vision auto-detect: using main provider zai (glm-5v-turbo)` prints the
*provider default* before any `auxiliary.vision.model` override is applied — it is not
evidence of which model is in use. The probe above is.

## Always exec as the `hermes` user

`container exec` defaults to **root**, and root-created files under `/opt/data` are
root-owned inside the container where the gateway runs as uid 10000. Use
`container exec -u hermes hermes ...`, or the `hermes` wrapper on the Mac
(`~/.local/bin/hermes`), which already does.

## GLM-5.3 and error 1210

Keep `model.provider: zai`. With `custom` and the z.ai URL, a turn that tries to switch
thinking off fails with 1210 ("thinking cannot be disabled"). Also keep
`agent.reasoning_effort` at low, high or max: the standard endpoint rejects `medium`.

## Manual procedure, if the script is unavailable

```sh
export HERMES_CONF="$HOME/GitHub/hermes-deploy/container/hermes-container.conf"
source "$HERMES_CONF"          # HERMES_CONF is what hermes_set_tag() rewrites
container exec -u hermes hermes /opt/hermes/.venv/bin/hermes backup --quick
container image pull --platform linux/arm64 nousresearch/hermes-agent:<TAG>
container stop hermes && sleep 3 && container rm hermes && sleep 1
hermes_container_create <TAG>          # carries the ports, mount and network
# wait for the gateway, then run the verification steps above
```

Roll back by re-running the last two lines with the previous tag and restoring the saved
`config.yaml`.

A verified scripted upgrade deletes all hermes images except the new tag and the one it
replaced, so rolling back further re-pulls the image. Use `--platform` on any manual pull:
without it, every architecture is unpacked, about 4.7 GB each.
