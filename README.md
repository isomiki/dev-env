# Remote dev sandbox

Debian container with SSH + the usual dev tooling (git, node 24 via fnm, pnpm, bun, python + pipx, ruby via rbenv, nvim, tmux, zsh, eza, ranger) and AI agents (claude-code, codex, grok, opencode, omp, openclaw) preinstalled. Docker-in-Docker enabled.

Also includes [Orca](https://github.com/stablyai/orca) (v1.4.197, headless server + CLI) and [Herdr](https://herdr.dev/docs/install/) (terminal agent multiplexer). Orca is baked into the image and its headless server auto-starts with the container; Herdr installs on first boot into the persistent home volume alongside the agent CLIs, and its headless server can auto-start with the container (log: `/var/log/herdr-server.log`) — on by default, and switched off (`HERDR_AUTOSTART=0`) once the ai-zone VM's herdr is the only one and voiceline reaches it through the [herdr bridge](#activation-deploy-only-when-the-ai-zone-vm-side-is-ready). Installation output is in `/var/log/agent-install.log`.

Also includes [voiceline](https://github.com/isomiki/voiceline) — a realtime voice line in front of those agents, served from the same container. It is not baked in: clone it onto the home volume and the entrypoint starts it on boot. See [Voiceline](#voiceline).

## Run

```bash
docker compose up -d
```

SSH in:

```bash
ssh root@<host>
```

Run `herdr` to open its terminal workspace.

Orca's headless server starts automatically with the container and logs to `/var/log/orca-serve.log`. Its settings and sessions live in the persistent `/root` volume. **The pairing URL is minted fresh on every start**, so don't save it — read the current one out of the log:

```bash
grep -i pairing /var/log/orca-serve.log
```

To run it by hand instead, set `ORCA_AUTOSTART=0` and start it yourself (in tmux or Herdr, since it runs in the foreground):

```bash
ELECTRON_DISABLE_SANDBOX=1 LIBGL_ALWAYS_SOFTWARE=1 orca serve --port 6768 --pairing-address localhost
```

Three things about that command, each of which is easy to get wrong:

- **`ELECTRON_DISABLE_SANDBOX=1`, not `ORCA_APPIMAGE_NO_SANDBOX=1`.** Orca is installed here as a system package (`/usr/local/bin/orca` → `/usr/bin/orca-ide` → `/opt/Orca/...`), not as an AppImage, so `ORCA_APPIMAGE_NO_SANDBOX` is never read — it is consumed only by the AppImage wrapper. Without the Electron override, Chromium refuses to run as root (`Running as root without --no-sandbox is not supported`) and dies on SIGTRAP.
- **Leave `DISPLAY` unset.** Orca starts and verifies its own Xvfb, and rejects one you hand it (`DISPLAY=:99 is not verifiably live; leaving it untouched. Unset DISPLAY to let Orca start its own Xvfb.`). `xvfb-run` doesn't work either — `xauth` isn't installed.
- **The startup noise is harmless.** Expect D-Bus connection errors, `The OS keyring is unavailable, so secrets are stored unencrypted`, and even `FATAL:...gpu_data_manager_impl_private.cc:416] GPU process isn't usable. Goodbye.` That last one reads like a crash but is only the GPU *child* process dying; the server itself stays up and serves. Check `runtime: ready` in the log, or just hit the port.

See the [headless Linux guide](https://github.com/stablyai/orca/blob/main/docs/reference/headless-linux-server.md) for other connection options.

Two ways to reach it from your laptop:

- **SSH tunnel (default, works out of the box):** forward its port with `ssh -L 6768:localhost:6768 root@<host>`, then use the pairing link printed by Orca. This works because Orca's port is published on host loopback by default.
- **Direct via Tailscale (no tunnel to keep open):** set `ORCA_BIND` to the host's Tailscale IP (see below) so the port is published on the tailnet instead of loopback, **and** set `ORCA_PAIRING_ADDRESS` to the address you'll dial, so the pairing URL points at the tailnet rather than at `localhost`. Both are needed; setting only the first publishes a reachable port whose pairing link still says `localhost`.

## Voiceline

[voiceline](https://github.com/isomiki/voiceline) puts a realtime voice line in front of the agents in this container (herdr and Orca): it serves a PWA, talks to OpenAI's Realtime API, and routes tool calls into agent panes. Its runtime is Bun — the 1.3.14 already in the image, nothing extra to install.

The code is not baked into the image. It lives on the home volume as a git clone, so it survives image rebuilds and updates are a `git pull` plus a restart:

```bash
git clone https://github.com/isomiki/voiceline /root/projects/voiceline
```

Secrets go in `/root/.config/voiceline/env`, also on the volume:

```bash
install -d -m 700 /root/.config/voiceline
cat > /root/.config/voiceline/env <<'EOF'
OPENAI_API_KEY=sk-...
VOICELINE_TOKEN=<long random string>
VOICELINE_BIND=0.0.0.0
EOF
chmod 600 /root/.config/voiceline/env
```

That file is sourced only by voiceline's daemon loop — deliberately not a Coolify env var and not a profile snippet, so SSH and herdr shells (and the agents running in them) never inherit the API key or the token.

The entrypoint starts `$VOICELINE_DIR/bin/voiceline-daemon.sh start` on boot, unless `VOICELINE_AUTOSTART=0`; if the clone isn't there it logs one line and skips. voiceline waits for and reconnects to herdr on its own, so the two can start in any order. Drive it by hand inside the container:

```bash
/root/projects/voiceline/bin/voiceline-daemon.sh start|restart|stop|status|logs
```

`VOICELINE_BIND=0.0.0.0` is what makes the port reachable through Coolify, and voiceline refuses to start bound that way without `VOICELINE_TOKEN`. Add the domain to this service in Coolify against container port `7940` (the compose FQDN form is `https://voiceline.<domain>:7940`, i.e. host plus the container port Coolify's proxy routes to; `expose: 7940` declares it and it is deliberately not published on the host), then open `https://voiceline.<domain>:7940/?token=<VOICELINE_TOKEN>`. HTTPS is required for the mic, and Coolify terminates it.

Logs: `/root/.config/voiceline/voiceline.log` (daemon + server output) and `/var/log/voiceline-start.log` (the entrypoint's autostart attempt).

## Activation (deploy only when the ai-zone VM side is ready)

The ai-zone VM holds the only herdr. voiceline here reaches it through a **VM-initiated reverse SSH unix-socket forward**, logging in as `herdr-bridge`: a system user baked into the image (`herdr-bridge.sh`) that has no shell, no command execution, no TTY, no TCP/agent/X11 forwarding, and may only create the remote unix-socket forward (`Match User herdr-bridge` at the end of `sshd_config`). Deploying this branch early is inert: until a key is published nobody can log in as `herdr-bridge`, and `HERDR_AUTOSTART` keeps its default `1`, so this container's herdr and voiceline carry on as before. Do the steps below only once the VM's forward unit exists.

1. In the VM, generate the bridge key (used for nothing else) and copy its **public** half. Put it, one line, in the persistent volume:

   ```bash
   install -d -m 700 /root/.config/herdr-bridge
   echo 'ssh-ed25519 AAAA... herdr-bridge@ai-zone' > /root/.config/herdr-bridge/authorized_keys
   ```

   The entrypoint copies it on each boot to `/etc/ssh/authorized_keys.d/herdr-bridge` (root-owned, 0644) because sshd reads a user's `AuthorizedKeysFile` as that user, and `/root` is mode 700. A missing, empty or whitespace-only file means no key. To apply a key change without a redeploy: `/usr/local/sbin/herdr-bridge sync-key` (sshd re-reads the file on every login).

   **Revocation:** empty or delete the file, then run `sync-key` (or redeploy). That removes the key *and* kills any live `herdr-bridge` session, so an already-established forward drops immediately.
2. Set `HERDR_AUTOSTART=0` in the Coolify env for this service and redeploy (the container filesystem outside `/root` and `/var/lib/docker` is rebuilt on every deploy). This stops the VPS's own herdr; the VM's is then the only one.
3. VM side: the forward's ssh target is the VPS host's published SSH port, **host `${SSH_PORT}` (default `2222`) → container 22** per `compose.yaml`, e.g. `ssh -N -p 2222 -R /home/herdr-bridge/herdr.sock:$HOME/.config/herdr/herdr.sock herdr-bridge@<vps>`. Pin the host key, don't trust-on-first-use: take it from the container (host keys persist on the volume) and put it in the VM's `known_hosts` with `StrictHostKeyChecking yes`:

   ```bash
   # in the dev-env container:
   cat /root/.ssh/ssh_host_ed25519_key.pub   # -> "ssh-ed25519 AAAA..."
   # in the VM, ~/.ssh/known_hosts (or a dedicated file used with -o UserKnownHostsFile):
   [<vps>]:2222 ssh-ed25519 AAAA...
   ```
4. Point voiceline at the forwarded socket and restart it:

   ```bash
   echo 'HERDR_SOCKET_PATH=/home/herdr-bridge/herdr.sock' >> /root/.config/voiceline/env
   /root/projects/voiceline/bin/voiceline-daemon.sh restart
   ```

Residual (accepted): `-R` lets the bridge user create a unix socket at any path it can write, which includes sticky world-writable directories such as `/tmp` and `/tmp/tmux-0`. It can squat a socket name there (a denial of service for whatever wanted that path); it cannot replace files it doesn't own. Restarting the container clears it, and nothing under `/root` is writable by it.

Verify (from the dev-env container; the VM's forward unit must be running):

```bash
ls -l /home/herdr-bridge/herdr.sock                       # socket appears once the VM connects (owner herdr-bridge, 0600; root can connect)
tail -n 20 /root/.config/voiceline/voiceline.log          # voiceline connected to herdr through the socket
sshd -T -C user=herdr-bridge,host=x,addr=127.0.0.1 | grep -Ei 'forward|tty|tunnel|forcecommand|authorizedkeysfile'
ssh herdr-bridge@dev                                      # from the VM, no -N: must print "This account is currently not available" and give no shell
```

## Setup

- Not on Coolify? The service references named volumes `home→/root` and `docker-data→/var/lib/docker` but there's no top-level `volumes:` block (Coolify provisions them). Add one yourself, or `/root` (host keys, `authorized_keys`) and your Docker images won't persist.
- Runtime env vars (set them in Coolify, or however you run the container):
  - `DEFAULT_SSH_PUBLIC_KEY` (required in practice) — your pubkey, injected into `authorized_keys`. Not compose-enforced, but without it nothing can log in.
  - `SSH_PORT` (optional, default `2222`) — host port mapped to container `22`. Set it to your chosen port; the default is only a parse-time fallback.
  - `DOCKER_REGISTRY_TOKEN` (optional) — for a private registry; exposed in your login shell so you can log in manually, e.g. `echo "$DOCKER_REGISTRY_TOKEN" | docker login ghcr.io -u <user> --password-stdin`.
  - `APP_PORT` (optional) — host port mapped to your app's container `3000`.
  - `ORCA_BIND` (optional, default `127.0.0.1`) — bind address for Orca's port. The default publishes on host loopback only, reachable via the `ssh -L` tunnel above. Set it to the host's Tailscale IP to publish on the tailnet instead, for a direct connection without a tunnel. Never set it to `0.0.0.0` — that exposes the Orca pairing endpoint (device token + E2EE material) on the public interface.
  - `ORCA_PORT` (optional, default `6768`) — **host** port only. It is one half of a compose port mapping whose container half is fixed at `6768`, and it is deliberately not passed into the container: Orca always serves on `6768` inside, whatever you set here. Change it when `6768` is already taken on the host, not to move Orca's own port.
  - `ORCA_AUTOSTART` (optional, default `1`) — set to `0` to stop the entrypoint from starting `orca serve`, e.g. to run it by hand while debugging. Any other value (or unset) starts it.
  - `ORCA_PAIRING_ADDRESS` (optional, default `localhost`) — the address the auto-started server puts in its pairing URL. **It has to match what your client dials.** `localhost` is correct for the default `ssh -L` tunnel, and only for that. If you set `ORCA_BIND` for the direct tailnet path, set this to the same address you dial — the two go together, and this one is not derived from `ORCA_BIND` (the address the server binds on and the address a client reaches it by are not always the same, e.g. a MagicDNS name vs. the bare IP it resolves to).
  - `MEM_LIMIT` / `MEMSWAP_LIMIT` (optional) — container memory cap; keep them equal to disable container swap (clean OOM instead of host thrash). `MEMSWAP_LIMIT` must be ≥ `MEM_LIMIT`. Size below host RAM, leaving headroom for the host and other services.
  - `CPUS` (optional) — vCPU cap for the container; leave headroom so the host stays responsive under load.
  - `VOICELINE_AUTOSTART` (optional, default `1`) — set to `0` to stop the entrypoint from starting voiceline, e.g. to run `bin/voiceline-daemon.sh` by hand while debugging. Any other value (or unset) starts it, if the clone is there.
  - `VOICELINE_DIR` (optional, default `/root/projects/voiceline`) — where voiceline is cloned on the home volume. The entrypoint starts `$VOICELINE_DIR/bin/voiceline-daemon.sh` from there and, if that script is missing, logs a line to `/var/log/voiceline-start.log` and skips it.
  - `HERDR_AUTOSTART` (optional, default `1`) — set to `0` to stop the entrypoint from starting this container's own `herdr server`: do that once the ai-zone VM's herdr is the only one (see Activation), or to run it by hand while debugging. Any other value (or unset) starts it, once herdr's first-boot install has put the binary in `/root/.local/bin` (it waits up to ~2 min, then logs a line to `/var/log/herdr-server.log` and skips).

## Notes

- Your pubkey is injected on every boot (appended if missing). `/root` is a volume, so host keys + `authorized_keys` persist across restarts.
- Docker-in-Docker: the container runs `privileged`, `dockerd` starts before sshd, and images/containers persist in `docker-data`.
- Ruby: rbenv with 4.0.5 (default) + 3.4.3 baked in; projects auto-select via `.ruby-version`.
- Hostname is `dev`; password auth is off; root login is key-only.
- voiceline's secrets stay out of the container environment: the daemon reads `/root/.config/voiceline/env` itself, so they are not in the process environment of SSH sessions or of the agents. The `VOICELINE_*` compose vars above carry no secrets.
