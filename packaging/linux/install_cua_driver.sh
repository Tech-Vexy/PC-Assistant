#!/bin/bash
set -euo pipefail

echo "=== Installing CUA Driver (cua-driver) for Linux Desktop Automation ==="
/bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"

if [ -x "${HOME}/.cua/bin/cua-driver" ]; then
    echo "CUA Driver installed at ${HOME}/.cua/bin/cua-driver"
    "${HOME}/.cua/bin/cua-driver" --version || true
elif command -v cua-driver >/dev/null 2>&1; then
    echo "CUA Driver installed at $(command -v cua-driver)"
    cua-driver --version || true
fi
