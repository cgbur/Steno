#!/bin/bash
# The standalone test driver runs only against loopback. No cloud credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" != "--reuse" ]]; then
  ./test-ui.sh --delivery-check
fi
if python3 -c 'import websockets.asyncio.server, moto.server, boto3, jwt, cryptography' 2>/dev/null; then
  exec python3 -B tests/workspace_wire.py
fi
# Optional test dependencies only. The app does not depend on Nix or Python.
exec nix shell --impure --expr 'let pkgs = import (builtins.getFlake "nixpkgs").outPath {}; in pkgs.python3.withPackages (p: [p.websockets p.moto p.werkzeug p.flask p.flask-cors p.boto3 p.pyjwt p.cryptography])' -c python3 -B tests/workspace_wire.py
