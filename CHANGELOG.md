# Changelog

## 2026-11-09

### Security
- **No root through workspace scripts:** The sudo rule permitted `bash /workspace/.devcontainer/setup/init-file-protection.sh` and the missing `init-git-https.sh`. `dev` can write to `/workspace`, so either one gave root. Sudo now permits only the two scripts baked into `/usr/local/bin`, and `postStartCommand` runs the baked copy.
- **Symlink-safe file protection:** `init-file-protection.sh` wrote `~/.claude/projects/-workspace/settings.json` as root, so a symlink there (for example to `/etc/ld.so.preload`) gave `dev` a root-owned file to control. The script now reads and writes `~/.claude` only as `dev`, keeps its shadow files in a root-owned folder instead of `/tmp`, and skips protected paths that resolve outside `/workspace`.
- **Baked protected-paths list:** The script read `/workspace/.devcontainer/protected-paths.txt` first, so an agent could empty it and expose `.env` on the next start. It now reads only the copy in the image; edits need `make dc.rebuild`.
- **Host ports allowlist:** `host.docker.internal` and the host /24 network were fully open, which reached every service on the host's localhost. Only the TCP ports in the new `allowed-host-ports.txt` are open (Postgres by default).
- **DNS only to the resolver:** UDP 53 was open to every IP. DNS now goes only to the nameservers in `/etc/resolv.conf`.
- **IPv6 blocked:** `ip6tables` had no rules, so IPv6 traffic would bypass Squid and every allowlist once the runtime assigns an IPv6 address. IPv6 is now loopback only.
- **Firewall before everything else:** The image's entrypoint installs the firewall, so it no longer depends on the Dev Containers CLI running `postStartCommand` first.
- **Localhost-only ports:** Published ports bind to `127.0.0.1`, so the local network cannot reach them.

### Added
- **SSH allowlist:** `allowed-ssh-hosts.txt` opens port 22 to the IPs of listed hosts only, with pinned host keys in `setup/ssh_known_hosts`, `BatchMode`, and `StrictHostKeyChecking`. Agent forwarding through OrbStack / Docker Desktop is prepared (commented out) in `devcontainer.json`.
- **`local-env.sh` hook:** `make dc.up`, `dc.rebuild`, and `dc.shell` source `.devcontainer/local-env.sh` when it exists, for example to read secrets from a password manager.
- **Codex state volume:** `~/.codex` lives on a per-project volume, so Codex stays signed in across rebuilds. OpenAI and Tidewave domains are in the default allowlist.
- **`--init` and container name:** The container is named after the project folder and reaps zombie processes.
- **More firewall checks:** Startup also verifies that DNS to other servers is blocked, that the resolver answers, and that the IPv6 policies are `DROP`.

### Changed
- **Build volumes:** `_build` and `deps` live on per-project volumes instead of `MIX_BUILD_PATH`/`MIX_DEPS_PATH` folders in the bind mount, which avoids over-recompiles from unreliable virtiofs mtimes. A `priv/native` volume for Rustler projects is prepared (commented out).
- **`make dc.firewall.reload`:** Also applies `allowed-ssh-hosts.txt` and `allowed-host-ports.txt`, and reloads Squid in place instead of a restart.
- **Base image:** Elixir 1.20.4, OTP 29.1.2, Debian trixie-20261020.

## 2026-05-29

### Added

- **Makefile commands**: Added `dc.claude.update` and `dc.tidewave.update` to update Claude Code and Tidewave inside the devcontainer. Added `dc.makefile.pull` to pull the latest Makefile from the GitHub repo. Added `dc.bun.install` to install the assets with `mix bun`. Added `dc.rebuild.force` to force rebuild the devcontainer without cache.
- **Allowed domains**: Added default domains for Crates.io, Cloudflare, and Stripe.

## 2026-03-30

### Added
- **Devcontainer guard:** All Makefile targets that should only run inside the container now check the `DEVCONTAINER` env var and exit with a clear error message if run on the host

## 2026-03-12

### Added
- **Status command:** `make dc.status` shows whether the devcontainer is running

### Improved
- **Better `dc.down` output:** Prints `Devcontainer removed: <id>` and `Volume removed: <name>` (or corresponding "nothing to remove" messages) instead of raw Docker output

## 2026-03-10

### Added
- **Isolated `node_modules`:** `assets/node_modules` is now stored in a per-project Docker volume (`<project>-node-modules`) instead of being shared with the host, avoiding platform mismatches and improving install/build performance. The volume is cleaned up automatically on `make dc.down`

## 2026-03-04

### Fixed
- **Signal handling in Makefile:** Added `exec` to all interactive/long-running targets (`dc.server`, `dc.shell`, `dc.claude`, `dc.tidewave`, `dc.logs.*`) to prevent orphaned processes on CTRL+C
- **`dc.stop`/`dc.down` without running container:** No longer errors when no devcontainer is running; prints a message instead

## 2026-03-02

### Fixed
- **First-run `.claude` directory:** Added `initializeCommand` to create the `.claude` folder before the container starts, preventing a bind-mount failure on fresh projects

## 2026-02-26

### Added
- **Git identity:** Bind-mounts the host's `~/.gitconfig` into the container so git commits use your name and email
- **Git support:** Pre-configured `safe.directory` so git works inside the container; enabled git status in the zsh prompt
- **Git worktrees:** `make dc.worktree.new/list/remove` targets and `wt` shell function for switching between worktrees
- **Parallel Claude workflow:** Run multiple Claude instances in separate worktrees via multiple `make dc.shell` sessions
- **Zsh tab completion:** Enabled `compinit` and make target completion (`make <TAB>`)
- **Download script:** One-liner curl/tar command in README to fetch `.devcontainer/` into any project
- **Stop command:** `make dc.stop` stops the devcontainer without removing it, allowing fast restart with `make dc.up`
- **Tidewave logs command:** `make dc.logs.tidewave` now shows the tidewave logs

### Fixed
- **No more orphaned volumes:** Removed named Docker volumes for mix, hex, and bash history; these now live in the container layer and are cleaned up automatically on `make dc.down`

### Changed
- **Smaller image:** Replaced `vim` with `vim-tiny`, `build-essential` with `gcc`/`make`/`libc-dev`, cleaned docs/man pages and npm cache (~95-145MB savings)
