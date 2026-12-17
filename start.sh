#!/bin/bash
set -e

# Mirror dashboard-ref-only's startup: create every directory hermes expects
# and seed a default config.yaml if the volume is empty. Without these,
# `hermes dashboard` endpoints that hit logs/, sessions/, cron/, etc. can fail
# with opaque errors even though no auth is actually involved.
# NOTE (hermes >= v2026.7.1): several dirs were consolidated and are now
# resolved via get_hermes_dir("<new>", "<old>"), which returns the NEW path
# unless the OLD one already has *content*. Seeding an empty legacy stub no
# longer "claims" it — hermes ignores empty stubs and writes to the new path
# (upstream #27602). So we seed the NEW paths: pairing -> platforms/pairing,
# image_cache -> cache/images, audio_cache -> cache/audio. A populated legacy
# dir from a pre-v2026.7.1 deploy still wins on both sides, so no migration is
# needed. server.py:_resolve_pairing_dir() mirrors this same rule for the
# admin panel's Users tab — keep the two in sync on future bumps.
mkdir -p /data/.hermes/cron /data/.hermes/sessions /data/.hermes/logs \
         /data/.hermes/memories /data/.hermes/skills /data/.hermes/platforms/pairing \
         /data/.hermes/hooks /data/.hermes/cache/images /data/.hermes/cache/audio \
         /data/.hermes/workspace /data/.hermes/skins /data/.hermes/plans \
         /data/.hermes/home

# Stamp the install method as "docker" so hermes treats this as an immutable
# container image, not a pip checkout. hermes's detect_install_method() reads
# $HERMES_HOME/.install_method FIRST (before any .git / pip fallback). Without
# this stamp the template falls through to "pip" — because the Dockerfile strips
# /opt/hermes-agent/.git — and the dashboard's "Update Hermes" button then runs
# a real `hermes update` (PyPI pip-upgrade) INSIDE the running container. That
# upgrade is ephemeral (reverts on the next redeploy) and can desync the Python
# package from the image's pre-built web_dist/ui-tui bundles. Stamping "docker"
# makes that button correctly refuse with "pull a fresh image / redeploy", which
# matches the real upgrade path here (bump HERMES_REF in Railway + redeploy).
# Written unconditionally each boot so it stays correct and self-heals.
printf 'docker\n' > /data/.hermes/.install_method

if [ ! -f /data/.hermes/config.yaml ] && [ -f /opt/hermes-agent/cli-config.yaml.example ]; then
  cp /opt/hermes-agent/cli-config.yaml.example /data/.hermes/config.yaml
fi

[ ! -f /data/.hermes/.env ] && touch /data/.hermes/.env

# Bootstrap OAuth tokens from env var (e.g. xAI Grok SuperGrok).
# Set HERMES_AUTH_JSON_BOOTSTRAP to the contents of a locally-generated
# ~/.hermes/auth.json. Written only once — subsequent token refreshes update
# the file in place on the persistent volume.
if [ ! -f /data/.hermes/auth.json ] && [ -n "${HERMES_AUTH_JSON_BOOTSTRAP}" ]; then
  printf '%s' "${HERMES_AUTH_JSON_BOOTSTRAP}" > /data/.hermes/auth.json
  chmod 600 /data/.hermes/auth.json
fi

# Clear stale gateway runtime files left over from the previous container.
# hermes writes these on start but does not remove them on SIGTERM, and /data
# is a persistent volume, so they survive into the next boot:
#   gateway.pid   -> "PID file race lost to another gateway instance"
#   gateway.lock  -> since v2026.8.27 get_running_pid() also consults the lock,
#                    and the new cross-profile gate makes `--replace` REFUSE a
#                    pid it cannot prove owns this HERMES_HOME (gateway/run.py
#                    "Refusing --replace"), which no retry can clear
#   gateway.sock  -> a stale control socket blocks the fresh bind
# No hermes process can be running here (we are pre-exec in a fresh
# container), so removing all three unconditionally is safe.
rm -f /data/.hermes/gateway.pid /data/.hermes/gateway.lock /data/.hermes/gateway.sock

# ── TriggerBOFF Builder Agent — identity bootstrap ────────────────────────────
# Write SOUL.md from the image on every boot so it survives redeploys.
cp /app/docker/SOUL.md /data/.hermes/SOUL.md

# Install all builder tools into Hermes' tools directory.
mkdir -p /data/.hermes/tools
for tool in /app/tools/*.py; do
  cp "$tool" /data/.hermes/tools/"$(basename "$tool")"
done

# Install the property tools as a PLUGIN.
#
# The .py files above are Hermes *registry* modules: each ends with a guarded
# `from tools.registry import registry; registry.register(...)` block. Hermes
# only auto-discovers tools that live inside its own source tree, so a module
# dropped in $HERMES_HOME/tools/ registers nothing and no session ever sees it —
# the files are inert. The plugin imports them, captures the schema/handler each
# one declares, and re-registers them through the supported ctx.register_tool
# API. Without this the agent has zero property data tools.
mkdir -p /data/.hermes/plugins
for plugin_dir in /app/plugins/*/; do
  [ -d "$plugin_dir" ] || continue
  plugin_name="$(basename "$plugin_dir")"
  rm -rf "/data/.hermes/plugins/$plugin_name"
  cp -r "$plugin_dir" "/data/.hermes/plugins/$plugin_name"
done
# Idempotent: enable is a no-op once the plugin is already enabled.
hermes plugins enable triggerboff-property >/dev/null 2>&1 || true

# Install Chromium for the pixel-diff loop.
#
# Two bugs fixed here:
#  1. The guard used to write its marker file (/data/.hermes/playwright-installed)
#     to the PERSISTENT volume while the browser landed in the CONTAINER
#     filesystem. The marker therefore outlived the install: after the first
#     redeploy the block was skipped forever and Chromium was never actually
#     present. The guard now checks for the real browser binary.
#  2. PLAYWRIGHT_BROWSERS_PATH points at the volume so the download survives
#     redeploys instead of being wiped with the container.
#  3. requirements.txt installs playwright UNPINNED, so a box that redeploys
#     after a Playwright release upgrades the python package (e.g. 1.66 wants
#     chromium build 1259) while the volume still holds the OLD browser (1255).
#     The old guard only checked that SOME chromium-* dir existed, so it saw
#     1255, skipped the whole block, and the audit died at launch with
#     "Executable doesn't exist ... chrome-headless-shell-1259". The OS shared
#     libraries (libatomic1 for playwright's node driver, plus xvfb/mesa/atk/…)
#     live in the CONTAINER filesystem and are lost on every redeploy, so they
#     must be re-ensured too. The guard therefore re-runs whenever the installed
#     playwright version has no matching browser, OR the container's shared
#     libraries have been wiped (a volume marker alone would survive a redeploy
#     while libatomic1/xvfb did not — so we check for the lib itself as well).
export PLAYWRIGHT_BROWSERS_PATH=/data/.hermes/home/.playwright
_pw_ver="$(python3 -c 'from importlib.metadata import version; print(version("playwright"))' 2>/dev/null || echo none)"
_pw_marker="/data/.hermes/home/.playwright/.ready-${_pw_ver}"
_pw_need=0
[ -f "$_pw_marker" ] || _pw_need=1
ls -d "$PLAYWRIGHT_BROWSERS_PATH"/chromium-* >/dev/null 2>&1 || _pw_need=1
ldconfig -p 2>/dev/null | grep -q 'libatomic\.so\.1' || _pw_need=1
if [ "$_pw_need" = 1 ]; then
  python3 -m pip install --quiet playwright Pillow numpy || true
  # `playwright install --with-deps` shells out to `sudo apt-get`, and sudo is
  # not present in this image — install the shared libraries Chromium needs
  # directly instead. libatomic1 is required by playwright's bundled node driver.
  apt-get update -qq || true
  apt-get install -y -qq --no-install-recommends \
    libatomic1 libglib2.0-0 libnss3 libnspr4 libatk1.0-0 libatk-bridge2.0-0 \
    libatspi2.0-0 libcups2 libdrm2 libxkbcommon0 libxcomposite1 libxdamage1 \
    libxfixes3 libxrandr2 libgbm1 libasound2 libpango-1.0-0 libcairo2 \
    libxcb1 libx11-6 libx11-xcb1 libxext6 libxi6 libxt6 libxmu6 libxrender1 \
    libxshmfence1 libgl1 libglx0 libglx-mesa0 libgl1-mesa-dri \
    libxxf86vm1 xvfb fonts-liberation || true
  # Belt-and-braces: the official deps resolver (runs as root here, so no sudo).
  playwright install-deps chromium >/dev/null 2>&1 || true
  playwright install chromium || true
  # Only mark ready once the browser binary for THIS playwright version exists.
  if ls -d "$PLAYWRIGHT_BROWSERS_PATH"/chromium-* >/dev/null 2>&1; then
    touch "$_pw_marker"
  fi
fi

# ── End TriggerBOFF Builder bootstrap ─────────────────────────────────────────

# Durable lazy-install target for opt-in backends (supermemory, mem0, firecrawl, etc.).
# The template installs hermes into system Python (`uv pip install --system`) with no
# venv, so `uv pip install` at runtime fails with "No virtual environment found." Set
# HERMES_LAZY_INSTALL_TARGET to redirect runtime package installs into a writable dir
# on the persistent volume — same mechanism the official Docker image bakes in. This
# must be exported so the gateway process inherits it; hermes_bootstrap.py activates it
# at startup. Without it, any lazy dep (including opt-in providers like supermemory)
# fails on every fresh container deploy.
mkdir -p /data/.hermes/lazy-packages
export HERMES_LAZY_INSTALL_TARGET=/data/.hermes/lazy-packages

# HERMES_DASHBOARD_PUBLIC_URL is deliberately NOT exported here. server.py owns
# it: build_hermes_env() sets it only alongside the basic-auth credentials that
# satisfy hermes' auth gate. Declaring the URL without them makes the dashboard
# SystemExit at startup (v2026.8.27's should_require_dashboard_auth), and since
# Dashboard has no respawn supervisor every proxied page 503s until redeploy
# while /setup and /health stay green. Setting it here would skip that pairing.

exec python /app/server.py
