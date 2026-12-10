#!/usr/bin/env bash
# Install the hermes-app platform plugin into the local Hermes. Idempotent: re-running yields the same state.
set -euo pipefail
# Options: --stream-reasoning  also turn on the GLOBAL plugins.stream_reasoning_deltas (off unless asked): core then
#                              hands thinking fragments to every plugin's on_stream_delta hook, not only this one.
STREAM_REASONING=0
for arg in "$@"; do
  case "$arg" in
    --stream-reasoning) STREAM_REASONING=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
HPY="${HPY:-$HERMES_HOME/tools/python-3.14.7+20260901-darwin-arm64/bin/python3}"
HERMES_SRC="${HERMES_SRC:-$HERMES_HOME/hermes-agent}"
CONFIG="$HERMES_HOME/config.yaml"
ENV_FILE="$HERMES_HOME/.env"
PLUGIN_DIR="$HERMES_HOME/plugins/hermes-app"
TOOLSETS='[clarify, code_execution, computer_use, connections, cronjob, delegation, file, kanban, memory, session_search, skills, terminal, todo, web]'

# Backups: snapshot config.yaml and .env now; on exit (success or failure) keep a snapshot as
# <file>.bak-hermes-app-<timestamp> only if that file changed, so a no-op re-run leaves no backups.
touch "$ENV_FILE"
SNAP="$(mktemp -d)"
cp -p "$CONFIG" "$SNAP/config.yaml"
cp -p "$ENV_FILE" "$SNAP/.env"
keep_changed_backups() {
  local f base bak n
  for f in "$CONFIG" "$ENV_FILE"; do
    if ! cmp -s "$SNAP/$(basename "$f")" "$f"; then
      base="$f.bak-hermes-app-$(date +%Y%m%d-%H%M%S)" n=1
      bak="$base"
      while [ -e "$bak" ]; do bak="$base-$n" n=$((n + 1)); done  # never overwrite an older backup
      mv "$SNAP/$(basename "$f")" "$bak"
      echo "✓ backup: $bak"
    fi
  done
  rm -rf "$SNAP"
}
trap keep_changed_backups EXIT

# 1. Copy the plugin (the repo is the source of truth).
mkdir -p "$PLUGIN_DIR"
rsync -a --delete --exclude '__pycache__' "$ROOT/plugin/hermes_app/" "$PLUGIN_DIR/"
echo "✓ plugin synced to $PLUGIN_DIR"

# 2. Add only the .env keys that are missing (an existing token is never replaced).
add_env() {
  if ! grep -q "^$1=" "$ENV_FILE"; then
    [ -s "$ENV_FILE" ] && [ -n "$(tail -c 1 "$ENV_FILE")" ] && echo >> "$ENV_FILE"
    echo "$1=$2" >> "$ENV_FILE"
    echo "✓ added $1 to .env"
  fi
}
add_env HERMES_APP_TOKEN "$(openssl rand -hex 32)"
add_env HERMES_APP_PORT 8643
add_env HERMES_APP_ALLOWED_USERS owner
add_env HERMES_APP_HOME_CHANNEL inbox
# APNs push (optional): keys come from ~/.apns/apns.env (paths and ids only; the .p8 stays where it is).
APNS_ENV="${HERMES_APP_APNS_ENV:-$HOME/.apns/apns.env}"
if [ -f "$APNS_ENV" ]; then
  # shellcheck disable=SC1090
  . "$APNS_ENV"
  [ -n "${APNS_KEY_PATH:-}" ] && add_env HERMES_APP_APNS_KEY_PATH "$APNS_KEY_PATH"
  [ -n "${APNS_KEY_ID:-}" ] && add_env HERMES_APP_APNS_KEY_ID "$APNS_KEY_ID"
  [ -n "${APNS_TEAM_ID:-}" ] && add_env HERMES_APP_APNS_TEAM_ID "$APNS_TEAM_ID"
fi

# 3. Hermes config. platform_toolsets falls back to editing YAML with Hermes' bundled ruamel.
hermes plugins enable --no-allow-tool-override hermes-app </dev/null
hermes config set streaming.enabled true
# Structured tool cards come from plugin hooks; keep core from also sending the text progress lines (hermes-app only).
hermes config set display.platforms.hermes-app.tool_progress off
# Thinking is shown as its own area from the on_stream_delta hook; keep core from also prepending it to the reply.
hermes config set display.platforms.hermes-app.show_reasoning false
if [ "$STREAM_REASONING" = 1 ]; then
  hermes config set plugins.stream_reasoning_deltas true
  echo "✓ plugins.stream_reasoning_deltas on (global)"
else
  echo "- plugins.stream_reasoning_deltas left as is (pass --stream-reasoning to turn it on)"
fi
hermes config set platform_toolsets.hermes-app "$TOOLSETS" || "$HPY" -I - "$HERMES_SRC" "$CONFIG" "$TOOLSETS" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
sys._hermes_pin_default_home = True
import hermes_bootstrap  # noqa: F401  (puts Hermes' vendored deps on sys.path)
from ruamel.yaml import YAML
path, want = sys.argv[2], [t.strip() for t in sys.argv[3].strip("[]").split(",")]
yaml = YAML()
with open(path) as f:
    data = yaml.load(f)
data.setdefault("platform_toolsets", {})["hermes-app"] = want
with open(path, "w") as f:
    yaml.dump(data, f)
print("✓ platform_toolsets.hermes-app written via ruamel")
PY

# 4. Expose the app server on the tailnet under /app (the existing / mapping is left alone).
tailscale serve --bg --https=443 --set-path /app http://127.0.0.1:8643 >/dev/null
echo "✓ tailscale serve /app -> http://127.0.0.1:8643"

echo
echo "Done. Restart the gateway to load the plugin:  hermes gateway restart"
echo "App token (paste into the iOS app):           grep HERMES_APP_TOKEN $ENV_FILE"
