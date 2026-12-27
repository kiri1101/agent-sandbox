# agent-sandbox

Run a coding agent such as Claude Code on your project inside Docker, where it can reach only the hostnames you allow, can't see your machine or your network, holds none of your secrets, and hands its work back as patches that you read before anything lands in your repository.

It runs on Windows with Docker Desktop: the owner's scripts are PowerShell, the agent side is Bash.

## What you get

- **A Squid proxy that allows by hostname.** The agent sits on an internal Docker network with no route out. Its only exit is the proxy, which accepts `CONNECT` on port 443 to allowlisted names and refuses plain HTTP, IP addresses and everything else. Every request is logged.
- **A check you run on every start.** `sandbox-check.sh` fails if the agent is root, has a capability, has a default route, can open a direct connection, can reach the host, or if the proxy lets through something it shouldn't. It also checks that every allowlisted host still works.
- **A patch flow instead of shared Git.** The agent's working copy is filled with `git archive`, so it never sees your `.git`, hooks or credentials. When it's done, it exports patches. `apply-patches.ps1` refuses patches that touch Git metadata, refuses changes to the sandbox, CI or your protected paths unless you pass `-AllowSandboxChanges`, refuses patches not authored with your Git email, and asks you to confirm you read them.

## Why a proxy and not a firewall

I started with an IP allowlist firewall inside the container, like Anthropic's reference dev container. It failed for reasons that can't be fixed by re-running it more often: CDNs change the addresses behind a name within seconds (one registry answered with a 3-second TTL), a refresh while the agent was connected locked it out of its own API, and sites behind the same CDN share addresses. The full reasoning is in [docs/design.md](docs/design.md).

## Quick start

1. Copy the kit into your project:
   ```powershell
   .\scripts\install.ps1 -Project D:\path\to\your-project
   ```
2. In your project, add `agent-sandbox.psd1`, `agent-sandbox.allowlist.txt`, an agent image and a `compose.agent.yml` that includes `.agent-sandbox/compose.sandbox.yml`. The [runbook](docs/runbook.md) lists what the agent service must set.
3. Start it and check it:
   ```powershell
   docker compose -f compose.agent.yml up -d --build
   docker compose -f compose.agent.yml exec agent bash /sandbox/bin/sandbox-check.sh
   ```
   It must end with `sandbox-check: ok`.

The [runbook](docs/runbook.md) covers syncing the code, each batch of work, and adding a hostname.

## Strict mode

For sensitive work, such as code that takes payments, include `compose.strict.yml` instead of `compose.sandbox.yml`:

- Only Anthropic's API and login hosts are open (`api.anthropic.com` and `platform.claude.com`). GitHub, npm and Google's file storage are closed unless you list them yourself.
- The agent container runs the check first and stops if anything fails, so the agent can't start in an unsafe setup.

It is meant for writing payment code with test accounts. It can't make an agent that sends real money safe, because the proxy sees which host is contacted and not the amount or the recipient. The [runbook](docs/runbook.md#strict-mode) has the setup.

## Known limits

- An allowed host can still carry data out. In strict mode that is mainly the model API itself, so never put real customer data or live keys in the sandbox.

- Domain fronting through a shared CDN is not covered.
- If Docker's resolver answers external names on the internal network, DNS-based exfiltration is possible. `sandbox-check.sh` tells you whether it does.
- This is a container boundary, not a VM.
- Anything on your machine that can use Docker can read the agent's volumes.

## Licence

MIT. See [LICENSE](LICENSE).
