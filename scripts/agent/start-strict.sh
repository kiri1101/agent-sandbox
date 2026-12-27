#!/bin/bash
set -uo pipefail

export SANDBOX_STRICT=1
PROXY="${HTTPS_PROXY:-${https_proxy:-http://proxy:3128}}"

for _ in $(seq 30); do
  curl -x "$PROXY" --connect-timeout 5 -sS -o /dev/null https://api.anthropic.com 2>/dev/null && break
  sleep 1
done

if ! bash /sandbox/bin/sandbox-check.sh; then
  echo "start-strict: the sandbox check failed, so the agent was not started" >&2
  exit 1
fi
exec "$@"
