#!/usr/bin/env bash
# ==============================================================================
# Rathole v0.5.0 Multi-Tunnel Manager (BackPack-Style CLI + Auto Port Sync)
# Transport: Noise (X25519) + TCP nodelay=true, keepalive 15/5, heartbeat 30/90
# ==============================================================================
set -uo pipefail

VERSION="2.2.0"
RATHOLE_VERSION="v0.5.0"
GITHUB_REPO="Armin-kho/rathole-mgr"
BIN_PATH="/usr/local/bin/rathole-core"
MGR_INSTALL_PATH="/usr/local/bin/rathole"
LEGACY_MGR_PATH="/usr/local/bin/rathole-mgr"
SYNC_HELPER="/usr/local/sbin/rathole-sync.py"
NET_OPT_SCRIPT="/usr/local/sbin/rathole-net-opt.sh"
CFG_DIR="/etc/rathole"
TUNNELS_DIR="$CFG_DIR/tunnels"
SYSCTL_FILE="/etc/sysctl.d/99-rathole-opt.conf"
LIMITS_FILE="/etc/security/limits.d/99-rathole-opt.conf"
OPT_BACKUP="$CFG_DIR/opt-backup.env"
BACKUP_DIR="/root/rathole-backups"
NET_OPT_SVC="rathole-net-opt"
SYNC_DOM_SVC="rathole-sync-dom"
REAP_SVC="rathole-reap"

# BackPack 3-color theme: Red (accents/numbers/errors), White (titles/values), Gray (hints/rules)
RED='\033[0;31m'
BRED='\033[1;31m'
WHITE='\033[0;37m'
BWHITE='\033[1;37m'
GRAY='\033[0;90m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

rule()    { echo -e "${GRAY}═══════════════════════════════════════════════════════════════${NC}"; }
title()   { echo -e "${BRED}$*${NC}"; }
info()    { echo -e "${WHITE}[*]${NC} $*"; }
ok()      { echo -e "${BWHITE}[+]${NC} $*"; }
warn()    { echo -e "${GRAY}[!]${NC} $*"; }
err()     { echo -e "${BRED}[x]${NC} $*" >&2; }
ask()     { local _p="$1" _v="$2"; if ! read -rp "$_p" "$_v"; then echo ""; warn "Input ended."; exit 0; fi; }
pause()   { echo ""; local _dummy=""; ask "$(echo -e "${GRAY}Press Enter to continue...${NC}")" _dummy; }

menu_item() {
    local n="$1" label="$2" desc="${3:-}"
    if [[ -n "$desc" ]]; then
        printf "  ${RED}%2s)${NC} ${BWHITE}%-22s${NC} ${GRAY}%s${NC}\n" "$n" "$label" "$desc"
    else
        printf "  ${RED}%2s)${NC} ${BWHITE}%-22s${NC}\n" "$n" "$label"
    fi
}

print_logo() {
    clear 2>/dev/null || printf '\033[H\033[2J'
    echo -e "${RED}"
    cat <<'EOF'
  ██████╗  █████╗ ████████╗██╗  ██╗ ██████╗ ██╗     ███████╗
  ██╔══██╗██╔══██╗╚══██╔══╝██║  ██║██╔═══██╗██║     ██╔════╝
  ██████╔╝███████║   ██║   ███████║██║   ██║██║     █████╗  
  ██╔══██╗██╔══██║   ██║   ██╔══██║██║   ██║██║     ██╔══╝  
  ██║  ██║██║  ██║   ██║   ██║  ██║╚██████╔╝███████╗███████╗
  ╚═╝  ╚═╝╚═╝  ╚═╝   ╚═╝   ╚═╝  ╚═╝ ╚═════╝ ╚══════╝╚══════╝
EOF
    echo -e "${NC}  ${BWHITE}Rathole Multi-Tunnel Manager${NC} ${GRAY}v${VERSION} (${RATHOLE_VERSION} · Noise + TCP Tuned)${NC}"
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "Please run as root: sudo bash $0"
        exit 1
    fi
}

ensure_dirs() {
    mkdir -p "$CFG_DIR" "$TUNNELS_DIR"
}

check_deps() {
    local missing=()
    for cmd in curl python3 ss tc awk ip systemctl openssl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        warn "Missing required tools: ${missing[*]}. Attempting install..."
        if command -v apt-get >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y -qq curl python3 iproute2 openssl ca-certificates >/dev/null
        fi
    fi
}

self_install() {
    # Migrate legacy ELF engine binary from /usr/local/bin/rathole -> /usr/local/bin/rathole-core
    if [[ -f "$MGR_INSTALL_PATH" ]] && ! grep -q "Rathole Multi-Tunnel Manager" "$MGR_INSTALL_PATH" 2>/dev/null; then
        if [[ ! -x "$BIN_PATH" ]]; then
            cp -f "$MGR_INSTALL_PATH" "$BIN_PATH"
            chmod +x "$BIN_PATH"
        fi
    fi
    # Update any existing systemd units pointing at old /usr/local/bin/rathole path
    local unit_changed=0
    for u in /etc/systemd/system/rathole-*.service; do
        [[ -f "$u" ]] || continue
        if grep -q "ExecStart=/usr/local/bin/rathole " "$u" 2>/dev/null; then
            sed -i "s|ExecStart=/usr/local/bin/rathole |ExecStart=${BIN_PATH} |g" "$u"
            unit_changed=1
        fi
    done
    (( unit_changed == 1 )) && systemctl daemon-reload 2>/dev/null || true

    local self_real
    self_real=$(readlink -f "$0" 2>/dev/null || echo "$0")
    if [[ "$self_real" != "$MGR_INSTALL_PATH" && -f "$self_real" ]]; then
        cp -f "$self_real" "$MGR_INSTALL_PATH"
        chmod +x "$MGR_INSTALL_PATH"
    fi
    rm -f "$LEGACY_MGR_PATH" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Embedded Python Helper: /usr/local/sbin/rathole-sync.py
# Handles port conflict checks, port mapping parsing, rh:// link encode/decode,
# Foreign sync listener, Domestic push + background reconciliation daemon.
# ------------------------------------------------------------------------------
write_sync_helper() {
    mkdir -p /usr/local/sbin
    cat > "$SYNC_HELPER" <<'PYEOF'
#!/usr/bin/env python3
import base64
import glob
import hashlib
import hmac
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time

TUNNELS_DIR = "/etc/rathole/tunnels"


def load_meta(name):
    path = os.path.join(TUNNELS_DIR, f"{name}.meta")
    data = {}
    if not os.path.exists(path):
        return data
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            data[k.strip()] = v.strip()
    return data


def save_meta(name, data):
    path = os.path.join(TUNNELS_DIR, f"{name}.meta")
    with open(path, "w", encoding="utf-8") as f:
        for k, v in data.items():
            f.write(f"{k}={v}\n")


def parse_toml_services(toml_path):
    """Extract services and target_map comments from a rathole toml file."""
    services = []
    target_map = {}
    if not os.path.exists(toml_path):
        return services, target_map
    cur = None
    with open(toml_path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if line.startswith("# target_map "):
                rest = line[len("# target_map "):].strip()
                if "=" in rest:
                    k, v = rest.split("=", 1)
                    target_map[k.strip()] = v.strip()
                continue
            m = re.match(r'^\[(server|client)\.services\.([^\]]+)\]$', line)
            if m:
                if cur:
                    services.append(cur)
                svc_name = m.group(2)
                cur = {"name": svc_name, "type": "tcp", "bind_addr": "", "local_addr": ""}
                continue
            if line.startswith("["):
                if cur:
                    services.append(cur)
                    cur = None
                continue
            if cur and "=" in line:
                k, v = [x.strip() for x in line.split("=", 1)]
                v = v.strip('"').strip("'")
                if k in ("type", "bind_addr", "local_addr"):
                    cur[k] = v
        if cur:
            services.append(cur)
    # Filter out internal __sync
    fwd = []
    for s in services:
        if s["name"] == "__sync":
            continue
        if not s["local_addr"] and s["name"] in target_map:
            s["local_addr"] = target_map[s["name"]]
        fwd.append(s)
    return fwd, target_map


def canonical_services_payload(services):
    norm = []
    for s in services:
        norm.append({
            "name": s["name"],
            "type": s["type"],
            "local_addr": s.get("local_addr", ""),
        })
    norm.sort(key=lambda x: x["name"])
    return norm


def services_hash(services):
    norm = canonical_services_payload(services)
    raw = json.dumps(norm, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def sign_msg(token, obj):
    body = json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hmac.new(token.encode("utf-8"), body, hashlib.sha256).hexdigest()


def verify_msg(token, obj, mac):
    expected = sign_msg(token, obj)
    return hmac.compare_digest(expected, mac or "")


def get_listening_ports_ss():
    """Return set of (proto, ip, port) currently bound in kernel via ss."""
    used = set()
    try:
        out = subprocess.check_output(["ss", "-H", "-tuln"], text=True, stderr=subprocess.DEVNULL)
    except Exception:
        return used
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        proto = parts[0].lower()
        if proto not in ("tcp", "udp"):
            continue
        local = parts[4]
        if local.startswith("["):
            m = re.match(r'^\[([^\]]+)\]:(\d+)$', local)
            if m:
                used.add((proto, m.group(1), int(m.group(2))))
        elif ":" in local:
            ip, port_s = local.rsplit(":", 1)
            ip = ip.split("%")[0]
            if ip == "*":
                ip = "0.0.0.0"
            if port_s.isdigit():
                used.add((proto, ip, int(port_s)))
    return used


def get_all_tunnel_bindings(exclude_tunnel=None):
    """Return list of (tunnel_name, proto, ip, port, kind) from all tunnel tomls."""
    bindings = []
    for path in sorted(glob.glob(os.path.join(TUNNELS_DIR, "*.toml"))):
        tname = os.path.basename(path)[:-5]
        if exclude_tunnel and tname == exclude_tunnel:
            continue
        cur_sec = ""
        cur_type = "tcp"
        with open(path, "r", encoding="utf-8") as f:
            for raw in f:
                line = raw.strip()
                if line.startswith("[") and line.endswith("]"):
                    cur_sec = line[1:-1]
                    cur_type = "tcp"
                    continue
                if "=" in line and not line.startswith("#"):
                    k, v = [x.strip() for x in line.split("=", 1)]
                    v = v.strip('"').strip("'")
                    if k == "type":
                        cur_type = v
                    elif k == "bind_addr" and ":" in v:
                        ip, p_s = v.rsplit(":", 1)
                        ip = ip.strip("[]")
                        if p_s.isdigit():
                            kind = "control" if cur_sec == "server" else ("sync" if "__sync" in cur_sec else "forward")
                            bindings.append((tname, cur_type if kind != "control" else "tcp", ip, int(p_s), kind))
                    elif k == "local_addr" and "__sync" in cur_sec and ":" in v:
                        ip, p_s = v.rsplit(":", 1)
                        ip = ip.strip("[]")
                        if p_s.isdigit():
                            bindings.append((tname, "tcp", ip, int(p_s), "sync_local"))
    # Also check legacy /etc/rathole/server.toml if active
    legacy = "/etc/rathole/server.toml"
    if os.path.exists(legacy):
        with open(legacy, "r", encoding="utf-8") as f:
            for raw in f:
                line = raw.strip()
                if line.startswith("bind_addr"):
                    v = line.split("=", 1)[1].strip().strip('"')
                    if ":" in v:
                        ip, p_s = v.rsplit(":", 1)
                        if p_s.isdigit():
                            bindings.append(("legacy", "tcp", ip, int(p_s), "legacy"))
    return bindings


def ip_conflicts(ip_a, ip_b):
    wildcards = ("0.0.0.0", "::", "*", "")
    if ip_a in wildcards or ip_b in wildcards:
        return True
    return ip_a == ip_b


def check_port_free(proto, ip, port, exclude_tunnel=None, own_fwd_ports=None):
    """Returns (True, '') or (False, reason)."""
    own_fwd_ports = own_fwd_ports or set()
    ss_used = get_listening_ports_ss()
    for sp, sip, sport in ss_used:
        if sp == proto and sport == port and ip_conflicts(ip, sip):
            if (proto, ip, port) in own_fwd_ports:
                continue
            return False, f"already listening in kernel ({sp} {sip}:{sport})"
    for tname, tp, tip, tport, kind in get_all_tunnel_bindings(exclude_tunnel=exclude_tunnel):
        if tp == proto and tport == port and ip_conflicts(ip, tip):
            return False, f"used by tunnel '{tname}' ({kind} {tip}:{tport})"
    # Try live bind if port not in own_fwd_ports
    if (proto, ip, port) not in own_fwd_ports:
        try:
            fam = socket.AF_INET6 if ":" in ip else socket.AF_INET
            stype = socket.SOCK_DGRAM if proto == "udp" else socket.SOCK_STREAM
            s = socket.socket(fam, stype)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind((ip if ip else "0.0.0.0", port))
            s.close()
        except OSError as e:
            return False, f"bind test failed on {ip}:{port} ({e.strerror})"
    return True, ""


def alloc_sync_addr():
    """Find first free 127.0.10.X:29000 not used in ss or any tunnel config."""
    used_ips = set()
    used_pairs = set()
    for _, _, tip, tport, _ in get_all_tunnel_bindings():
        if tport == 29000:
            used_ips.add(tip)
        used_pairs.add((tip, tport))
    for path in sorted(glob.glob(os.path.join(TUNNELS_DIR, "*.meta"))):
        tname = os.path.basename(path)[:-5]
        m = load_meta(tname)
        if m.get("SYNC_ADDR") and m.get("SYNC_PORT"):
            used_pairs.add((m["SYNC_ADDR"], int(m["SYNC_PORT"])))
            if int(m["SYNC_PORT"]) == 29000:
                used_ips.add(m["SYNC_ADDR"])
    ss_used = get_listening_ports_ss()
    for _, sip, sport in ss_used:
        used_pairs.add((sip, sport))
    for last_octet in range(1, 254):
        cand_ip = f"127.0.10.{last_octet}"
        if cand_ip in used_ips or (cand_ip, 29000) in used_pairs:
            continue
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind((cand_ip, 29000))
            s.close()
            return f"{cand_ip}:29000"
        except OSError:
            continue
    # Fallback dynamic port on 127.0.10.1
    for port in range(29001, 29999):
        if ("127.0.10.1", port) in used_pairs:
            continue
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind(("127.0.10.1", port))
            s.close()
            return f"127.0.10.1:{port}"
        except OSError:
            continue
    raise RuntimeError("No free loopback sync address found")


def alloc_ctrl_port(start=23301):
    for p in range(start, 65000):
        ok, _ = check_port_free("tcp", "0.0.0.0", p)
        if ok:
            return p
    raise RuntimeError("No free control port found")


def parse_port_mappings(spec, use_udp=True):
    """
    Parse BackPack-style port mappings:
      3053
      4030=3053
      4030=127.0.0.1:3053
      85.10.11.12:443=127.0.0.1:2053
      3000-3005
      4000-4005=3000-3005
    Returns list of dicts: {listen_ip, listen_port, target_ip, target_port, protos}
    """
    items = [x.strip() for x in spec.replace(" ", "").split(",") if x.strip()]
    if not items:
        raise ValueError("No ports specified")
    protos = ["tcp", "udp"] if use_udp else ["tcp"]
    result = []
    seen = set()

    def split_host_port(hp, default_ip):
        if hp.startswith("["):
            m = re.match(r'^\[([^\]]+)\]:(.+)$', hp)
            if not m:
                raise ValueError(f"Invalid address: {hp}")
            return m.group(1), m.group(2)
        if ":" in hp:
            ip, p = hp.rsplit(":", 1)
            return ip, p
        return default_ip, hp

    def parse_range(pstr):
        if "-" in pstr:
            a, b = pstr.split("-", 1)
            if not (a.isdigit() and b.isdigit()):
                raise ValueError(f"Invalid port range: {pstr}")
            sa, sb = int(a), int(b)
            if sa < 1 or sb > 65535 or sa > sb or (sb - sa) > 500:
                raise ValueError(f"Invalid port range: {pstr}")
            return list(range(sa, sb + 1))
        if not pstr.isdigit() or not (1 <= int(pstr) <= 65535):
            raise ValueError(f"Invalid port: {pstr}")
        return [int(pstr)]

    for item in items:
        item_protos = list(protos)
        if item.endswith("/tcp"):
            item_protos = ["tcp"]
            item = item[:-4]
        elif item.endswith("/udp"):
            item_protos = ["udp"]
            item = item[:-4]

        if "=" in item:
            lhs, rhs = item.split("=", 1)
        else:
            lhs, rhs = item, item

        lip, l_pstr = split_host_port(lhs, "0.0.0.0")
        tip, t_pstr = split_host_port(rhs, "127.0.0.1")
        lports = parse_range(l_pstr)
        tports = parse_range(t_pstr)

        if len(lports) != len(tports):
            if len(tports) == 1:
                tports = tports * len(lports)
            else:
                raise ValueError(f"Range length mismatch in '{item}'")

        for lp, tp in zip(lports, tports):
            key = (lip, lp, tuple(item_protos))
            if key in seen:
                continue
            seen.add(key)
            result.append({
                "listen_ip": lip,
                "listen_port": lp,
                "target_ip": tip,
                "target_port": tp,
                "protos": item_protos,
            })
    return result


def fmt_addr(ip, port):
    if ":" in ip and not ip.startswith("["):
        return f"[{ip}]:{port}"
    return f"{ip}:{port}"


def build_domestic_toml(meta, mappings):
    lines = [
        f'# rathole-mgr tunnel: {meta["NAME"]} (role=domestic)',
        f'# token = "{meta["TOKEN"]}"',
        f'# noise_public_key = "{meta["PUB_KEY"]}"',
        "[server]",
        f'bind_addr = "{meta["CTRL_BIND"]}"',
        "heartbeat_interval = 30",
        "",
        "[server.transport]",
        'type = "noise"',
        "",
        "[server.transport.tcp]",
        "nodelay = true",
        "keepalive_secs = 15",
        "keepalive_interval = 5",
        "",
        "[server.transport.noise]",
        f'local_private_key = "{meta["PRIV_KEY"]}"',
        "",
        "[server.services.__sync]",
        'type = "tcp"',
        f'token = "{meta["TOKEN"]}"',
        f'bind_addr = "{meta["SYNC_ADDR"]}:{meta["SYNC_PORT"]}"',
    ]
    for m in mappings:
        for p in m["protos"]:
            sname = f'fwd{m["listen_port"]}_{p}'
            taddr = fmt_addr(m["target_ip"], m["target_port"])
            baddr = fmt_addr(m["listen_ip"], m["listen_port"])
            lines += [
                "",
                f"# target_map {sname}={taddr}",
                f"[server.services.{sname}]",
                f'type = "{p}"',
                f'token = "{meta["TOKEN"]}"',
                f'bind_addr = "{baddr}"',
            ]
    return "\n".join(lines) + "\n"


def build_foreign_toml(meta, services):
    lines = [
        f'# rathole-mgr tunnel: {meta["NAME"]} (role=foreign)',
        f'# token = "{meta["TOKEN"]}"',
        "[client]",
        f'remote_addr = "{meta["DOM_IP"]}:{meta["CTRL_PORT"]}"',
        "heartbeat_timeout = 90",
        "retry_interval = 1",
        "",
        "[client.transport]",
        'type = "noise"',
        "",
        "[client.transport.tcp]",
        "nodelay = true",
        "keepalive_secs = 15",
        "keepalive_interval = 5",
        "",
        "[client.transport.noise]",
        f'remote_public_key = "{meta["PUB_KEY"]}"',
        "",
        "[client.services.__sync]",
        'type = "tcp"',
        f'token = "{meta["TOKEN"]}"',
        f'local_addr = "{meta["SYNC_ADDR"]}:{meta["SYNC_PORT"]}"',
    ]
    for s in services:
        lines += [
            "",
            f'[client.services.{s["name"]}]',
            f'type = "{s["type"]}"',
            f'token = "{meta["TOKEN"]}"',
            f'local_addr = "{s["local_addr"]}"',
        ]
    return "\n".join(lines) + "\n"


def rpc_call(addr, port, token, req_obj, timeout=4.0):
    payload = dict(req_obj)
    payload["ts"] = int(time.time())
    mac = sign_msg(token, payload)
    wire = json.dumps({"payload": payload, "mac": mac}, separators=(",", ":")).encode("utf-8") + b"\n"
    s = socket.create_connection((addr, int(port)), timeout=timeout)
    try:
        s.sendall(wire)
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        if not buf:
            return {"ok": False, "error": "empty response"}
        return json.loads(buf.decode("utf-8").strip())
    finally:
        s.close()


def push_tunnel(name, wait_secs=10):
    meta = load_meta(name)
    if meta.get("ROLE") != "domestic":
        return False, "not a domestic tunnel"
    toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
    services, _ = parse_toml_services(toml_path)
    norm = canonical_services_payload(services)
    deadline = time.time() + wait_secs
    last_err = "timeout"
    while True:
        try:
            resp = rpc_call(meta["SYNC_ADDR"], meta["SYNC_PORT"], meta["TOKEN"], {"cmd": "SYNC", "services": norm}, timeout=3.5)
            if resp.get("ok"):
                return True, f'synced ({resp.get("count", len(norm))} services, changed={resp.get("changed")})'
            last_err = resp.get("error", "unknown error")
        except Exception as e:
            last_err = str(e)
        if time.time() >= deadline:
            break
        time.sleep(0.8)
    return False, last_err


def run_client_daemon(name):
    meta = load_meta(name)
    if meta.get("ROLE") != "foreign":
        sys.exit(1)
    listen_ip = meta["SYNC_ADDR"]
    listen_port = int(meta["SYNC_PORT"])
    token = meta["TOKEN"]
    toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((listen_ip, listen_port))
    srv.listen(32)

    def delayed_restart():
        time.sleep(0.25)
        subprocess.run(["systemctl", "restart", f"rathole-client@{name}.service"], check=False)

    while True:
        conn, _ = srv.accept()
        try:
            conn.settimeout(5.0)
            buf = b""
            while b"\n" not in buf and len(buf) < 1048576:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
            msg = json.loads(buf.decode("utf-8").strip())
            payload = msg.get("payload", {})
            mac = msg.get("mac", "")
            if not verify_msg(token, payload, mac):
                conn.sendall(b'{"ok":false,"error":"auth_failed"}\n')
                continue
            cmd = payload.get("cmd")
            cur_services, _ = parse_toml_services(toml_path)
            cur_hash = services_hash(cur_services)
            if cmd == "PING":
                resp = {"ok": True, "hash": cur_hash, "count": len(cur_services)}
                conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
            elif cmd == "SYNC":
                new_services = canonical_services_payload(payload.get("services", []))
                new_hash = services_hash(new_services)
                changed = (new_hash != cur_hash)
                if changed:
                    new_toml = build_foreign_toml(meta, new_services)
                    tmp = toml_path + ".tmp"
                    with open(tmp, "w", encoding="utf-8") as f:
                        f.write(new_toml)
                    os.replace(tmp, toml_path)
                    threading.Thread(target=delayed_restart, daemon=True).start()
                resp = {"ok": True, "changed": changed, "count": len(new_services), "hash": new_hash}
                conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
            else:
                conn.sendall(b'{"ok":false,"error":"unknown_cmd"}\n')
        except Exception as e:
            try:
                conn.sendall((json.dumps({"ok": False, "error": str(e)}) + "\n").encode("utf-8"))
            except Exception:
                pass
        finally:
            conn.close()


def run_dom_daemon():
    """Periodically ensure every domestic tunnel stays synced with its foreign peer."""
    while True:
        for path in sorted(glob.glob(os.path.join(TUNNELS_DIR, "*.meta"))):
            name = os.path.basename(path)[:-5]
            try:
                meta = load_meta(name)
                if meta.get("ROLE") != "domestic":
                    continue
                toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
                services, _ = parse_toml_services(toml_path)
                want_hash = services_hash(services)
                resp = rpc_call(meta["SYNC_ADDR"], meta["SYNC_PORT"], meta["TOKEN"], {"cmd": "PING"}, timeout=2.5)
                if resp.get("ok") and resp.get("hash") != want_hash:
                    push_tunnel(name, wait_secs=2)
            except Exception:
                pass
        time.sleep(12)


def make_link(name):
    meta = load_meta(name)
    toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
    services, _ = parse_toml_services(toml_path)
    obj = {
        "v": 2,
        "name": meta["NAME"],
        "dom_ip": meta["DOM_IP"],
        "ctrl_port": int(meta["CTRL_PORT"]),
        "pub_key": meta["PUB_KEY"],
        "token": meta["TOKEN"],
        "services": canonical_services_payload(services),
    }
    raw = json.dumps(obj, separators=(",", ":")).encode("utf-8")
    b64 = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
    return "rh://" + b64


def decode_link(link_str):
    s = re.sub(r'\s+', '', link_str.strip()).strip("'").strip('"')
    if not s.startswith("rh://"):
        raise ValueError("Link must start with rh://")
    b64 = s[5:]
    b64 += "=" * ((4 - len(b64) % 4) % 4)
    obj = json.loads(base64.urlsafe_b64decode(b64).decode("utf-8"))
    for k in ("dom_ip", "ctrl_port", "pub_key", "token"):
        if k not in obj:
            raise ValueError(f"Missing field in link: {k}")
    return obj


def _split_ip_port(ep):
    if ep.startswith("["):
        m = re.match(r'^\[([^\]]+)\]:(\d+)$', ep)
        return (m.group(1), m.group(2)) if m else (None, None)
    if ":" in ep:
        ip, port = ep.rsplit(":", 1)
        return ip.split("%")[0], port
    return None, None


def reap_stale_rathole_sockets(idle_ms=15000):
    """Close rathole-core CLOSE-WAIT / FIN-WAIT-2 sockets idle >= idle_ms."""
    killed = 0
    for state in ("close-wait", "fin-wait-2"):
        try:
            raw = subprocess.check_output(["ss", "-tinp", "state", state], text=True, stderr=subprocess.DEVNULL)
        except Exception:
            continue
        lines = raw.splitlines()
        i = 0
        while i < len(lines):
            hdr = lines[i]
            info = lines[i + 1] if i + 1 < len(lines) and lines[i + 1].startswith(("\t", " ")) else ""
            i += 2 if info else 1
            if "rathole-core" not in hdr:
                continue
            parts = hdr.split()
            if len(parts) < 4:
                continue
            try:
                recv_q, send_q = int(parts[0]), int(parts[1])
            except ValueError:
                continue
            if recv_q != 0 or send_q != 0:
                continue
            m_rcv = re.search(r"lastrcv:(\d+)", info)
            m_snd = re.search(r"lastsnd:(\d+)", info)
            m_ack = re.search(r"lastack:(\d+)", info)
            # Require at least lastrcv and lastsnd >= idle_ms (and lastack >= idle_ms if present)
            if not m_rcv or not m_snd:
                continue
            if int(m_rcv.group(1)) < idle_ms or int(m_snd.group(1)) < idle_ms:
                continue
            if m_ack and int(m_ack.group(1)) < idle_ms:
                continue
            lip, lport = _split_ip_port(parts[2])
            rip, rport = _split_ip_port(parts[3])
            if not (lip and lport and rip and rport):
                continue
            subprocess.run(
                ["ss", "-K", "src", lip, "sport", "=", f":{lport}", "dst", rip, "dport", "=", f":{rport}"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            killed += 1
    return killed


def run_reap_daemon():
    while True:
        try:
            reap_stale_rathole_sockets(idle_ms=15000)
        except Exception:
            pass
        time.sleep(10)


def main():
    if len(sys.argv) < 2:
        sys.exit(1)
    cmd = sys.argv[1]
    if cmd == "reap-once":
        print(reap_stale_rathole_sockets(idle_ms=15000))
        return
    elif cmd == "reap-daemon":
        run_reap_daemon()
        return
    if cmd == "alloc-sync":
        print(alloc_sync_addr())
    elif cmd == "alloc-ctrl":
        start = int(sys.argv[2]) if len(sys.argv) > 2 else 23301
        print(alloc_ctrl_port(start))
    elif cmd == "check-ctrl":
        hp = sys.argv[2]
        ip, p = hp.rsplit(":", 1) if ":" in hp else ("0.0.0.0", hp)
        ip = ip.strip("[]")
        ok, msg = check_port_free("tcp", ip, int(p))
        if not ok:
            print(msg)
            sys.exit(1)
    elif cmd == "parse-ports":
        spec = sys.argv[2]
        use_udp = sys.argv[3] == "1"
        tname = sys.argv[4] if len(sys.argv) > 4 else ""
        skip_bind = (len(sys.argv) > 5 and sys.argv[5] == "nobind")
        mappings = parse_port_mappings(spec, use_udp=use_udp)
        if not skip_bind:
            own = set()
            if tname:
                tpath = os.path.join(TUNNELS_DIR, f"{tname}.toml")
                svcs, _ = parse_toml_services(tpath)
                for s in svcs:
                    if ":" in s.get("bind_addr", ""):
                        bip, bp = s["bind_addr"].rsplit(":", 1)
                        own.add((s["type"], bip, int(bp)))
            for m in mappings:
                for p in m["protos"]:
                    ok, reason = check_port_free(p, m["listen_ip"], m["listen_port"], exclude_tunnel=tname or None, own_fwd_ports=own)
                    if not ok:
                        print(f'CONFLICT {p.upper()} {m["listen_ip"]}:{m["listen_port"]} -> {reason}', file=sys.stderr)
                        sys.exit(1)
        print(json.dumps(mappings))
    elif cmd == "write-dom":
        # write-dom <name> <mode:create|add|replace> <mappings_json>
        name, mode, mjson = sys.argv[2], sys.argv[3], sys.argv[4]
        meta = load_meta(name)
        new_maps = json.loads(mjson)
        toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
        if mode == "add":
            cur_svcs, _ = parse_toml_services(toml_path)
            merged = {}
            for s in cur_svcs:
                bip, bp = s["bind_addr"].rsplit(":", 1)
                tip, tp = s["local_addr"].rsplit(":", 1)
                key = (bip, int(bp))
                if key not in merged:
                    merged[key] = {"listen_ip": bip, "listen_port": int(bp), "target_ip": tip, "target_port": int(tp), "protos": []}
                if s["type"] not in merged[key]["protos"]:
                    merged[key]["protos"].append(s["type"])
            for m in new_maps:
                key = (m["listen_ip"], m["listen_port"])
                if key in merged:
                    for pr in m["protos"]:
                        if pr not in merged[key]["protos"]:
                            merged[key]["protos"].append(pr)
                    merged[key]["target_ip"] = m["target_ip"]
                    merged[key]["target_port"] = m["target_port"]
                else:
                    merged[key] = m
            final_maps = list(merged.values())
        else:
            final_maps = new_maps
        content = build_domestic_toml(meta, final_maps)
        with open(toml_path, "w", encoding="utf-8") as f:
            f.write(content)
    elif cmd == "del-dom-ports":
        name, spec = sys.argv[2], sys.argv[3]
        del_maps = parse_port_mappings(spec, use_udp=True)
        del_ports = {m["listen_port"] for m in del_maps}
        meta = load_meta(name)
        toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
        cur_svcs, _ = parse_toml_services(toml_path)
        kept = {}
        for s in cur_svcs:
            bip, bp = s["bind_addr"].rsplit(":", 1)
            if int(bp) in del_ports:
                continue
            tip, tp = s["local_addr"].rsplit(":", 1)
            key = (bip, int(bp))
            if key not in kept:
                kept[key] = {"listen_ip": bip, "listen_port": int(bp), "target_ip": tip, "target_port": int(tp), "protos": []}
            kept[key]["protos"].append(s["type"])
        with open(toml_path, "w", encoding="utf-8") as f:
            f.write(build_domestic_toml(meta, list(kept.values())))
    elif cmd == "write-foreign":
        name, svcs_json = sys.argv[2], sys.argv[3]
        meta = load_meta(name)
        svcs = canonical_services_payload(json.loads(svcs_json))
        toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
        with open(toml_path, "w", encoding="utf-8") as f:
            f.write(build_foreign_toml(meta, svcs))
    elif cmd == "maps-to-svcs":
        maps = json.loads(sys.argv[2])
        svcs = []
        for m in maps:
            lp = m["listen_port"]
            taddr = fmt_addr(m["target_ip"], m["target_port"])
            for p in m["protos"]:
                svcs.append({"name": f"fwd{lp}_{p}", "type": p, "local_addr": taddr})
        print(json.dumps(svcs))
    elif cmd == "make-link":
        print(make_link(sys.argv[2]))
    elif cmd == "decode-link":
        print(json.dumps(decode_link(sys.argv[2])))
    elif cmd == "push":
        name = sys.argv[2]
        wait_s = int(sys.argv[3]) if len(sys.argv) > 3 else 10
        ok, msg = push_tunnel(name, wait_secs=wait_s)
        print(msg)
        sys.exit(0 if ok else 1)
    elif cmd == "ping":
        name = sys.argv[2]
        meta = load_meta(name)
        resp = rpc_call(meta["SYNC_ADDR"], meta["SYNC_PORT"], meta["TOKEN"], {"cmd": "PING"}, timeout=2.5)
        print(json.dumps(resp))
        sys.exit(0 if resp.get("ok") else 1)
    elif cmd == "client-daemon":
        run_client_daemon(sys.argv[2])
    elif cmd == "dom-daemon":
        run_dom_daemon()
    elif cmd in ("status-json", "status-table"):
        rows = []
        for path in sorted(glob.glob(os.path.join(TUNNELS_DIR, "*.meta"))):
            name = os.path.basename(path)[:-5]
            m = load_meta(name)
            toml_path = os.path.join(TUNNELS_DIR, f"{name}.toml")
            svcs, _ = parse_toml_services(toml_path)
            role = m.get("ROLE", "?")
            svc_role = "server" if role == "domestic" else "client"
            svc_unit = f"rathole-{svc_role}@{name}.service"
            st = subprocess.run(["systemctl", "is-active", svc_unit], capture_output=True, text=True).stdout.strip() or "inactive"
            ports_summary = []
            seen_p = set()
            for s in svcs:
                if role == "domestic":
                    bp = s.get("bind_addr", "").rsplit(":", 1)[-1]
                    lp = s.get("local_addr", "").rsplit(":", 1)[-1]
                    tag = bp if bp == lp else f"{bp}->{lp}"
                else:
                    tag = s.get("local_addr", "")
                if tag and tag not in seen_p:
                    seen_p.add(tag)
                    ports_summary.append(tag)
            sync_state = "-"
            if role == "domestic" and st == "active":
                try:
                    resp = rpc_call(m["SYNC_ADDR"], m["SYNC_PORT"], m["TOKEN"], {"cmd": "PING"}, timeout=1.2)
                    if resp.get("ok"):
                        sync_state = "SYNCED" if resp.get("hash") == services_hash(svcs) else "PENDING"
                    else:
                        sync_state = "ERR"
                except Exception:
                    sync_state = "OFFLINE"
            elif role == "foreign":
                sst = subprocess.run(["systemctl", "is-active", f"rathole-sync-client@{name}.service"], capture_output=True, text=True).stdout.strip()
                sync_state = "LISTENING" if sst == "active" else sst
            ctrl_val = m.get("CTRL_BIND") if role == "domestic" else (m.get("DOM_IP", "") + ":" + m.get("CTRL_PORT", ""))
            sync_ep_val = m.get("SYNC_ADDR", "") + ":" + m.get("SYNC_PORT", "")
            rows.append({
                "name": name,
                "role": role,
                "state": st,
                "ctrl": ctrl_val,
                "sync_ep": sync_ep_val,
                "sync_state": sync_state,
                "ports": ", ".join(ports_summary) if ports_summary else "(none)",
                "svcs": svcs,
            })
        if cmd == "status-table":
            if not rows:
                print("  \033[90m(No tunnels configured yet)\033[0m")
            else:
                print("  \033[90m%-14s %-9s %-9s %-22s %-10s %s\033[0m" % ("NAME", "ROLE", "STATE", "PEER / BIND", "SYNC", "PORTS"))
                for r in rows:
                    print("  \033[1;37m%-14s\033[0m %-9s %-9s %-22s %-10s %s" % (
                        r["name"], r["role"], r["state"], r["ctrl"], r["sync_state"], r["ports"]
                    ))
        else:
            print(json.dumps(rows))


if __name__ == "__main__":
    main()
PYEOF
    chmod +x "$SYNC_HELPER"
}

write_systemd_units() {
    cat > "/etc/systemd/system/rathole-server@.service" <<EOF
[Unit]
Description=Rathole Reverse Tunnel Server (%i)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${BIN_PATH} ${TUNNELS_DIR}/%i.toml
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    cat > "/etc/systemd/system/rathole-client@.service" <<EOF
[Unit]
Description=Rathole Reverse Tunnel Client (%i)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${BIN_PATH} ${TUNNELS_DIR}/%i.toml
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    cat > "/etc/systemd/system/rathole-sync-client@.service" <<EOF
[Unit]
Description=Rathole Auto-Sync Listener (%i)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/env python3 ${SYNC_HELPER} client-daemon %i
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

    cat > "/etc/systemd/system/${SYNC_DOM_SVC}.service" <<EOF
[Unit]
Description=Rathole Domestic Auto-Sync Reconciler
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/env python3 ${SYNC_HELPER} dom-daemon
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    cat > "/etc/systemd/system/${REAP_SVC}.service" <<EOF
[Unit]
Description=Rathole Stale Half-Close Socket Reaper (15s idle CLOSE-WAIT/FIN-WAIT-2)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/env python3 ${SYNC_HELPER} reap-daemon
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "${REAP_SVC}.service" >/dev/null 2>&1 || true
}

# ------------------------------------------------------------------------------
# Binary Installation with Automatic GitHub Mirror Fallback (gh-proxy.com etc.)
# ------------------------------------------------------------------------------
install_rathole_binary() {
    local force="${1:-no}"
    if [[ -x "$BIN_PATH" && "$force" != "yes" ]]; then
        return 0
    fi

    local arch target
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) target="x86_64-unknown-linux-gnu" ;;
        aarch64|arm64) target="aarch64-unknown-linux-gnu" ;;
        *) err "Unsupported architecture: $arch"; return 1 ;;
    esac

    local orig_url="https://github.com/rathole-org/rathole/releases/download/${RATHOLE_VERSION}/rathole-${target}.zip"
    local candidates=(
        "$orig_url"
        "https://gh-proxy.com/${orig_url}"
        "https://ghfast.top/${orig_url}"
        "https://mirror.ghproxy.com/${orig_url}"
        "https://ghproxy.net/${orig_url}"
        "https://wget.la/${orig_url}"
    )

    local tmpdir
    tmpdir=$(mktemp -d)
    local downloaded=0

    for url in "${candidates[@]}"; do
        info "Trying download: ${GRAY}${url}${NC}"
        if curl -fL --connect-timeout 7 --max-time 60 -o "$tmpdir/rathole.zip" "$url" 2>/dev/null; then
            if python3 -m zipfile -t "$tmpdir/rathole.zip" >/dev/null 2>&1; then
                downloaded=1
                ok "Downloaded valid archive."
                break
            else
                warn "Mirror returned invalid/HTML file, trying next..."
            fi
        else
            warn "Failed or timed out, trying next mirror..."
        fi
    done

    if [[ $downloaded -eq 0 ]]; then
        read -rp "All mirrors failed. Enter custom HTTP/SOCKS proxy or local zip path: " custom
        if [[ -f "$custom" ]]; then
            cp -f "$custom" "$tmpdir/rathole.zip"
            downloaded=1
        elif [[ -n "$custom" ]]; then
            curl -fL -x "$custom" --connect-timeout 15 --max-time 90 -o "$tmpdir/rathole.zip" "$orig_url" && downloaded=1
        fi
    fi

    if [[ $downloaded -eq 0 ]]; then
        err "Could not download Rathole ${RATHOLE_VERSION}."
        rm -rf "$tmpdir"
        return 1
    fi

    python3 -m zipfile -e "$tmpdir/rathole.zip" "$tmpdir"
    if [[ ! -f "$tmpdir/rathole" ]]; then
        err "Archive did not contain 'rathole' binary."
        rm -rf "$tmpdir"
        return 1
    fi

    install -m 0755 "$tmpdir/rathole" "$BIN_PATH"
    rm -rf "$tmpdir"
    ok "Installed Rathole -> $BIN_PATH ($($BIN_PATH --version 2>/dev/null | head -n1))"
}

# ------------------------------------------------------------------------------
# Kernel / Network Optimizations (Backup, Apply, Restore — Ubuntu 22/24/26 Safe)
# ------------------------------------------------------------------------------
detect_default_iface() {
    local iface
    iface=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
    if [[ -z "$iface" ]]; then
        iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
    fi
    echo "$iface"
}

read_sysctl_norm() {
    sysctl -n "$1" 2>/dev/null | awk '{$1=$1; print}'
}

backup_network_settings() {
    local iface="$1"
    ensure_dirs
    if [[ -f "$OPT_BACKUP" ]]; then
        info "Existing network backup preserved at ${OPT_BACKUP}."
        return 0
    fi
    local orig_mtu orig_qdisc orig_txq
    orig_mtu=$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || echo "1500")
    orig_qdisc=$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1 {print $2}')
    orig_txq=$(cat "/sys/class/net/${iface}/tx_queue_len" 2>/dev/null || echo "1000")

    cat > "$OPT_BACKUP" <<EOF
IFACE='${iface}'
ORIG_MTU='${orig_mtu}'
ORIG_QDISC='${orig_qdisc:-fq_codel}'
ORIG_TXQLEN='${orig_txq}'
ORIG_TCP_TIMESTAMPS='$(read_sysctl_norm net.ipv4.tcp_timestamps)'
ORIG_DEFAULT_QDISC='$(read_sysctl_norm net.core.default_qdisc)'
ORIG_CC='$(read_sysctl_norm net.ipv4.tcp_congestion_control)'
ORIG_RMEM_DEFAULT='$(read_sysctl_norm net.core.rmem_default)'
ORIG_WMEM_DEFAULT='$(read_sysctl_norm net.core.wmem_default)'
ORIG_RMEM_MAX='$(read_sysctl_norm net.core.rmem_max)'
ORIG_WMEM_MAX='$(read_sysctl_norm net.core.wmem_max)'
ORIG_TCP_RMEM='$(read_sysctl_norm net.ipv4.tcp_rmem)'
ORIG_TCP_WMEM='$(read_sysctl_norm net.ipv4.tcp_wmem)'
ORIG_UDP_RMEM_MIN='$(read_sysctl_norm net.ipv4.udp_rmem_min)'
ORIG_UDP_WMEM_MIN='$(read_sysctl_norm net.ipv4.udp_wmem_min)'
ORIG_WINDOW_SCALING='$(read_sysctl_norm net.ipv4.tcp_window_scaling)'
ORIG_SLOW_START_IDLE='$(read_sysctl_norm net.ipv4.tcp_slow_start_after_idle)'
ORIG_MTU_PROBING='$(read_sysctl_norm net.ipv4.tcp_mtu_probing)'
ORIG_FASTOPEN='$(read_sysctl_norm net.ipv4.tcp_fastopen)'
ORIG_NO_METRICS='$(read_sysctl_norm net.ipv4.tcp_no_metrics_save)'
ORIG_SACK='$(read_sysctl_norm net.ipv4.tcp_sack)'
ORIG_NOTSENT_LOWAT='$(read_sysctl_norm net.ipv4.tcp_notsent_lowat)'
ORIG_BACKLOG='$(read_sysctl_norm net.core.netdev_max_backlog)'
ORIG_SOMAXCONN='$(read_sysctl_norm net.core.somaxconn)'
ORIG_SYN_BACKLOG='$(read_sysctl_norm net.ipv4.tcp_max_syn_backlog)'
ORIG_TW_BUCKETS='$(read_sysctl_norm net.ipv4.tcp_max_tw_buckets)'
ORIG_FIN_TIMEOUT='$(read_sysctl_norm net.ipv4.tcp_fin_timeout)'
ORIG_ORPHAN_RETRIES='$(read_sysctl_norm net.ipv4.tcp_orphan_retries)'
ORIG_KA_TIME='$(read_sysctl_norm net.ipv4.tcp_keepalive_time)'
ORIG_KA_INTVL='$(read_sysctl_norm net.ipv4.tcp_keepalive_intvl)'
ORIG_KA_PROBES='$(read_sysctl_norm net.ipv4.tcp_keepalive_probes)'
ORIG_TW_REUSE='$(read_sysctl_norm net.ipv4.tcp_tw_reuse)'
ORIG_PORT_RANGE='$(read_sysctl_norm net.ipv4.ip_local_port_range)'
ORIG_FILE_MAX='$(read_sysctl_norm fs.file-max)'
ORIG_CT_MAX='$(read_sysctl_norm net.netfilter.nf_conntrack_max)'
ORIG_CT_TCP_EST='$(read_sysctl_norm net.netfilter.nf_conntrack_tcp_timeout_established)'
BACKUP_TIME='$(date -u +"%Y-%m-%dT%H:%M:%SZ")'
EOF
    ok "Backed up original kernel, socket buffer & NIC settings -> ${OPT_BACKUP}"
}

apply_network_optimizations() {
    local is_domestic="${1:-no}"
    local iface
    iface=$(detect_default_iface)
    if [[ -z "$iface" ]]; then
        warn "Could not detect default network interface."
        return 1
    fi

    backup_network_settings "$iface"

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true

    local avail_cc use_bbr=0
    avail_cc=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
    if [[ " $avail_cc " == *" bbr "* ]]; then
        use_bbr=1
    else
        warn "Kernel does not expose 'bbr' (available: ${avail_cc:-unknown}); keeping current congestion control."
    fi

    local fq_ok=0
    if tc qdisc replace dev "$iface" root fq 2>/dev/null; then
        fq_ok=1
    else
        warn "Could not set 'fq' qdisc on $iface (container/virtual NIC?); skipping tc qdisc."
    fi

    {
        echo "# Rathole high-throughput tunnel optimizations (Ubuntu 22/24/26)"
        echo "net.ipv4.tcp_timestamps = 1"
        (( fq_ok == 1 )) && echo "net.core.default_qdisc = fq"
        (( use_bbr == 1 )) && echo "net.ipv4.tcp_congestion_control = bbr"
        echo "net.ipv4.tcp_window_scaling = 1"
        echo "net.core.rmem_default = 1048576"
        echo "net.core.wmem_default = 1048576"
        echo "net.core.rmem_max = 67108864"
        echo "net.core.wmem_max = 67108864"
        echo "net.ipv4.tcp_rmem = 4096 1048576 33554432"
        echo "net.ipv4.tcp_wmem = 4096 1048576 33554432"
        echo "net.ipv4.udp_rmem_min = 16384"
        echo "net.ipv4.udp_wmem_min = 16384"
        echo "net.ipv4.tcp_slow_start_after_idle = 0"
        echo "net.ipv4.tcp_mtu_probing = 1"
        echo "net.ipv4.tcp_fastopen = 3"
        echo "net.ipv4.tcp_no_metrics_save = 1"
        echo "net.ipv4.tcp_sack = 1"
        echo "net.ipv4.tcp_notsent_lowat = 131072"
        echo "net.core.netdev_max_backlog = 250000"
        echo "net.core.somaxconn = 65536"
        echo "net.ipv4.tcp_max_syn_backlog = 16384"
        echo "net.ipv4.tcp_max_tw_buckets = 262144"
        echo "net.ipv4.tcp_fin_timeout = 15"
        echo "net.ipv4.tcp_orphan_retries = 1"
        echo "net.ipv4.tcp_keepalive_time = 60"
        echo "net.ipv4.tcp_keepalive_intvl = 10"
        echo "net.ipv4.tcp_keepalive_probes = 3"
        echo "net.ipv4.tcp_tw_reuse = 1"
        echo "net.ipv4.ip_local_port_range = 32768 65000"
        local cur_fmax
        cur_fmax=$(read_sysctl_norm fs.file-max)
        if [[ "$cur_fmax" =~ ^[0-9]+$ ]] && (( cur_fmax < 2097152 )); then
            echo "fs.file-max = 2097152"
        fi
        if [[ -w /proc/sys/net/netfilter/nf_conntrack_max ]]; then
            echo "net.netfilter.nf_conntrack_max = 524288"
            echo "net.netfilter.nf_conntrack_tcp_timeout_established = 600"
        fi
    } > "$SYSCTL_FILE"
    sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true

    mkdir -p /etc/security/limits.d
    cat > "$LIMITS_FILE" <<EOF
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF

    local cur_mtu mtu_cmd=""
    cur_mtu=$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || echo "1500")
    if [[ "$is_domestic" == "yes" || "$cur_mtu" -gt 1500 ]]; then
        (( cur_mtu > 1500 )) && info "Fixing jumbo MTU=$cur_mtu on $iface -> 1500 (prevents PMTUD stalls)."
        mtu_cmd="ip link set dev ${iface} mtu 1500 2>/dev/null || true"
    fi

    cat > "$NET_OPT_SCRIPT" <<EOF
#!/usr/bin/env bash
${mtu_cmd}
ip link set dev ${iface} txqueuelen 10000 2>/dev/null || true
$( (( fq_ok == 1 )) && echo "tc qdisc replace dev ${iface} root fq 2>/dev/null || true" )
sysctl -p ${SYSCTL_FILE} >/dev/null 2>&1 || true
EOF
    chmod +x "$NET_OPT_SCRIPT"

    cat > "/etc/systemd/system/${NET_OPT_SVC}.service" <<EOF
[Unit]
Description=Apply FQ qdisc, BBR, socket buffers, and MTU optimizations for Rathole
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${NET_OPT_SCRIPT}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "${NET_OPT_SVC}.service" >/dev/null 2>&1 || true
    systemctl restart "${NET_OPT_SVC}.service" >/dev/null 2>&1 || true
    ok "Applied full tunnel optimizations on $iface (FQ=$( ((fq_ok==1)) && echo on || echo skip ), BBR=$( ((use_bbr==1)) && echo on || echo skip ), 32M/64M buffers, slow_start=0, mtu_probing=1, txq=10000${mtu_cmd:+, MTU=1500})."
}

restore_sysctl_val() {
    local key="$1" val="$2"
    [[ -n "$val" ]] && sysctl -qw "${key}=${val}" 2>/dev/null || true
}

restore_network_optimizations() {
    local quiet="${1:-no}"
    if [[ ! -f "$OPT_BACKUP" ]]; then
        [[ "$quiet" != "quiet" ]] && warn "No optimization backup found at ${OPT_BACKUP}."
        return 1
    fi

    # shellcheck disable=SC1090
    source "$OPT_BACKUP"
    local iface="${IFACE:-$(detect_default_iface)}"

    systemctl stop "${NET_OPT_SVC}.service" 2>/dev/null || true
    systemctl disable "${NET_OPT_SVC}.service" 2>/dev/null || true
    rm -f "/etc/systemd/system/${NET_OPT_SVC}.service" "$NET_OPT_SCRIPT" "$SYSCTL_FILE" "$LIMITS_FILE"
    systemctl daemon-reload 2>/dev/null || true

    restore_sysctl_val "net.ipv4.tcp_timestamps" "${ORIG_TCP_TIMESTAMPS:-}"
    restore_sysctl_val "net.core.default_qdisc" "${ORIG_DEFAULT_QDISC:-}"
    restore_sysctl_val "net.ipv4.tcp_congestion_control" "${ORIG_CC:-}"
    restore_sysctl_val "net.core.rmem_default" "${ORIG_RMEM_DEFAULT:-}"
    restore_sysctl_val "net.core.wmem_default" "${ORIG_WMEM_DEFAULT:-}"
    restore_sysctl_val "net.core.rmem_max" "${ORIG_RMEM_MAX:-}"
    restore_sysctl_val "net.core.wmem_max" "${ORIG_WMEM_MAX:-}"
    restore_sysctl_val "net.ipv4.tcp_rmem" "${ORIG_TCP_RMEM:-}"
    restore_sysctl_val "net.ipv4.tcp_wmem" "${ORIG_TCP_WMEM:-}"
    restore_sysctl_val "net.ipv4.udp_rmem_min" "${ORIG_UDP_RMEM_MIN:-}"
    restore_sysctl_val "net.ipv4.udp_wmem_min" "${ORIG_UDP_WMEM_MIN:-}"
    restore_sysctl_val "net.ipv4.tcp_window_scaling" "${ORIG_WINDOW_SCALING:-}"
    restore_sysctl_val "net.ipv4.tcp_slow_start_after_idle" "${ORIG_SLOW_START_IDLE:-}"
    restore_sysctl_val "net.ipv4.tcp_mtu_probing" "${ORIG_MTU_PROBING:-}"
    restore_sysctl_val "net.ipv4.tcp_fastopen" "${ORIG_FASTOPEN:-}"
    restore_sysctl_val "net.ipv4.tcp_no_metrics_save" "${ORIG_NO_METRICS:-}"
    restore_sysctl_val "net.ipv4.tcp_sack" "${ORIG_SACK:-}"
    restore_sysctl_val "net.ipv4.tcp_notsent_lowat" "${ORIG_NOTSENT_LOWAT:-}"
    restore_sysctl_val "net.core.netdev_max_backlog" "${ORIG_BACKLOG:-}"
    restore_sysctl_val "net.core.somaxconn" "${ORIG_SOMAXCONN:-}"
    restore_sysctl_val "net.ipv4.tcp_max_syn_backlog" "${ORIG_SYN_BACKLOG:-}"
    restore_sysctl_val "net.ipv4.tcp_max_tw_buckets" "${ORIG_TW_BUCKETS:-}"
    restore_sysctl_val "net.ipv4.tcp_fin_timeout" "${ORIG_FIN_TIMEOUT:-}"
    restore_sysctl_val "net.ipv4.tcp_orphan_retries" "${ORIG_ORPHAN_RETRIES:-}"
    restore_sysctl_val "net.ipv4.tcp_keepalive_time" "${ORIG_KA_TIME:-}"
    restore_sysctl_val "net.ipv4.tcp_keepalive_intvl" "${ORIG_KA_INTVL:-}"
    restore_sysctl_val "net.ipv4.tcp_keepalive_probes" "${ORIG_KA_PROBES:-}"
    restore_sysctl_val "net.ipv4.tcp_tw_reuse" "${ORIG_TW_REUSE:-}"
    restore_sysctl_val "net.ipv4.ip_local_port_range" "${ORIG_PORT_RANGE:-}"
    restore_sysctl_val "fs.file-max" "${ORIG_FILE_MAX:-}"
    restore_sysctl_val "net.netfilter.nf_conntrack_max" "${ORIG_CT_MAX:-}"
    restore_sysctl_val "net.netfilter.nf_conntrack_tcp_timeout_established" "${ORIG_CT_TCP_EST:-}"
    sysctl --system >/dev/null 2>&1 || true

    if [[ -n "$iface" ]]; then
        [[ -n "${ORIG_MTU:-}" ]] && ip link set dev "$iface" mtu "$ORIG_MTU" 2>/dev/null || true
        [[ -n "${ORIG_TXQLEN:-}" ]] && ip link set dev "$iface" txqueuelen "$ORIG_TXQLEN" 2>/dev/null || true
        if [[ -n "${ORIG_QDISC:-}" && "$ORIG_QDISC" != "noqueue" ]]; then
            tc qdisc replace dev "$iface" root "$ORIG_QDISC" 2>/dev/null || tc qdisc del dev "$iface" root 2>/dev/null || true
        fi
    fi

    rm -f "$OPT_BACKUP"
    ok "Restored ALL original kernel, buffer & NIC settings on ${iface:-system} (MTU=${ORIG_MTU:-?}, qdisc=${ORIG_QDISC:-?}, cc=${ORIG_CC:-?}, txq=${ORIG_TXQLEN:-?})."
}

show_opt_comparison() {
    echo ""
    if [[ ! -f "$OPT_BACKUP" ]]; then
        warn "No optimization backup exists yet (apply optimizations first)."
        return
    fi
    # shellcheck disable=SC1090
    source "$OPT_BACKUP"
    local iface="${IFACE:-$(detect_default_iface)}"
    printf "  ${GRAY}%-28s %-26s %s${NC}\n" "SETTING" "ORIGINAL (BACKUP)" "LIVE CURRENT"
    local fmt="  ${BWHITE}%-28s${NC} ${GRAY}%-26s${NC} ${WHITE}%s${NC}\n"
    printf "$fmt" "mtu (${iface})" "${ORIG_MTU:-?}" "$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || echo '?')"
    printf "$fmt" "qdisc (${iface})" "${ORIG_QDISC:-?}" "$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1 {print $2}' || echo '?')"
    printf "$fmt" "txqueuelen (${iface})" "${ORIG_TXQLEN:-?}" "$(cat "/sys/class/net/${iface}/tx_queue_len" 2>/dev/null || echo '?')"
    printf "$fmt" "tcp_congestion_control" "${ORIG_CC:-?}" "$(read_sysctl_norm net.ipv4.tcp_congestion_control)"
    printf "$fmt" "default_qdisc" "${ORIG_DEFAULT_QDISC:-?}" "$(read_sysctl_norm net.core.default_qdisc)"
    printf "$fmt" "tcp_timestamps" "${ORIG_TCP_TIMESTAMPS:-?}" "$(read_sysctl_norm net.ipv4.tcp_timestamps)"
    printf "$fmt" "rmem_max / wmem_max" "${ORIG_RMEM_MAX:-?} / ${ORIG_WMEM_MAX:-?}" "$(read_sysctl_norm net.core.rmem_max) / $(read_sysctl_norm net.core.wmem_max)"
    printf "$fmt" "tcp_rmem" "${ORIG_TCP_RMEM:-?}" "$(read_sysctl_norm net.ipv4.tcp_rmem)"
    printf "$fmt" "tcp_wmem" "${ORIG_TCP_WMEM:-?}" "$(read_sysctl_norm net.ipv4.tcp_wmem)"
    printf "$fmt" "tcp_slow_start_after_idle" "${ORIG_SLOW_START_IDLE:-?}" "$(read_sysctl_norm net.ipv4.tcp_slow_start_after_idle)"
    printf "$fmt" "tcp_mtu_probing" "${ORIG_MTU_PROBING:-?}" "$(read_sysctl_norm net.ipv4.tcp_mtu_probing)"
    printf "$fmt" "tcp_notsent_lowat" "${ORIG_NOTSENT_LOWAT:-?}" "$(read_sysctl_norm net.ipv4.tcp_notsent_lowat)"
    printf "$fmt" "tcp_fastopen / sack" "${ORIG_FASTOPEN:-?} / ${ORIG_SACK:-?}" "$(read_sysctl_norm net.ipv4.tcp_fastopen) / $(read_sysctl_norm net.ipv4.tcp_sack)"
    printf "$fmt" "somaxconn / backlog" "${ORIG_SOMAXCONN:-?} / ${ORIG_BACKLOG:-?}" "$(read_sysctl_norm net.core.somaxconn) / $(read_sysctl_norm net.core.netdev_max_backlog)"
    printf "$fmt" "tcp_fin_timeout / tw_reuse" "${ORIG_FIN_TIMEOUT:-?} / ${ORIG_TW_REUSE:-?}" "$(read_sysctl_norm net.ipv4.tcp_fin_timeout) / $(read_sysctl_norm net.ipv4.tcp_tw_reuse)"
    printf "$fmt" "ip_local_port_range" "${ORIG_PORT_RANGE:-?}" "$(read_sysctl_norm net.ipv4.ip_local_port_range)"
    printf "$fmt" "fs.file-max" "${ORIG_FILE_MAX:-?}" "$(read_sysctl_norm fs.file-max)"
    [[ -n "${ORIG_CT_MAX:-}" ]] && printf "$fmt" "nf_conntrack_max" "${ORIG_CT_MAX}" "$(read_sysctl_norm net.netfilter.nf_conntrack_max)"
}

optimize_menu() {
    while true; do
        local iface cur_mtu cur_qdisc cur_cc cur_rmem bak_note
        iface=$(detect_default_iface)
        cur_mtu=$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || echo "?")
        cur_qdisc=$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1 {print $2}' || echo "?")
        cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "?")
        cur_rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "?")
        if [[ -f "$OPT_BACKUP" ]]; then
            bak_note="${BWHITE}Saved${NC} ${GRAY}($(awk -F= '/^BACKUP_TIME=/{gsub(/\x27/,"",$2); print $2}' "$OPT_BACKUP"))${NC}"
        else
            bak_note="${GRAY}None yet (auto-created on Apply)${NC}"
        fi

        print_logo
        rule
        title "  Kernel & Network Optimizations"
        echo -e "  ${GRAY}NIC:${NC} ${BWHITE}${iface:-?}${NC}  ${GRAY}| MTU:${NC} ${WHITE}${cur_mtu}${NC}  ${GRAY}| Qdisc:${NC} ${WHITE}${cur_qdisc}${NC}  ${GRAY}| CC:${NC} ${WHITE}${cur_cc}${NC}  ${GRAY}| rmem_max:${NC} ${WHITE}${cur_rmem}${NC}"
        echo -e "  ${GRAY}Backup:${NC} ${bak_note}"
        rule
        echo ""
        menu_item 1 "Apply Full Optimizations" "backup all values, then apply BBR + FQ + 64M buffers + MTU + limits"
        menu_item 2 "Restore Original" "revert every sysctl, qdisc, txq, MTU & limits to pre-opt backup"
        menu_item 3 "Compare Backup vs Live" "side-by-side table of original vs current values"
        menu_item 0 "Back" ""
        echo ""
        ask "$(echo -e "${BWHITE}Select an option${NC}: ")" ch
        case "$ch" in
            1)
                ask "$(echo -e "${BWHITE}Is this the Domestic server (will also set MTU 1500)?${NC} ${GRAY}[y/N]${NC}: ")" dom_a
                [[ "$dom_a" =~ ^[Yy]$ ]] && apply_network_optimizations "yes" || apply_network_optimizations "no"
                pause
                ;;
            2)
                restore_network_optimizations
                pause
                ;;
            3)
                show_opt_comparison
                pause
                ;;
            0|"") return ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Helpers for Tunnel Allocation
# ------------------------------------------------------------------------------
next_tunnel_name() {
    local raw="${1:-tunnel}" base i=1
    if [[ "$raw" =~ ^(.*)-([0-9]+)$ ]]; then
        base="${BASH_REMATCH[1]}"
        i="${BASH_REMATCH[2]}"
    else
        base="$raw"
    fi
    while [[ -e "${TUNNELS_DIR}/${base}-${i}.toml" || -e "${TUNNELS_DIR}/${base}-${i}.meta" ]]; do
        i=$((i + 1))
    done
    echo "${base}-${i}"
}

detect_public_ip() {
    local ip
    ip=$(curl -s4 --max-time 3 https://api.ipify.org 2>/dev/null || true)
    if [[ -z "$ip" ]]; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')
    fi
    echo "$ip"
}

generate_token() {
    openssl rand -hex 16 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(16))"
}

# ------------------------------------------------------------------------------
# 1. Setup Domestic (Supports Unlimited Foreign Tunnels!)
# ------------------------------------------------------------------------------
setup_domestic() {
    print_logo
    rule
    title "  Setup Domestic (Listener / Iran Side)"
    echo -e "  ${GRAY}Each Foreign server gets its own named tunnel, control port, and sync address.${NC}"
    echo ""

    install_rathole_binary || { pause; return; }
    ensure_dirs
    write_sync_helper
    write_systemd_units

    local def_name name
    def_name=$(next_tunnel_name "kharej")
    while true; do
        ask "$(echo -e "${BWHITE}Tunnel Name${NC} ${GRAY}[${def_name}]${NC}: ")" name
        name="${name:-$def_name}"
        if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            err "Use only letters, numbers, '-' or '_'."
            continue
        fi
        if [[ -e "${TUNNELS_DIR}/${name}.toml" ]]; then
            err "Tunnel '${name}' already exists. Choose another name."
            continue
        fi
        break
    done

    local def_ip dom_ip
    def_ip=$(detect_public_ip)
    ask "$(echo -e "${BWHITE}Domestic IP or Domain (what Foreign dials)${NC} ${GRAY}[${def_ip}]${NC}: ")" dom_ip
    dom_ip="${dom_ip:-$def_ip}"
    if [[ -z "$dom_ip" ]]; then
        err "Domestic IP/domain is required."
        pause; return
    fi

    local def_ctrl ctrl_input ctrl_bind ctrl_port
    def_ctrl=$(python3 "$SYNC_HELPER" alloc-ctrl 23301)
    while true; do
        ask "$(echo -e "${BWHITE}Control Port (or IP:PORT)${NC} ${GRAY}[${def_ctrl}]${NC}: ")" ctrl_input
        ctrl_input="${ctrl_input:-$def_ctrl}"
        if [[ "$ctrl_input" == *:* ]]; then
            ctrl_bind="$ctrl_input"
            ctrl_port="${ctrl_input##*:}"
        else
            ctrl_bind="0.0.0.0:${ctrl_input}"
            ctrl_port="$ctrl_input"
        fi
        if ! [[ "$ctrl_port" =~ ^[0-9]+$ ]] || (( ctrl_port < 1 || ctrl_port > 65535 )); then
            err "Invalid control port: $ctrl_port"
            continue
        fi
        local chk_err
        if ! chk_err=$(python3 "$SYNC_HELPER" check-ctrl "$ctrl_bind" 2>&1); then
            err "Control address ${ctrl_bind} conflict: ${chk_err}"
            def_ctrl=$(python3 "$SYNC_HELPER" alloc-ctrl "$((ctrl_port + 1))")
            warn "Next available control port: ${def_ctrl}"
            continue
        fi
        break
    done

    local sync_ep sync_addr sync_port
    sync_ep=$(python3 "$SYNC_HELPER" alloc-sync)
    sync_addr="${sync_ep%:*}"
    sync_port="${sync_ep##*:}"
    info "Auto-assigned isolated loopback sync endpoint: ${BWHITE}${sync_addr}:${sync_port}${NC}"

    local use_udp="1"
    ask "$(echo -e "${BWHITE}Carry UDP as well as TCP?${NC} ${GRAY}[Y/n]${NC}: ")" udp_ans
    [[ "$udp_ans" =~ ^[Nn]$ ]] && use_udp="0"

    echo -e "  ${GRAY}Formats: 3053 · 4030=3053 · 4030=127.0.0.1:3053 · 3000-3005 · 85.1.2.3:443=2053${NC}"
    local port_spec mjson
    while true; do
        ask "$(echo -e "${BWHITE}Forwarded Ports${NC}: ")" port_spec
        if [[ -z "$port_spec" ]]; then
            err "Enter at least one port."
            continue
        fi
        if ! mjson=$(python3 "$SYNC_HELPER" parse-ports "$port_spec" "$use_udp"); then
            warn "Fix the port conflict or enter another port (tip: use listen=target like 4030=3053)."
            continue
        fi
        break
    done

    local def_tok token
    def_tok=$(generate_token)
    ask "$(echo -e "${BWHITE}Security Token${NC} ${GRAY}[Enter = generated]${NC}: ")" token
    token="${token:-$def_tok}"

    local gen_keys priv_key pub_key
    gen_keys=$("$BIN_PATH" --genkey)
    priv_key=$(echo "$gen_keys" | awk '/Private Key:/{getline; gsub(/^[ \t]+|[ \t]+$/,""); print}')
    pub_key=$(echo "$gen_keys" | awk '/Public Key:/{getline; gsub(/^[ \t]+|[ \t]+$/,""); print}')

    cat > "${TUNNELS_DIR}/${name}.meta" <<EOF
ROLE=domestic
NAME=${name}
DOM_IP=${dom_ip}
CTRL_BIND=${ctrl_bind}
CTRL_PORT=${ctrl_port}
TOKEN=${token}
PRIV_KEY=${priv_key}
PUB_KEY=${pub_key}
SYNC_ADDR=${sync_addr}
SYNC_PORT=${sync_port}
DEFAULT_UDP=${use_udp}
EOF

    python3 "$SYNC_HELPER" write-dom "$name" create "$mjson"
    systemctl enable --now "rathole-server@${name}.service" >/dev/null 2>&1
    systemctl restart "rathole-server@${name}.service"
    systemctl enable --now "${SYNC_DOM_SVC}.service" >/dev/null 2>&1

    if [[ ! -f "/etc/systemd/system/${NET_OPT_SVC}.service" ]]; then
        read -rp "$(echo -e "${BWHITE}Apply kernel optimizations (BBR + FQ + MTU 1500)?${NC} ${GRAY}[Y/n]${NC}: ")" opt_ans
        [[ ! "$opt_ans" =~ ^[Nn]$ ]] && apply_network_optimizations "yes"
    fi

    local setup_link
    setup_link=$(python3 "$SYNC_HELPER" make-link "$name")

    echo ""
    rule
    ok "Domestic tunnel '${name}' is UP!"
    echo -e "  ${GRAY}After Foreign joins once, you ONLY edit ports here on Domestic — Foreign syncs automatically.${NC}"
    echo ""
    echo -e "  ${BWHITE}Setup Link (paste in Setup Foreign on your Foreign server):${NC}"
    echo -e "  ${RED}${setup_link}${NC}"
    echo ""
    echo -e "  ${BWHITE}Or if rathole is installed on Foreign, run:${NC}"
    echo -e "  ${WHITE}sudo rathole --apply '${setup_link}'${NC}"
    echo ""
    pause
}

# ------------------------------------------------------------------------------
# 2. Setup Foreign (Via Setup Link or Manual)
# ------------------------------------------------------------------------------
apply_foreign_link() {
    local raw_link="$1" custom_name="${2:-}"
    install_rathole_binary || return 1
    ensure_dirs
    write_sync_helper
    write_systemd_units

    local decoded
    if ! decoded=$(python3 "$SYNC_HELPER" decode-link "$raw_link"); then
        err "Invalid Setup Link."
        return 1
    fi

    local parsed
    parsed=$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
print(d.get("name","kharej-1"))
print(d["dom_ip"])
print(d["ctrl_port"])
print(d["pub_key"])
print(d["token"])
print(json.dumps(d.get("services", [])))
' "$decoded")

    local link_name dom_ip ctrl_port pub_key token svcs_json
    {
        read -r link_name
        read -r dom_ip
        read -r ctrl_port
        read -r pub_key
        read -r token
        read -r svcs_json
    } <<< "$parsed"

    local name="$custom_name"
    if [[ -z "$name" ]]; then
        if [[ -e "${TUNNELS_DIR}/${link_name}.toml" ]]; then
            name=$(next_tunnel_name "$link_name")
        else
            name="$link_name"
        fi
    fi

    if [[ -e "${TUNNELS_DIR}/${name}.toml" ]]; then
        err "Tunnel '${name}' already exists on this server."
        return 1
    fi

    # Check duplicate token on same Foreign server
    if grep -qsE "^TOKEN=${token}$" "${TUNNELS_DIR}"/*.meta 2>/dev/null; then
        err "A tunnel with this exact token already exists on this Foreign server."
        return 1
    fi

    local sync_ep sync_addr sync_port
    sync_ep=$(python3 "$SYNC_HELPER" alloc-sync)
    sync_addr="${sync_ep%:*}"
    sync_port="${sync_ep##*:}"

    cat > "${TUNNELS_DIR}/${name}.meta" <<EOF
ROLE=foreign
NAME=${name}
DOM_IP=${dom_ip}
CTRL_PORT=${ctrl_port}
TOKEN=${token}
PUB_KEY=${pub_key}
SYNC_ADDR=${sync_addr}
SYNC_PORT=${sync_port}
EOF

    python3 "$SYNC_HELPER" write-foreign "$name" "$svcs_json"
    systemctl enable --now "rathole-sync-client@${name}.service" >/dev/null 2>&1
    systemctl restart "rathole-sync-client@${name}.service"
    systemctl enable --now "rathole-client@${name}.service" >/dev/null 2>&1
    systemctl restart "rathole-client@${name}.service"

    ok "Foreign tunnel '${name}' connected to ${dom_ip}:${ctrl_port} (auto-sync listening on ${sync_addr}:${sync_port})!"
}

setup_foreign() {
    print_logo
    rule
    title "  Setup Foreign (Kharej Side)"
    echo ""
    menu_item 1 "Setup Link" "paste the rh://... link from Domestic (recommended)"
    menu_item 2 "Manual Setup" "enter Domestic IP, port, key, token manually"
    menu_item 0 "Back" ""
    echo ""
    read -rp "$(echo -e "${BWHITE}Select an option${NC}: ")" mode

    case "$mode" in
        1)
            echo ""
            read -rp "$(echo -e "${BWHITE}Paste Setup Link (rh://...)${NC}: ")" link_in
            [[ -z "$link_in" ]] && return
            local def_name=""
            if dec=$(python3 "$SYNC_HELPER" decode-link "$link_in" 2>/dev/null); then
                def_name=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("name","kharej-1"))' "$dec")
                [[ -e "${TUNNELS_DIR}/${def_name}.toml" ]] && def_name=$(next_tunnel_name "$def_name")
            fi
            read -rp "$(echo -e "${BWHITE}Tunnel Name${NC} ${GRAY}[${def_name}]${NC}: ")" chosen_name
            chosen_name="${chosen_name:-$def_name}"
            if apply_foreign_link "$link_in" "$chosen_name"; then
                if [[ ! -f "/etc/systemd/system/${NET_OPT_SVC}.service" ]]; then
                    read -rp "$(echo -e "${BWHITE}Apply kernel optimizations (BBR + FQ)?${NC} ${GRAY}[Y/n]${NC}: ")" opt_ans
                    [[ ! "$opt_ans" =~ ^[Nn]$ ]] && apply_network_optimizations "no"
                fi
            fi
            pause
            ;;
        2)
            install_rathole_binary || { pause; return; }
            ensure_dirs
            write_sync_helper
            write_systemd_units
            local def_name name dom_ip ctrl_port pub_key token port_spec use_udp="1" mjson svcs_json
            def_name=$(next_tunnel_name "kharej")
            read -rp "$(echo -e "${BWHITE}Tunnel Name${NC} ${GRAY}[${def_name}]${NC}: ")" name
            name="${name:-$def_name}"
            [[ -e "${TUNNELS_DIR}/${name}.toml" ]] && { err "Already exists."; pause; return; }
            read -rp "$(echo -e "${BWHITE}Domestic IP or Domain${NC}: ")" dom_ip
            read -rp "$(echo -e "${BWHITE}Domestic Control Port${NC} ${GRAY}[23301]${NC}: ")" ctrl_port
            ctrl_port="${ctrl_port:-23301}"
            read -rp "$(echo -e "${BWHITE}Noise Public Key${NC}: ")" pub_key
            read -rp "$(echo -e "${BWHITE}Auth Token${NC}: ")" token
            read -rp "$(echo -e "${BWHITE}Initial Ports${NC} ${GRAY}[3053]${NC}: ")" port_spec
            port_spec="${port_spec:-3053}"
            read -rp "$(echo -e "${BWHITE}Carry UDP as well?${NC} ${GRAY}[Y/n]${NC}: ")" u_ans
            [[ "$u_ans" =~ ^[Nn]$ ]] && use_udp="0"

            mjson=$(python3 "$SYNC_HELPER" parse-ports "$port_spec" "$use_udp" "$name" "nobind") || { pause; return; }
            svcs_json=$(python3 "$SYNC_HELPER" maps-to-svcs "$mjson")

            local sync_ep sync_addr sync_port
            sync_ep=$(python3 "$SYNC_HELPER" alloc-sync)
            sync_addr="${sync_ep%:*}"
            sync_port="${sync_ep##*:}"

            cat > "${TUNNELS_DIR}/${name}.meta" <<EOF
ROLE=foreign
NAME=${name}
DOM_IP=${dom_ip}
CTRL_PORT=${ctrl_port}
TOKEN=${token}
PUB_KEY=${pub_key}
SYNC_ADDR=${sync_addr}
SYNC_PORT=${sync_port}
EOF
            python3 "$SYNC_HELPER" write-foreign "$name" "$svcs_json"
            systemctl enable --now "rathole-sync-client@${name}.service" >/dev/null 2>&1
            systemctl restart "rathole-sync-client@${name}.service"
            systemctl enable --now "rathole-client@${name}.service" >/dev/null 2>&1
            systemctl restart "rathole-client@${name}.service"
            ok "Foreign tunnel '${name}' started!"
            pause
            ;;
        0|"") return ;;
    esac
}

# ------------------------------------------------------------------------------
# 3. Manage Menu & Per-Tunnel Actions (Single-Side Domestic Port Control!)
# ------------------------------------------------------------------------------
push_and_report() {
    local name="$1"
    info "Pushing updated port list to Foreign over encrypted Noise tunnel..."
    local res
    if res=$(python3 "$SYNC_HELPER" push "$name" 10 2>&1); then
        ok "Foreign auto-synced: ${res}"
    else
        warn "Foreign is currently unreachable (${res})."
        warn "Domestic is updated; ${SYNC_DOM_SVC} will auto-sync Foreign automatically as soon as it reconnects!"
    fi
}

manage_single_tunnel() {
    local name="$1"
    while true; do
        if [[ ! -f "${TUNNELS_DIR}/${name}.meta" ]]; then
            return
        fi
        local role state ctrl sync_ep ports
        local info_line
        info_line=$(python3 -c '
import json, subprocess, sys
rows = json.loads(subprocess.check_output(["python3", sys.argv[1], "status-json"], text=True))
for r in rows:
    if r["name"] == sys.argv[2]:
        print(r["role"]); print(r["state"]); print(r["ctrl"]); print(r["sync_ep"]); print(r["sync_state"]); print(r["ports"])
        break
' "$SYNC_HELPER" "$name")
        {
            read -r role
            read -r state
            read -r ctrl
            read -r sync_ep
            read -r sync_state
            read -r ports
        } <<< "$info_line"

        print_logo
        rule
        title "  Tunnel: ${name} (${role})"
        echo -e "  ${GRAY}State:${NC} ${BWHITE}${state}${NC}  ${GRAY}| Control:${NC} ${WHITE}${ctrl}${NC}  ${GRAY}| Sync:${NC} ${WHITE}${sync_ep} (${sync_state})${NC}"
        echo -e "  ${GRAY}Ports:${NC} ${BWHITE}${ports}${NC}"
        rule
        echo ""

        if [[ "$role" == "domestic" ]]; then
            menu_item 1 "Add Port Forwarding" "add ports (auto-syncs to Foreign!)"
            menu_item 2 "Delete Port Forwarding" "remove ports (auto-syncs to Foreign!)"
            menu_item 3 "Replace All Ports" "enter a full new port list"
            menu_item 4 "Show Setup Link" "display rh:// link for Foreign"
            menu_item 5 "Force Sync Now" "push current ports to Foreign"
            menu_item 6 "Start / Stop / Restart" "control systemd unit"
            menu_item 7 "Live Log" "stream journalctl (Ctrl+C to stop)"
            menu_item 8 "Delete Tunnel" "remove '${name}' permanently"
            menu_item 0 "Back" ""
            echo ""
            ask "$(echo -e "${BWHITE}Select an option${NC}: ")" ch
            case "$ch" in
                1)
                    echo -e "  ${GRAY}Formats: 4030 · 4030=3053 · 4030=127.0.0.1:3053 · 4000-4005=3000-3005${NC}"
                    read -rp "$(echo -e "${BWHITE}Ports to ADD${NC}: ")" spec
                    [[ -z "$spec" ]] && continue
                    local def_udp
                    def_udp=$(awk -F= '/^DEFAULT_UDP=/{print $2}' "${TUNNELS_DIR}/${name}.meta")
                    local u_flag="${def_udp:-1}"
                    read -rp "$(echo -e "${BWHITE}Carry UDP too?${NC} ${GRAY}[Y/n]${NC}: ")" ua
                    [[ "$ua" =~ ^[Nn]$ ]] && u_flag="0"
                    [[ "$ua" =~ ^[Yy]$ ]] && u_flag="1"
                    if mjson=$(python3 "$SYNC_HELPER" parse-ports "$spec" "$u_flag" "$name"); then
                        python3 "$SYNC_HELPER" write-dom "$name" add "$mjson"
                        systemctl restart "rathole-server@${name}.service"
                        ok "Updated Domestic tunnel '${name}'."
                        push_and_report "$name"
                    fi
                    pause
                    ;;
                2)
                    read -rp "$(echo -e "${BWHITE}Domestic ports to DELETE (e.g. 4030 or 4030,4031-4035)${NC}: ")" spec
                    [[ -z "$spec" ]] && continue
                    python3 "$SYNC_HELPER" del-dom-ports "$name" "$spec"
                    systemctl restart "rathole-server@${name}.service"
                    ok "Removed ports from Domestic tunnel '${name}'."
                    push_and_report "$name"
                    pause
                    ;;
                3)
                    echo -e "  ${GRAY}Enter the FULL new port list for '${name}':${NC}"
                    read -rp "$(echo -e "${BWHITE}New Port List${NC}: ")" spec
                    [[ -z "$spec" ]] && continue
                    local u_flag="1"
                    read -rp "$(echo -e "${BWHITE}Carry UDP too?${NC} ${GRAY}[Y/n]${NC}: ")" ua
                    [[ "$ua" =~ ^[Nn]$ ]] && u_flag="0"
                    if mjson=$(python3 "$SYNC_HELPER" parse-ports "$spec" "$u_flag" "$name"); then
                        python3 "$SYNC_HELPER" write-dom "$name" replace "$mjson"
                        systemctl restart "rathole-server@${name}.service"
                        ok "Replaced ports on Domestic tunnel '${name}'."
                        push_and_report "$name"
                    fi
                    pause
                    ;;
                4)
                    local lnk
                    lnk=$(python3 "$SYNC_HELPER" make-link "$name")
                    echo ""
                    echo -e "  ${BWHITE}Setup Link:${NC}"
                    echo -e "  ${RED}${lnk}${NC}"
                    echo ""
                    echo -e "  ${BWHITE}CLI Command on Foreign:${NC}"
                    echo -e "  ${WHITE}sudo rathole --apply '${lnk}'${NC}"
                    pause
                    ;;
                5)
                    push_and_report "$name"
                    pause
                    ;;
                6)
                    read -rp "$(echo -e "${BWHITE}Action [start / stop / restart]${NC}: ")" act
                    case "$act" in
                        start|stop|restart) systemctl "$act" "rathole-server@${name}.service"; ok "Done." ;;
                        *) warn "Cancelled." ;;
                    esac
                    pause
                    ;;
                7)
                    journalctl -u "rathole-server@${name}.service" -n 50 -f || true
                    ;;
                8)
                    read -rp "$(echo -e "${BRED}Type '${name}' to confirm deletion${NC}: ")" conf
                    if [[ "$conf" == "$name" ]]; then
                        systemctl stop "rathole-server@${name}.service" 2>/dev/null || true
                        systemctl disable "rathole-server@${name}.service" 2>/dev/null || true
                        rm -f "${TUNNELS_DIR}/${name}.toml" "${TUNNELS_DIR}/${name}.meta"
                        ok "Deleted tunnel '${name}'."
                        pause
                        return
                    fi
                    ;;
                0|"") return ;;
            esac
        else
            menu_item 1 "Sync Status & Test" "check local sync listener"
            menu_item 2 "Start / Stop / Restart" "control systemd unit"
            menu_item 3 "Live Log" "stream journalctl (Ctrl+C to stop)"
            menu_item 4 "Delete Tunnel" "remove '${name}' permanently"
            menu_item 0 "Back" ""
            echo ""
            ask "$(echo -e "${BWHITE}Select an option${NC}: ")" ch
            case "$ch" in
                1)
                    systemctl --no-pager -l status "rathole-sync-client@${name}.service" "rathole-client@${name}.service" || true
                    pause
                    ;;
                2)
                    read -rp "$(echo -e "${BWHITE}Action [start / stop / restart]${NC}: ")" act
                    case "$act" in
                        start|stop|restart) systemctl "$act" "rathole-client@${name}.service" "rathole-sync-client@${name}.service"; ok "Done." ;;
                        *) warn "Cancelled." ;;
                    esac
                    pause
                    ;;
                3)
                    journalctl -u "rathole-client@${name}.service" -n 50 -f || true
                    ;;
                4)
                    read -rp "$(echo -e "${BRED}Type '${name}' to confirm deletion${NC}: ")" conf
                    if [[ "$conf" == "$name" ]]; then
                        systemctl stop "rathole-client@${name}.service" "rathole-sync-client@${name}.service" 2>/dev/null || true
                        systemctl disable "rathole-client@${name}.service" "rathole-sync-client@${name}.service" 2>/dev/null || true
                        rm -f "${TUNNELS_DIR}/${name}.toml" "${TUNNELS_DIR}/${name}.meta"
                        ok "Deleted tunnel '${name}'."
                        pause
                        return
                    fi
                    ;;
                0|"") return ;;
            esac
        fi
    done
}

show_status_table() {
    print_logo
    rule
    title "  Tunnel Status"
    echo ""
    python3 "$SYNC_HELPER" status-table
    echo ""
    pause
}

backup_restore_menu() {
    mkdir -p "$BACKUP_DIR"
    while true; do
        print_logo
        rule
        title "  Tunnel Backup & Restore"
        echo -e "  ${GRAY}Directory:${NC} ${WHITE}${BACKUP_DIR}${NC}"
        rule
        echo ""
        menu_item 1 "Create Backup" "export all tunnel configs & opt backup as .tar.gz"
        menu_item 2 "Restore Backup" "restore tunnels from a .tar.gz archive & restart services"
        menu_item 3 "List Backups" "show saved backup files"
        menu_item 0 "Back" ""
        echo ""
        ask "$(echo -e "${BWHITE}Select an option${NC}: ")" ch
        case "$ch" in
            1)
                local ts out_file
                ts=$(date +"%Y%m%d-%H%M%S")
                out_file="${BACKUP_DIR}/rathole-backup-${ts}.tar.gz"
                tar -czf "$out_file" -C /etc rathole
                ok "Created tunnel backup -> ${out_file}"
                pause
                ;;
            2)
                echo ""
                ls -1 "${BACKUP_DIR}"/*.tar.gz 2>/dev/null | sed 's/^/  /' || warn "No backups in ${BACKUP_DIR}."
                echo ""
                ask "$(echo -e "${BWHITE}Enter backup .tar.gz path${NC}: ")" bpath
                if [[ -z "$bpath" || ! -f "$bpath" ]]; then
                    err "File not found."
                    pause
                    continue
                fi
                ask "$(echo -e "${BRED}Overwrite current /etc/rathole configs?${NC} ${GRAY}[y/N]${NC}: ")" yn
                if [[ "$yn" =~ ^[Yy]$ ]]; then
                    tar -xzf "$bpath" -C /etc
                    install_rathole_binary || true
                    write_sync_helper
                    write_systemd_units
                    for f in "${TUNNELS_DIR}"/*.meta; do
                        [[ -e "$f" ]] || continue
                        local n role
                        n=$(basename "$f" .meta)
                        role=$(awk -F= '/^ROLE=/{print $2}' "$f")
                        if [[ "$role" == "domestic" ]]; then
                            systemctl enable --now "rathole-server@${n}.service" "${SYNC_DOM_SVC}.service" >/dev/null 2>&1 || true
                            systemctl restart "rathole-server@${n}.service" || true
                        else
                            systemctl enable --now "rathole-sync-client@${n}.service" "rathole-client@${n}.service" >/dev/null 2>&1 || true
                            systemctl restart "rathole-sync-client@${n}.service" "rathole-client@${n}.service" || true
                        fi
                    done
                    ok "Restored tunnels and restarted services."
                fi
                pause
                ;;
            3)
                echo ""
                ls -lh "${BACKUP_DIR}"/*.tar.gz 2>/dev/null | sed 's/^/  /' || warn "No backups yet."
                pause
                ;;
            0|"") return ;;
        esac
    done
}

manage_menu() {
    ensure_dirs
    write_sync_helper
    while true; do
        print_logo
        rule
        title "  Manage"
        echo ""
        menu_item 1 "Manage Tunnels" "add/delete ports, setup link, logs, delete"
        menu_item 2 "Set Up From A Link" "paste Domestic's rh:// link on Foreign"
        menu_item 3 "Status" "live table of all tunnels"
        menu_item 4 "Restart All" "restart every Rathole tunnel"
        menu_item 5 "Backup & Restore" "export or restore tunnel configs (.tar.gz)"
        menu_item 6 "File Locations" "configs, systemd units, helpers"
        menu_item 0 "Back" ""
        echo ""
        ask "$(echo -e "${BWHITE}Select an option${NC}: ")" ch
        case "$ch" in
            1)
                local names=()
                for f in "${TUNNELS_DIR}"/*.meta; do
                    [[ -e "$f" ]] || continue
                    names+=("$(basename "$f" .meta)")
                done
                if [[ ${#names[@]} -eq 0 ]]; then
                    warn "No tunnels configured yet."
                    pause
                    continue
                fi
                print_logo
                rule
                title "  Select A Tunnel"
                echo ""
                local i=1
                for n in "${names[@]}"; do
                    local role
                    role=$(awk -F= '/^ROLE=/{print $2}' "${TUNNELS_DIR}/${n}.meta")
                    menu_item "$i" "$n" "role: ${role}"
                    i=$((i + 1))
                done
                menu_item 0 "Back" ""
                echo ""
                read -rp "$(echo -e "${BWHITE}Select tunnel [0-$((i-1))]${NC}: ")" pick
                if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#names[@]} )); then
                    manage_single_tunnel "${names[$((pick-1))]}"
                fi
                ;;
            2)
                echo ""
                read -rp "$(echo -e "${BWHITE}Paste Setup Link (rh://...)${NC}: ")" link_in
                [[ -n "$link_in" ]] && apply_foreign_link "$link_in"
                pause
                ;;
            3) show_status_table ;;
            4)
                local cnt=0
                for f in "${TUNNELS_DIR}"/*.meta; do
                    [[ -e "$f" ]] || continue
                    local n role
                    n=$(basename "$f" .meta)
                    role=$(awk -F= '/^ROLE=/{print $2}' "$f")
                    if [[ "$role" == "domestic" ]]; then
                        systemctl restart "rathole-server@${n}.service"
                    else
                        systemctl restart "rathole-sync-client@${n}.service" "rathole-client@${n}.service"
                    fi
                    cnt=$((cnt + 1))
                done
                ok "Restarted ${cnt} tunnel(s)."
                pause
                ;;
            5) backup_restore_menu ;;
            6)
                print_logo
                rule
                title "  File Locations"
                echo ""
                echo -e "  ${BWHITE}Binary:${NC}         ${WHITE}${BIN_PATH}${NC}"
                echo -e "  ${BWHITE}Manager CLI:${NC}    ${WHITE}${MGR_INSTALL_PATH}${NC}"
                echo -e "  ${BWHITE}Sync Helper:${NC}    ${WHITE}${SYNC_HELPER}${NC}"
                echo -e "  ${BWHITE}Tunnel Configs:${NC} ${WHITE}${TUNNELS_DIR}/*.toml${NC}"
                echo -e "  ${BWHITE}Opt Backup:${NC}     ${WHITE}${OPT_BACKUP}${NC}"
                echo -e "  ${BWHITE}Tunnel Backups:${NC} ${WHITE}${BACKUP_DIR}/*.tar.gz${NC}"
                echo -e "  ${BWHITE}Systemd Units:${NC}  ${WHITE}/etc/systemd/system/rathole-*.service${NC}"
                echo -e "  ${BWHITE}Net Opt Sysctl:${NC} ${WHITE}${SYSCTL_FILE}${NC}"
                echo -e "  ${BWHITE}File Limits:${NC}    ${WHITE}${LIMITS_FILE}${NC}"
                pause
                ;;
            0|"") return ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 6. Full Self-Uninstall (Multi-Tunnel + Legacy v1 Clean Removal)
# ------------------------------------------------------------------------------
do_uninstall() {
    print_logo
    rule
    title "  Uninstall Everything"
    echo ""
    warn "This will stop and delete ALL Rathole tunnels, systemd services, configs, binary, optimizations, and rathole-mgr itself."
    read -rp "$(echo -e "${BRED}Type 'yes' to confirm full uninstall${NC}: ")" confirm
    if [[ "$confirm" != "yes" ]]; then
        info "Cancelled."
        pause
        return
    fi

    # Stop/disable all template instances
    for f in "${TUNNELS_DIR}"/*.meta; do
        [[ -e "$f" ]] || continue
        local n
        n=$(basename "$f" .meta)
        for tpl in rathole-server rathole-client rathole-sync-client; do
            systemctl stop "${tpl}@${n}.service" 2>/dev/null || true
            systemctl disable "${tpl}@${n}.service" 2>/dev/null || true
        done
    done

    # Restore original network settings if backup exists before wiping config dir
    if [[ -f "$OPT_BACKUP" ]]; then
        restore_network_optimizations "quiet" || true
    fi

    # Stop/disable global & legacy services
    for svc in "$SYNC_DOM_SVC" "$REAP_SVC" "$NET_OPT_SVC" "rathole-server" "rathole-client"; do
        systemctl stop "${svc}.service" 2>/dev/null || true
        systemctl disable "${svc}.service" 2>/dev/null || true
        rm -f "/etc/systemd/system/${svc}.service"
    done
    rm -f /etc/systemd/system/rathole-server@.service \
          /etc/systemd/system/rathole-client@.service \
          /etc/systemd/system/rathole-sync-client@.service
    systemctl daemon-reload

    rm -rf "$CFG_DIR"
    rm -f "$BIN_PATH" "$SYNC_HELPER" "$NET_OPT_SCRIPT" "$SYSCTL_FILE" "$LIMITS_FILE" "$LEGACY_MGR_PATH"
    sysctl --system >/dev/null 2>&1 || true

    local self_real
    self_real=$(readlink -f "$0" 2>/dev/null || echo "$0")
    rm -f "$MGR_INSTALL_PATH"
    if [[ "$self_real" != "$MGR_INSTALL_PATH" && -f "$self_real" ]]; then
        read -rp "$(echo -e "${BWHITE}Also delete current script file (${self_real})?${NC} ${GRAY}[y/N]${NC}: ")" del_self
        [[ "$del_self" =~ ^[Yy]$ ]] && rm -f "$self_real"
    fi

    ok "All Rathole tunnels, services, and files have been completely uninstalled."
    exit 0
}

# ------------------------------------------------------------------------------
# 5. Update Script from GitHub (with gh-proxy.com Fallback & Rollback)
# ------------------------------------------------------------------------------
update_from_github() {
    print_logo
    rule
    title "  Update Rathole Manager"
    echo -e "  ${GRAY}Installed version:${NC} ${BWHITE}v${VERSION}${NC}  ${GRAY}| Repo:${NC} ${WHITE}${GITHUB_REPO}${NC}"
    rule
    echo ""
    menu_item 1 "Update Manager Script" "fetch latest version from GitHub (with gh-proxy fallback)"
    menu_item 2 "Reinstall Core Binary" "re-download Rathole ${RATHOLE_VERSION} engine binary"
    menu_item 0 "Back" ""
    echo ""
    ask "$(echo -e "${BWHITE}Select an option${NC}: ")" uch
    case "$uch" in
        1)
            local raw_url="https://raw.githubusercontent.com/${GITHUB_REPO}/main/rathole-mgr.sh"
            local candidates=(
                "$raw_url"
                "https://gh-proxy.com/${raw_url}"
                "https://ghfast.top/${raw_url}"
                "https://mirror.ghproxy.com/${raw_url}"
                "https://ghproxy.net/${raw_url}"
                "https://wget.la/${raw_url}"
            )
            local tmp
            tmp=$(mktemp)
            local ok_dl=0
            for url in "${candidates[@]}"; do
                info "Checking: ${GRAY}${url}${NC}"
                if curl -fsSL --connect-timeout 7 --max-time 45 -o "$tmp" "$url" 2>/dev/null; then
                    if grep -q "Rathole Multi-Tunnel Manager" "$tmp" 2>/dev/null && bash -n "$tmp" 2>/dev/null; then
                        ok_dl=1
                        break
                    else
                        warn "Invalid script or syntax check failed from mirror, trying next..."
                    fi
                else
                    warn "Failed or timed out, trying next mirror..."
                fi
            done
            if [[ $ok_dl -eq 0 ]]; then
                rm -f "$tmp"
                err "Could not download a valid update from GitHub or mirrors."
                pause
                return 1
            fi

            local new_ver
            new_ver=$(awk -F'"' '/^VERSION=/{print $2; exit}' "$tmp")
            if [[ "$new_ver" == "$VERSION" ]] && cmp -s "$tmp" "$MGR_INSTALL_PATH"; then
                rm -f "$tmp"
                ok "Already on the latest version (v${VERSION})."
                pause
                return 0
            fi

            cp -f "$MGR_INSTALL_PATH" "${MGR_INSTALL_PATH}.bak" 2>/dev/null || true
            if install -m 0755 "$tmp" "$MGR_INSTALL_PATH" && bash -n "$MGR_INSTALL_PATH" 2>/dev/null; then
                rm -f "$tmp"
                ok "Updated rathole manager: v${VERSION} -> v${new_ver:-unknown}!"
                info "Restarting menu..."
                sleep 1
                exec "$MGR_INSTALL_PATH"
            else
                cp -f "${MGR_INSTALL_PATH}.bak" "$MGR_INSTALL_PATH" 2>/dev/null || true
                rm -f "$tmp"
                err "Update failed validation; rolled back to previous version."
                pause
            fi
            ;;
        2)
            install_rathole_binary "yes"
            pause
            ;;
        0|"") return ;;
    esac
}

# ------------------------------------------------------------------------------
# Main Entry & Menu
# ------------------------------------------------------------------------------
main() {
    require_root
    check_deps
    ensure_dirs
    self_install

    # Auto-enable dead-socket reaper on upgrades when tunnels already exist
    if compgen -G "${TUNNELS_DIR}/*.meta" >/dev/null && [[ ! -f "/etc/systemd/system/${REAP_SVC}.service" ]]; then
        write_sync_helper
        write_systemd_units
    fi

    # CLI support: rathole --apply 'rh://...'
    if [[ "${1:-}" == "--apply" && -n "${2:-}" ]]; then
        apply_foreign_link "$2" "${3:-}"
        exit $?
    fi

    while true; do
        local tun_count=0
        for f in "${TUNNELS_DIR}"/*.meta; do
            [[ -e "$f" ]] && tun_count=$((tun_count + 1))
        done

        print_logo
        echo -e "  ${GRAY}Active Configs: ${BWHITE}${tun_count} tunnel(s)${NC}  ${GRAY}| Run anytime: ${WHITE}sudo rathole${NC}"
        rule
        echo ""
        menu_item 1 "Setup Domestic" "listener server (multi-foreign supported)"
        menu_item 2 "Setup Foreign" "remote server abroad (multi-domestic supported)"
        menu_item 3 "Manage" "tunnels, add/delete ports, status, backup"
        menu_item 4 "Optimize" "BBR, FQ, buffers, MTU (backup & restore)"
        menu_item 5 "Update" "update script from GitHub or reinstall binary"
        menu_item 6 "Uninstall" "remove all tunnels, services, binary & self"
        menu_item 0 "Exit" ""
        echo ""
        ask "$(echo -e "${BWHITE}Select an option${NC}: ")" choice
        case "$choice" in
            1) setup_domestic ;;
            2) setup_foreign ;;
            3) manage_menu ;;
            4) optimize_menu ;;
            5) update_from_github ;;
            6) do_uninstall ;;
            0) echo -e "${WHITE}Goodbye!${NC}"; exit 0 ;;
            *) err "Invalid option."; sleep 1 ;;
        esac
    done
}

main "$@"
