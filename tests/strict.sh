#!/bin/bash
set -uo pipefail

kit=$(cd "$(dirname "$0")/.." && pwd)
root=$(mktemp -d)
export MSYS_NO_PATHCONV=1
failures=0
ran=0

native() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

report() {
  ran=$((ran + 1))
  if [ "$2" = 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; failures=$((failures + 1)); fi
}

project() {
  local dir="$root/$1"
  mkdir -p "$dir/.agent-sandbox"
  cp -r "$kit"/proxy "$kit"/scripts "$kit"/compose.*.yml "$dir/.agent-sandbox/"
  printf '%s\n' "${4:-}" > "$dir/agent-sandbox.allowlist.txt"
  cat > "$dir/compose.agent.yml" <<YAML
name: sbx-test-$1-$$
include:
  - .agent-sandbox/$2
services:
  agent:
    image: agent-sandbox-test-agent:local
    entrypoint: ["bash", "/sandbox/bin/start-strict.sh"]
    command: ["bash", "-c", "echo AGENT-STARTED; sleep 300"]
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    environment:
      HTTPS_PROXY: http://proxy:3128
      https_proxy: http://proxy:3128
    volumes:
      - ./.agent-sandbox/scripts/agent:/sandbox/bin:ro
      - ./.agent-sandbox/proxy/base-allowlist.strict.txt:/sandbox/base-allowlist.txt:ro
      - ./agent-sandbox.allowlist.txt:/sandbox/project-allowlist.txt:ro
    networks: [$3]
    depends_on: [proxy]
YAML
}

dc() { local name=$1; shift; docker compose -f "$(native "$root/$name/compose.agent.yml")" "$@"; }

settle() {
  local name=$1 i state
  for i in $(seq 60); do
    if dc "$name" logs agent 2>&1 | grep -q AGENT-STARTED; then return 0; fi
    state=$(dc "$name" ps -a --format '{{.State}}' agent 2>/dev/null)
    if [ "$state" = exited ]; then return 1; fi
    sleep 1
  done
  return 2
}

cleanup() {
  for name in good open loose listed; do
    [ -f "$root/$name/compose.agent.yml" ] && dc "$name" down -v --timeout 1 >/dev/null 2>&1 &
  done
  wait
  rm -rf "$root"
}
trap cleanup EXIT
trap 'exit 143' INT TERM

docker build -q -t agent-sandbox-test-agent:local "$(native "$kit/tests/agent")" >/dev/null || exit 1
project good compose.strict.yml sbx-internal
project open compose.strict.yml 'sbx-internal, sbx-egress'
project loose compose.sandbox.yml sbx-internal
project listed compose.strict.yml sbx-internal github.com
sed -i 's/agent-sandbox-proxy:local/agent-sandbox-proxy:test/' "$root/loose/.agent-sandbox/compose.sandbox.yml"

dc good build -q proxy >/dev/null && dc loose build -q proxy >/dev/null || exit 1
for name in good open loose listed; do
  { dc "$name" up -d > "$root/$name.up" 2>&1 || cat "$root/$name.up"; } &
done
wait

settle good; started=$?
report 'the agent starts when the check passes' "$started"
dc good exec -T agent curl -sS -o /dev/null --max-time 20 https://api.anthropic.com
report 'the model API is reachable' $?
! dc good exec -T agent curl -sS -o /dev/null --max-time 20 https://github.com 2>/dev/null
report 'GitHub is blocked by default' $?
! dc good exec -T agent curl -sS -o /dev/null --max-time 20 https://storage.googleapis.com 2>/dev/null
report 'shared file storage is blocked by default' $?

settle open; [ $? = 1 ]
report 'an agent with a second network does not start' $?
dc open logs agent 2>&1 | grep -q 'a default route exists'
report 'the refusal names the open route' $?
settle loose; [ $? = 1 ]
report 'the normal proxy list does not satisfy strict mode' $?
dc loose logs agent 2>&1 | grep -q 'github.com is reachable but must be blocked'
report 'the refusal names the extra host' $?
settle listed
report 'a host the project lists on purpose is allowed' $?

dc good up -d --force-recreate --no-deps proxy >/dev/null 2>&1
sleep 2
saved=$(dc good exec -T proxy cat /var/log/sandbox/access.log 2>/dev/null)
grep -q 'TCP_TUNNEL/200 CONNECT api.anthropic.com:443' <<<"$saved" && grep -q 'TCP_DENIED/403 CONNECT github.com:443' <<<"$saved"
report 'allowed and refused connections survive a new proxy container' $?

echo "$((ran - failures)) of $ran passed"
if [ "$failures" -gt 0 ]; then
  for name in good open loose listed; do echo "=== $name"; dc "$name" logs --tail 40 agent 2>&1 | grep -v '  PASS'; done
  exit 1
fi
[ "$ran" = 10 ] || { echo "expected 10 checks, ran $ran" >&2; exit 1; }
