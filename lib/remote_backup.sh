#!/bin/bash
# Runs ON THE SERVER (piped by backup.sh via `ssh ... bash -s`).
# Writes a consistent snapshot of the VPN stack as tar.gz to stdout. Does not stop or change any service.
# Proxies (proxy.sh) are found by their label, so nothing about them has to come from the computer.
set -Eeuo pipefail
umask 077
W="$(mktemp -d /root/.vr-backup.XXXXXX)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/x-ui" "$W/caddy" "$W/systemd" "$W/proxies"

command -v sqlite3 >/dev/null || { echo "sqlite3 is missing on the server (apt-get install sqlite3)" >&2; exit 1; }

# 3X-UI database: online backup API = consistent even while the panel writes (WAL mode)
sqlite3 /etc/x-ui/x-ui.db ".backup '$W/x-ui/x-ui.db'"
[ "$(sqlite3 "$W/x-ui/x-ui.db" 'PRAGMA integrity_check;')" = ok ] || { echo "x-ui.db integrity check failed" >&2; exit 1; }
if [ -s /root/x-ui-admin.txt ]; then cp -p /root/x-ui-admin.txt "$W/x-ui/x-ui-admin.txt"; fi

# Caddy: /etc/caddy as a whole (Caddyfile and any env files a custom setup keeps there), systemd drop-ins,
# certificates + ACME account, the decoy site
cp -p /etc/caddy/Caddyfile "$W/caddy/Caddyfile"
tar -C /etc -czf "$W/caddy/etc-caddy.tgz" caddy
if [ -d /etc/systemd/system/caddy.service.d ]; then tar -C /etc/systemd/system -czf "$W/systemd/caddy-dropins.tgz" caddy.service.d; fi
rc=0; tar -C /var/lib/caddy/.local/share --warning=no-file-changed -czf "$W/caddy/caddy-data.tgz" caddy || rc=$?
[ "$rc" -le 1 ] || { echo "tar of the Caddy data failed (exit $rc)" >&2; exit 1; }   # 1 = a file changed while read: fine
tar -C /var/www -czf "$W/decoy.tgz" decoy
# a Caddy build with a DNS module (certificates via DNS-01) has to be restored as that exact build
mods="$(caddy list-modules 2>/dev/null || true)"
if grep -q '^dns\.providers\.' <<<"$mods"; then CADDY_CUSTOM=yes; else CADDY_CUSTOM=no; fi

# Proxies (proxy.sh): every container labelled vps-reality.proxy, plus GOST of the first kit version (gost-server-*).
# Saved as they run: image and its digest, arguments (logins and secrets are inside), published ports, kind.
PROXIES=""
if command -v docker >/dev/null 2>&1; then
  for C in $( { docker ps -a --filter label=vps-reality.proxy --format '{{.Names}}'; docker ps -a --format '{{.Names}}' | grep -E '^gost-server' || true; } | sort -u ); do
    kind="$(docker inspect -f '{{index .Config.Labels "vps-reality.proxy"}}' "$C" 2>/dev/null || true)"
    case "$kind" in ''|'<no value>') kind=gost ;; esac
    digest="$(docker image inspect "$(docker inspect -f '{{.Image}}' "$C")" -f '{{index .RepoDigests 0}}' 2>/dev/null || true)"
    docker inspect "$C" | jq -c --arg kind "$kind" --arg digest "$digest" \
      '.[0] | {name: (.Name | ltrimstr("/")), kind: $kind, image: .Config.Image, digest: $digest, cmd: (.Config.Cmd // []), ports: (.HostConfig.PortBindings // {})}' \
      > "$W/proxies/$C.json"
    PROXIES="$PROXIES $C"
  done
fi

ufw show added > "$W/ufw-added.txt" 2>/dev/null || true

XR="$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | grep -v '\.' | head -1 || true)"
{
  echo "BACKUP_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "HOSTNAME=$(hostname)"
  echo "SERVER_IPV4=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -1)"
  echo "OS=$(. /etc/os-release; echo "$ID-$VERSION_ID")"
  echo "ARCH=$(dpkg --print-architecture)"
  echo "XUI_VERSION=v$(/usr/local/x-ui/x-ui -v 2>/dev/null | head -1)"
  echo "XRAY_VERSION=v$("$XR" version 2>/dev/null | head -1 | awk '{print $2}')"
  echo "CADDY_VERSION=$(caddy version | awk '{print $1}')"
  echo "CADDY_SHA256=$(sha256sum "$(readlink -f /usr/bin/caddy)" | cut -d' ' -f1)"
  echo "CADDY_CUSTOM=$CADDY_CUSTOM"
  echo "PROXIES=${PROXIES# }"
  echo "SUB_PATH=$(sqlite3 "$W/x-ui/x-ui.db" "select value from settings where key='subPath';")"
  echo "PANEL_BASE=$(sqlite3 "$W/x-ui/x-ui.db" "select value from settings where key='webBasePath';")"
  echo "CLIENTS=$(sqlite3 "$W/x-ui/x-ui.db" "select count(*) from clients;")"
  # stream_settings is '' for some inbound types (wireguard, mixed, ...): guard json_extract with json_valid
  sqlite3 "$W/x-ui/x-ui.db" "select 'INBOUND_'||id||'='||port||'|'||protocol||'|'||ifnull(share_addr_strategy,'')||'|'||ifnull(share_addr,'')||'|'||ifnull(CASE WHEN json_valid(stream_settings) THEN json_extract(stream_settings,'\$.realitySettings.serverNames[0]') END,'') from inbounds;"
} > "$W/meta.env"

( cd "$W" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
tar -C "$W" -czf - .
