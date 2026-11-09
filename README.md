# An Elixir Devcontainer for Phoenix, Claude Code, and Tidewave

A devcontainer for Elixir and Phoenix development with optional [Claude Code](https://docs.anthropic.com/en/docs/claude-code), Codex, Rust, Bun, and [Tidewave](https://tidewave.dev/).

The container makes it safe(-er) to run Claude with `--dangerously-skip-permissions` by:
* Restricting all outbound traffic to a domain allowlist via a 
strict network firewall
* Hiding sensitive files (e.g. `.env`) from Claude using file permissions, with Claude deny rules as a secondary safeguard
* Isolating Claude state in a per-project `.claude` folder, separate from your host's `~/.claude`

## Quick start

1. Copy the `.devcontainer/` directory into your Elixir project root with:
```bash
curl -sL https://github.com/PJUllrich/devcontainer/archive/refs/heads/main.tar.gz \
  | tar xz --strip-components=1 devcontainer-main/.devcontainer
```
2. Create a root `Makefile` that includes the devcontainer Makefile with: 
```bash
echo 'include .devcontainer/Makefile' > Makefile
```
3. Add project-specific environment variables in `devcontainer.json`
4. Customize the protected filepaths in `protected-paths.txt`
5. Customize the allowed domains in `allowed-domains.txt`
6. Enable any optional tools you need as described below.
7. Run `make dc.up` to start the container, then `make dc.shell` to open a shell inside it.
8. If enabled, run `make dc.claude` to start Claude in unsafe mode.
9. To access Tidewave, run `make dc.tidewave.bg` to start Tidewave in the background (exposed on [localhost:9833](http://localhost:9833)) and then start your app with `make dc.server` or `mix phx.server`.

## Optional tools

Rust, Bun, Codex, and Claude Code default to disabled to keep the image small. Enable the tools you need by changing their build arguments at the top of `.devcontainer/Dockerfile` to `true` before building:

```dockerfile
ARG INSTALL_RUST=true
ARG INSTALL_BUN=true
ARG INSTALL_CODEX=true
ARG INSTALL_CLAUDE_CODE=true
```

Rust and Bun versions are pinned by the adjacent `RUST_VERSION` and `BUN_VERSION` arguments.

## Makefile commands

Run `make list` to see all available commands.

## Adding allowed domains

Edit `.devcontainer/allowed-domains.txt` to add or remove domains:

```txt
# A leading dot matches the domain and all subdomains
.example.com          # matches example.com, api.example.com, etc.

# Without a leading dot, only the exact domain is matched
cdn.example.com       # matches cdn.example.com only
```

After changing the file, apply it to the running container with `make dc.firewall.reload` (no rebuild). The same command applies `allowed-ssh-hosts.txt` and `allowed-host-ports.txt`.

## Allowing host services and SSH

`host.docker.internal` leads to every service on your host's localhost, so the firewall opens only the TCP ports listed in `.devcontainer/allowed-host-ports.txt`. Postgres (`5432`) is open by default. Add a line per port, for example `6379` for Redis.

SSH (port 22) is blocked by default. To push over SSH:

1. Add the exact hostname to `.devcontainer/allowed-ssh-hosts.txt` (for example `github.com`). The firewall resolves it and opens port 22 to those IPs only.
2. Pin its host key in `.devcontainer/setup/ssh_known_hosts`. Get it with `ssh-keyscan -t ed25519 github.com` on your host and compare the fingerprint with the one the provider publishes. `StrictHostKeyChecking` refuses hosts without a pinned key.
3. Uncomment `SSH_AUTH_SOCK` and the `ssh-auth.sock` mount in `devcontainer.json`. OrbStack and Docker Desktop forward your host's SSH agent there, so the private key never enters the container.

## Adding environment variables

Environment variables are configured in `.devcontainer/devcontainer.json` in two sections:

### `remoteEnv` 

For secrets and values that should refresh from your host on each container restart:

```jsonc
"remoteEnv": {
  "MY_API_KEY": "${localEnv:MY_API_KEY}",
  "DATABASE_HOST": "host.docker.internal",
},
```

The `${localEnv:VAR_NAME}` syntax pulls the value from your host machine's environment. Set these variables in your shell profile (e.g., `~/.zshrc`) or use `direnv` or `dotenv`.

Alternatively, create `.devcontainer/local-env.sh`. When it exists, `make dc.up`, `dc.rebuild`, and `dc.shell` source it on the host right before they start the devcontainer CLI, so it can export secrets read from a password manager:

```bash
# .devcontainer/local-env.sh
export MY_API_KEY=$(op read "op://Dev/My API/key")
```

### `containerEnv`
For configuration that is baked in at container creation time and does not change between restarts:

```jsonc
"containerEnv": {
  "CLAUDE_CONFIG_DIR": "/home/dev/.claude",
},
```

## Adding Protected paths

Files listed in `.devcontainer/protected-paths.txt` are hidden from the container at startup using bind mounts. The container sees an empty file (or directory) in place of the original — the host files are unaffected.

```txt
# Exact filename in the project root
.env
.env.*

# Path relative to the project root
config/secrets.yml

# Recursive match (any depth)
**/.env
```

By default, `.env` and `.env.*` are protected. Edit the file to add project-specific paths, then rebuild with `make dc.rebuild`. The container reads the copy baked into the image, never the workspace file, so an agent cannot empty the list before the next start. A match that is a symlink to a file outside `/workspace` is skipped.

### Project-level deny rules

On container start, `init-file-protection.sh` also creates a Claude project-level `settings.json` with deny rules generated from `protected-paths.txt` as a secondary safeguard. For example, the default `protected-paths.txt` produces:

```json
{
  "permissions": {
    "deny": [
      "Read(path:**/.env)",
      "Read(path:**/.env.*)"
    ]
  }
}
```

This file is written into the project's `.claude/` directory on container start.

## Connecting to Postgres

The container connects to your host's Postgres instance assumed to run in Docker via `host.docker.internal`. To make this work, configure the hostname in `config/dev.exs` and `config/test.exs`:

```elixir
# config/dev.exs **and** config/test.exs
config :my_app, MyApp.Repo,
  hostname: System.get_env("DATABASE_HOST", "localhost")
```

The `devcontainer.json` sets `DATABASE_HOST` to `host.docker.internal` via `remoteEnv`, so the repo will connect to your host's Postgres when running inside the container and to `localhost` when running outside it.

## Git

Git is available inside the container with `safe.directory` pre-configured for `/workspace` and all worktree paths. Credentials are forwarded automatically by the devcontainer CLI when your host has a Git credential helper configured (e.g. `gh auth`). `GIT_TERMINAL_PROMPT=0` makes Git fail instead of waiting for a password prompt. For Git over SSH, see [Allowing host services and SSH](#allowing-host-services-and-ssh).

## How the firewall works

The container uses a layered approach to make `--dangerously-skip-permissions` safer:

### Network isolation

All outbound HTTP/HTTPS traffic is transparently intercepted by [Squid](https://www.squid-cache.org/) and filtered against the domain allowlist in `allowed-domains.txt`. Unlike a traditional forward proxy that relies on processes respecting `HTTP_PROXY` environment variables, this uses iptables `REDIRECT` rules to catch **all** traffic regardless of the client. HTTP is filtered by `Host` header, HTTPS by reading the SNI hostname from the TLS ClientHello via peek-and-splice — no TLS decryption happens. All other outbound traffic is dropped by default, with these exceptions:

- **localhost**
- **DNS**, only to the resolvers in `/etc/resolv.conf`. Other DNS servers are blocked, so they cannot be used to send data out.
- **Docker host**, only the TCP ports in `allowed-host-ports.txt`
- **SSH**, only to the IPs of the hosts in `allowed-ssh-hosts.txt`

IPv6 is limited to loopback, because Squid and every allowlist are IPv4 only.

The firewall is installed by the image's entrypoint, before the Dev Containers CLI starts anything else in the container. On every start, `init-firewall.sh` verifies the rules: blocked domains, SSH and DNS servers must be unreachable, allowed domains and the resolver must be reachable, and the IPv6 policies must be `DROP`. If any check fails, the container will not start.

### Known limitations

The firewall reduces the attack surface significantly but is not a complete sandbox:

- **No general sudo:** The `dev` user only has scoped sudo access for the two init scripts baked into the image (`/usr/local/bin/init-firewall.sh` and `/usr/local/bin/init-file-protection.sh`). Never add a sudo rule for a script under `/workspace`: `dev` can edit it, so it would give root. The init scripts read their configuration only from the image and touch files in `/workspace` and `~/.claude` only as `dev`, so a symlink there cannot redirect a root write. Claude cannot escalate privileges to flush iptables rules or modify system configuration. If you need general sudo for ad-hoc tasks, you can add it back in the Dockerfile, but this weakens the firewall guarantee.
- **DNS through the resolver:** Queries to the allowed resolver are still recursive, so a process can encode data in names under a domain it controls.
- **Runtime environment variables:** The `.env` deny rules prevent reading `.env` *files*, but secrets injected via `remoteEnv` are still visible through `printenv` or `/proc/self/environ`. Avoid putting highly sensitive secrets in `remoteEnv` if this is a concern.
- **Non-HTTP protocols:** The firewall only filters ports 80 and 443 by domain. Traffic on other ports is blocked by the default DROP policy, except for the DNS, host-port, and SSH exceptions above. Those channels are not filtered by content.

## Design decisions

**npm install over the native Claude installer:** When enabled, Claude Code is installed via `npm install -g @anthropic-ai/claude-code` rather than the native install script. The npm install is faster and produces a cacheable Docker layer.

## Customizing the base image

The Dockerfile uses `hexpm/elixir` as the base image. To change the Elixir or OTP version, edit the build args at the top of `.devcontainer/Dockerfile`:

```dockerfile
ARG ELIXIR_VERSION=1.20.4
ARG OTP_VERSION=29.1.2
ARG DEBIAN_VERSION=trixie-20261020-slim
```
