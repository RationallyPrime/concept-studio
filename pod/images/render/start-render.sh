#!/bin/bash
set -euo pipefail
# The accepted rental supplies the same JSON that CockpitPodProtection creates.
# No synthetic price, spending ceiling, job digest or stop authority.
: "${RENDER_WATCHDOG_POLICY:?supply the approved rental watchdog policy JSON}"
exec /usr/bin/python3.12 -u /opt/render/pod_watchdog.py "$RENDER_WATCHDOG_POLICY" 'exec /opt/render/start-comfy.sh'
