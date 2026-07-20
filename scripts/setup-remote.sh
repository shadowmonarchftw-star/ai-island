#!/bin/bash
# Sets up a remote host for AI Island over plain SSH — no GitHub access
# needed on the remote. Copies the adapters + hook installer and runs it.
#   scripts/setup-remote.sh user@host
# Afterwards, connect with the tunnel (or add RemoteForward to ~/.ssh/config):
#   ssh -R 43117:127.0.0.1:43117 user@host
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${1:?usage: setup-remote.sh user@host}"

echo "==> Copying adapters to $TARGET:~/.aiisland/src"
ssh "$TARGET" 'mkdir -p ~/.aiisland/src/adapters ~/.aiisland/src/scripts'
scp -q "$REPO"/adapters/adapter-*.sh "$REPO"/adapters/ai-island-opencode.js \
    "$TARGET":.aiisland/src/adapters/
scp -q "$REPO"/scripts/install-hooks.sh "$TARGET":.aiisland/src/scripts/
ssh "$TARGET" 'chmod +x ~/.aiisland/src/adapters/*.sh ~/.aiisland/src/scripts/install-hooks.sh'

echo "==> Wiring hooks on $TARGET (configs backed up to .bak)"
ssh "$TARGET" '~/.aiisland/src/scripts/install-hooks.sh'

cat <<EOF

Done. Remote agents will report to your island whenever you connect with:
  ssh -R 43117:127.0.0.1:43117 $TARGET
Make it automatic — add to ~/.ssh/config under this host:
  RemoteForward 43117 127.0.0.1:43117
Undo on the remote: ~/.aiisland/src/scripts/install-hooks.sh --uninstall
EOF
