#!/usr/bin/env bash
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
REMUDA_BIN=${REMUDA_BIN:-remuda}
REMUDA_BIN=$(command -v "$REMUDA_BIN")
source "$REPO/tests/lib/isolated_env.sh"
isolated_env_prepare tsgui default
export REMUDA_NO_UPDATE_CHECK=1
export REMUDA_BUTLER_OPERATOR_MAILBOX_ID=01ARZ3NDEKTSV4RRFFQ69G5FAV

mod="$XDG_DATA_HOME/remuda/mods/butler"
mkdir -p "$mod"
cp -R "$REPO/extension.toml" "$REPO/packages" "$mod/"
r() { "$REMUDA_BIN" -s "$S" "$@"; }
r daemon >"$T/daemon.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
r cluster init --no-listen
r -e 'remuda._butler_argv={"/bin/sh","-c","sleep 150"};remuda._butler_skip_relay=true;remuda.exec("butler");remuda._butler_agent_builders.codex=function() return {"/bin/sh","-c","sleep 150"} end' >/dev/null
task() { r butler task "$@"; }
ticket() { task browse | sed -n 's/.*"start_ticket":"\([[:alnum:]]*\)".*/\1/p'; }
key=$(ticket)
id=$(task begin "$key" codex '금요일 워크숍')
[[ -n $id && $(task begin "$key" codex '금요일 워크숍') == "$id" ]]
if task begin "$key" codex other; then exit 1; fi
task browse "$id" | grep -q '금요일 워크숍'
[[ $(task list | wc -l) -eq 1 ]]
if task list | grep -q '워크숍'; then exit 1; fi
echo "F0 one private request"
rule=$(task remember "$id" Workshop "Use KST")
[[ $(task remember "$id" Workshop "Use KST") == "$rule" ]]
guided=$(task begin "$(ticket)" codex 'Next workshop' "$rule")
task browse "$guided" | grep -q 'Use KST'
if task browse "$id" | grep -q 'Use KST'; then exit 1; fi
if task begin "$(ticket)" codex 'unknown' wrong; then exit 1; fi
echo 'F1 scoped guidance'
