#!/bin/bash
# Enforce the Domain/Application layering rules. See Scripts/check_architecture.py for details.
# Usage: Scripts/check-architecture.sh [--root <dir>] [--allowlist <file>]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec /usr/bin/python3 -I "$here/check_architecture.py" "$@"
