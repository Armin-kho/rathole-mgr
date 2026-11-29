# Rathole Multi-Tunnel Manager (`rathole`)

Interactive bash manager for deploying **Rathole v0.5.0** reverse tunnels with the benchmark-optimal **Noise (X25519) + TCP tuned** configuration across Ubuntu 22.04, 24.04, and 26.04.

## Features
- **Tuned Rathole v0.5.0 Config**: `noise` transport + `nodelay = true`, `keepalive_secs = 15`, `keepalive_interval = 5`, `heartbeat_interval = 30` / `heartbeat_timeout = 90`, `retry_interval = 1`.
- **Multi-Foreign & Multi-Domestic**: Supports 1 Domestic → N Foreign, N Domestic → 1 Foreign, and N → M topologies with isolated per-tunnel configs (`/etc/rathole/tunnels/<name>.toml`) and systemd template units (`rathole-server@`, `rathole-client@`).
- **Domestic-Only Port Management**: Add, replace, or delete forwarded ports only on Domestic — changes auto-sync to Foreign over an encrypted loopback `__sync` channel inside the Noise tunnel (authenticated with `HMAC-SHA256`), with background reconciliation if Foreign reconnects later.
- **Smart Conflict Checks**: Auto-allocates free control ports (`23301+`), isolated loopback sync endpoints (`127.0.10.X:29000`), and verifies listening ports against live sockets (`ss`) and existing tunnels.
- **One-Line `rh://` Setup Link**: Supports BackPack-style port syntax (`3053`, `4030=3053`, `3000-3005`, `IP:443=127.0.0.1:2053`) and `sudo rathole --apply 'rh://...'`.
- **Full Kernel Optimization + Backup & Restore**: Backs up original settings to `/etc/rathole/opt-backup.env`, applies BBR + FQ qdisc + 64 MiB socket buffers + `slow_start_after_idle=0` + `mtu_probing=1` + `notsent_lowat` + `nofile=1048576` + MTU `1500` (domestic) + fast keepalive/orphan timeouts, compares original vs live side-by-side, and restores everything cleanly.
- **Stale Half-Close Socket Reaper (`rathole-reap.service`)**: Automatically cleans up `rathole-core` `CLOSE-WAIT` and `FIN-WAIT-2` sockets that have been idle for >=15s with empty queues, preventing FD and RAM leaks without touching active connections.
- **Tunnel Config Backup & Restore**: Export/restore `/etc/rathole` as `.tar.gz` under `/root/rathole-backups/`.
- **GitHub Self-Update & Mirror Fallback**: Built-in `Update` menu pulls the latest release from GitHub with rollback protection and automatically falls back to `gh-proxy.com`, `ghfast.top`, `mirror.ghproxy.com`, `ghproxy.net`, and `wget.la`.
- **Full Self-Uninstall**: Cleanly stops/removes all services, configs, binaries (`/usr/local/bin/rathole`, `/usr/local/bin/rathole-core`), optimizations, and itself.

## Quick Install

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Armin-kho/rathole-mgr/main/install.sh)
```

Or via `gh-proxy.com` on filtered servers:

```bash
bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/Armin-kho/rathole-mgr/main/install.sh)
```

Re-open the menu anytime with:

```bash
sudo rathole
```
