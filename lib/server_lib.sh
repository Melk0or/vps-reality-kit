#!/bin/bash
# Shared server-side functions (run as root on the VPS). Sourced by remote_provision.sh and remote_install.sh;
# for `restore.sh check` it is piped together with remote_provision.sh into `bash -s`.
# Non-secret parameters come from the environment (domains are full names):
#   NEW_IP DOMAIN_SUB DOMAIN_SNI DOMAIN_GOST GOST_ENABLED GOST_PORT XUI_VERSION XRAY_VERSION OLD_SNI EXTRA_UFW_PORTS
set -Eeuo pipefail
: "${DOMAIN_SUB:?}" "${DOMAIN_SNI:?}"
NEW_IP="${NEW_IP:-}"; DOMAIN_GOST="${DOMAIN_GOST:-}"; OLD_SNI="${OLD_SNI:-}"
GOST_ENABLED="${GOST_ENABLED:-no}"; GOST_PORT="${GOST_PORT:-8443}"
XUI_VERSION="${XUI_VERSION:-}"; XRAY_VERSION="${XRAY_VERSION:-}"; EXTRA_UFW_PORTS="${EXTRA_UFW_PORTS:-}"
HERE="${HERE:-$(pwd)}"; B="${B:-$HERE/backup}"; ART="${ART:-$HERE/artifacts}"
export DEBIAN_FRONTEND=noninteractive HOME="${HOME:-/root}"
XDB="${VR_XDB:-/etc/x-ui/x-ui.db}"                                   # VR_* overrides exist only for sandbox tests
CF="${VR_CF:-/etc/caddy/Caddyfile}"
CERTS="${VR_CERTS:-/var/lib/caddy/.local/share/caddy/certificates}"
CERT_TRIES="${VR_CERT_TRIES:-60}"                                      # × 3 s
XUI_API_PORT=2053
STEP=init
XUI_STOPPED=0
step() { STEP="$*"; printf '\n==> %s\n' "$*"; }
okm()  { printf '    ok: %s\n' "$*"; }
wrn()  { printf '    !!: %s\n' "$*"; }
fail() { printf '!! %s\n' "$*" >&2; exit 1; }
trap 'printf "!! ОШИБКА на шаге «%s» (строка %s)\n" "$STEP" "$LINENO" >&2' ERR
# never leave the VPN down (if we stopped x-ui and then failed, start it again) nor a setup API token behind
vr_on_exit() {
  if [ "$XUI_STOPPED" = 1 ]; then systemctl start x-ui >/dev/null 2>&1 || true; fi
  if [ "${TOK_OPEN:-0}" = 1 ]; then xui_tokens_drop >/dev/null 2>&1 || true; fi
}
trap vr_on_exit EXIT
xui_stop()  { systemctl stop x-ui; XUI_STOPPED=1; }
xui_start() { systemctl start x-ui; XUI_STOPPED=0; }
gost_on()   { [ "$GOST_ENABLED" = yes ]; }
re()   { printf '%s' "$1" | sed 's/[.]/\\./g'; }        # domain -> regex
meta() { sed -n "s/^$1=//p" "$B/meta.env" 2>/dev/null | head -1 || true; }
has()  { grep -q -- "$2" <<<"$1"; }                     # TEXT PATTERN — no pipe, so pipefail cannot misfire
listening() {                                           # PORT [ADDR_SUBSTR]
  local o; o="$(ss -Htln "( sport = :$1 )" 2>/dev/null || true)"
  [ -n "$o" ] && { [ -z "${2:-}" ] || has "$o" "$2"; }
}
wait_listen() { local i; for i in $(seq 1 "$3"); do listening "$1" "$2" && return 0; sleep 1; done; return 1; }  # PORT ADDR SECONDS
server_ip()   { ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true; }
cert_file()   { find "$CERTS" -name "$1.crt" 2>/dev/null | head -1 || true; }
# stream_settings is '' for some inbound types: CASE keeps json_extract away from non-JSON rows
reality_port() { sqlite3 "$XDB" "select port from inbounds where enable=1 and protocol='vless' and (CASE WHEN json_valid(stream_settings) THEN json_extract(stream_settings,'\$.security') END)='reality' order by id limit 1;" 2>/dev/null || true; }
inbound_ports() { sqlite3 "$XDB" "select port from inbounds where enable=1 order by id;" 2>/dev/null | tr '\n' ' ' || true; }
sni_rows()   { sqlite3 "$XDB" "select count(*) from inbounds where instr(stream_settings,'\"$1\"')>0;" 2>/dev/null || echo 0; }  # DOMAIN
in_caddyfile() { grep -Eq "(^|[^a-z0-9.-])$(re "$1")([^a-z0-9.-]|\$)" "$CF"; }                                        # DOMAIN
db_snapshot() { (umask 077; sqlite3 "$XDB" ".backup '$1'"); }   # DEST — consistent copy even with a live WAL
[ "$(id -u)" = 0 ] || fail "нужен root"
ARCH="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
case "$ARCH" in
  amd64) XR_ZIP=Xray-linux-64.zip;        XR_BIN=xray-linux-amd64 ;;
  arm64) XR_ZIP=Xray-linux-arm64-v8a.zip; XR_BIN=xray-linux-arm64 ;;
  *) XR_ZIP=""; XR_BIN="" ;;
esac

# ------------------------------------------------------------------ apt (a fresh VPS often runs unattended-upgrades)
apt_wait() {
  local i
  for i in $(seq 1 120); do
    pgrep -x 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1 || return 0
    [ "$i" = 1 ] && okm "система ставит свои обновления — жду, пока apt освободится (до 10 минут)"
    sleep 5
  done
}
apt_run() {
  apt_wait
  if ! apt-get -q -o DPkg::Lock::Timeout=600 -o Acquire::Retries=3 "$@" >>"$HERE/apt.log" 2>&1; then
    tail -n 15 "$HERE/apt.log" >&2
    fail "apt-get $1 не удался (полный журнал: $HERE/apt.log)"
  fi
}

# ------------------------------------------------------------------ common steps
port_ours_or_free() { # PORT — fail if a foreign program (not Caddy/Xray/x-ui/docker) already listens there
  local o; o="$(ss -Htlnp "( sport = :$1 )" 2>/dev/null || true)"
  [ -z "$o" ] && return 0
  has "$o" 'caddy\|xray\|x-ui\|docker-proxy' && return 0
  fail "порт $1 на сервере уже занят другой программой ($(printf '%s' "$o" | grep -oE 'users:\(\("[^"]+' | head -1 | cut -d'"' -f2)). Нужна чистая VPS"
}
s_preflight() {
  local want p
  step "Проверка VPS"
  [ -n "$XR_BIN" ] || fail "архитектура $ARCH не поддерживается (нужна amd64 или arm64)"
  want="$(meta ARCH)"
  if [ -n "$want" ] && [ "$want" != "$ARCH" ]; then fail "архитектура VPS — $ARCH, а копия — с сервера $want. Нужна VPS $want"; fi
  command -v systemctl >/dev/null && command -v apt-get >/dev/null || fail "нужна Ubuntu/Debian с systemd"
  port_ours_or_free 80; port_ours_or_free 443
  for p in $(backup_proxy_ports); do port_ours_or_free "$p"; done
  okm "$(. /etc/os-release; echo "${PRETTY_NAME:-?}"), $ARCH"
}

s_packages() {
  step "Пакеты"
  local pk="curl ca-certificates gnupg jq sqlite3 ufw unzip openssl" proxies=no
  if backup_has_proxies; then proxies=yes; fi
  if [ "$proxies" = yes ] && ! command -v docker >/dev/null; then pk="$pk docker.io"; fi
  apt_run update
  # shellcheck disable=SC2086
  apt_run install -y $pk
  if [ "$proxies" = yes ]; then
    systemctl enable --now docker >/dev/null 2>&1 || true
    command -v docker >/dev/null || fail "Docker не установился"
  fi
  okm "$pk"
}

# ------------------------------------------------------------------ proxies (proxy.sh): Docker containers apart from the VPN
# Each is named vr-proxy-<kind> and labelled vps-reality.proxy=<kind>; GOST of the first kit version is gost-server-<port>.
proxy_containers() {
  command -v docker >/dev/null 2>&1 || return 0
  { docker ps -a --filter label=vps-reality.proxy --format '{{.Names}}'; docker ps -a --format '{{.Names}}' | grep -E '^gost-server' || true; } 2>/dev/null | sort -u
}
proxy_kind() { # NAME
  local k; k="$(docker inspect -f '{{index .Config.Labels "vps-reality.proxy"}}' "$1" 2>/dev/null || true)"
  case "$k" in ''|'<no value>') case "$1" in gost-server*) k=gost ;; *) k="" ;; esac ;; esac
  printf '%s' "$k"
}
proxy_ports() { # NAME — its published host ports as PORT/PROTO, one per line
  docker inspect "$1" 2>/dev/null | jq -r '.[0].HostConfig.PortBindings // {} | to_entries[] | .key as $k | .value[]? | "\(.HostPort)/\($k | split("/")[1] // "tcp")"' 2>/dev/null || true
}
backup_proxy_ports() { # host ports the proxies in the backup will need
  local f
  for f in "$B"/proxies/*.json; do
    if [ -s "$f" ]; then jq -r '.ports // {} | to_entries[] | .value[]? | .HostPort' "$f" 2>/dev/null || true; fi
  done
  if [ -s "$B/gost/ports.json" ]; then jq -r '(. // {}) | to_entries[] | .value[]? | .HostPort' "$B/gost/ports.json" 2>/dev/null || true; fi
}
backup_has_proxies() { ls "$B"/proxies/*.json >/dev/null 2>&1 || [ -s "$B/gost/cmd.json" ]; }
docker_ready() { # Docker for the proxies, installed on first use
  if ! command -v docker >/dev/null 2>&1; then
    step "Docker (для прокси)"
    apt_run update
    apt_run install -y docker.io
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  command -v docker >/dev/null 2>&1 || fail "Docker не установился"
}

gost_run() { # IMAGE PUBLISHED_CONTAINER_PORT ARG... — (re)create the GOST container on GOST_PORT (backups of the first kit version)
  local name="gost-server-$GOST_PORT" img="$1" pub="$2"; shift 2
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 \
    -p "$GOST_PORT:$pub" "$img" "$@" >/dev/null
  sleep 3
  docker ps --filter status=running --format '{{.Names}}' | grep -qx "$name" || fail "контейнер GOST не запустился (docker logs $name)"
  okm "GOST запущен на :$GOST_PORT"
}

# ------------------------------------------------------------------ Caddy
cert_wait() { local i; for i in $(seq 1 "$CERT_TRIES"); do [ -n "$(cert_file "$1")" ] && return 0; sleep 3; done; return 1; }  # DOMAIN
caddy_envfile() { # an EnvironmentFile of the caddy unit, if any (a Caddyfile may read {env.*} from it, e.g. a DNS API token)
  sed -n 's/^EnvironmentFile=-\{0,1\}//p' /etc/systemd/system/caddy.service.d/*.conf 2>/dev/null | head -1 || true
}
caddy_validate() {
  local out ef; ef="$(caddy_envfile)"
  if [ -n "$ef" ] && [ -s "$ef" ]; then
    out="$(caddy validate --config "$CF" --adapter caddyfile --envfile "$ef" 2>&1)" && return 0
  else
    out="$(caddy validate --config "$CF" --adapter caddyfile 2>&1)" && return 0
  fi
  printf '%s\n' "$out" | tail -n 5 >&2; return 1
}
caddy_apply() { # BACKUP — validate + reload the edited Caddyfile; on any failure put BACKUP back and reload it
  if caddy_validate && systemctl reload caddy; then return 0; fi
  cp -p "$1" "$CF"; systemctl reload caddy >/dev/null 2>&1 || true
  return 1
}
caddy_pkg() { # the official package (systemd unit, caddy user, /var/lib/caddy); the distribution's own one as a fallback
  local k=/usr/share/keyrings/caddy-stable-archive-keyring.gpg l=/etc/apt/sources.list.d/caddy-stable.list
  if dpkg -s caddy >/dev/null 2>&1; then return 0; fi
  if curl -1sLf --max-time 60 --retry 3 https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --yes --dearmor -o "$k" \
     && curl -1sLf --max-time 60 --retry 3 -o "$l" https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt; then
    chmod o+r "$k" "$l"
  else
    rm -f "$k" "$l"; wrn "репозиторий Caddy недоступен — ставлю Caddy из репозитория системы"
  fi
  apt_run update
  apt_run install -y caddy
}
caddy_custom_install() { # FILE — a Caddy build with a DNS module, in place of the packaged one (survives apt upgrades)
  local mods
  if ! dpkg-divert --list /usr/bin/caddy 2>/dev/null | grep -q caddy.default; then
    dpkg-divert --divert /usr/bin/caddy.default --rename /usr/bin/caddy >/dev/null
  fi
  install -o root -g root -m 0755 "$1" /usr/bin/caddy.custom
  update-alternatives --install /usr/bin/caddy caddy /usr/bin/caddy.default 10 >/dev/null
  update-alternatives --install /usr/bin/caddy caddy /usr/bin/caddy.custom 50 >/dev/null
  mods="$(caddy list-modules 2>/dev/null || true)"
  grep -q '^dns\.providers\.' <<<"$mods" || fail "в сохранённой сборке Caddy нет модуля DNS"
}
XUI_EXTRAS=/usr/local/sbin/vr-subpage-extras
subpage_extras_install() { # adds Karing to the subscription page; x-ui runs it at every start (see xui_dropin)
  if [ -s "$HERE/subpage-extras.sh" ]; then install -o root -g root -m 0755 "$HERE/subpage-extras.sh" "$XUI_EXTRAS"; fi
}
xui_dropin() { # REALITY probes its target (Caddy) when Xray starts and caches the result: start after Caddy
  install -d -m 0755 /etc/systemd/system/x-ui.service.d
  cat > /etc/systemd/system/x-ui.service.d/20-local.conf <<'EOF'
[Unit]
# REALITY probes its target (Caddy on 127.0.0.1:7443) when the listener starts and caches the result,
# so start the panel/Xray after Caddy and give Caddy a moment to load certificates from disk.
After=caddy.service
Wants=caddy.service

[Service]
ExecStartPre=/bin/sleep 5
EOF
  if [ -x "$XUI_EXTRAS" ]; then
    printf '%s\n' '# rebuild the subscription page with the apps 3X-UI does not list (never fails the start)' \
      "ExecStartPost=-$XUI_EXTRAS" >> /etc/systemd/system/x-ui.service.d/20-local.conf
  fi
  chmod 644 /etc/systemd/system/x-ui.service.d/20-local.conf
}
decoy_install() { # TGZ_OR_DIR — the decoy site goes to /var/www/decoy
  rm -rf /var/www/decoy; mkdir -p /var/www
  if [ -d "$1" ]; then cp -R "$1" /var/www/decoy; else tar -xzf "$1" -C /var/www --no-same-owner; fi
  chown -R root:root /var/www/decoy
  find /var/www/decoy -type d -exec chmod 755 {} +; find /var/www/decoy -type f -exec chmod 644 {} +
}

# ------------------------------------------------------------------ 3X-UI / Xray
patch_share_addr() { # IP — share links carry the server IP: replace it (domains are left alone)
  local n
  n="$(sqlite3 "$XDB" "UPDATE inbounds SET share_addr='$1' WHERE share_addr_strategy='custom' AND share_addr GLOB '[0-9]*.[0-9]*.[0-9]*.[0-9]*' AND share_addr<>'$1'; SELECT changes();")"
  okm "адрес в ссылках подписки → $1 (изменено записей: $n)"
}

s_xray_binary() {
  [ -n "$XRAY_VERSION" ] || { wrn "версия Xray не задана — оставляю ту, что пришла с 3X-UI"; return 0; }
  local bin="/usr/local/x-ui/bin/$XR_BIN" cur d want got
  cur="v$("$bin" version 2>/dev/null | head -1 | awk '{print $2}' || true)"
  if [ "$cur" = "$XRAY_VERSION" ]; then okm "Xray уже $cur"; return 0; fi
  d="$(mktemp -d)"
  curl -fsSL --max-time 300 --retry 3 -o "$d/x.zip"  "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$XR_ZIP"
  curl -fsSL --max-time 60  --retry 3 -o "$d/x.dgst" "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$XR_ZIP.dgst"
  want="$(sed -n 's/^SHA2-256= *//p' "$d/x.dgst" | head -1)"; got="$(sha256sum "$d/x.zip" | cut -d' ' -f1)"
  if [ -z "$want" ] || [ "$want" != "$got" ]; then rm -rf "$d"; fail "контрольная сумма Xray $XRAY_VERSION не сошлась"; fi
  unzip -o -q "$d/x.zip" xray -d "$d"
  install -m 0755 "$d/xray" "$bin"; rm -rf "$d"
  okm "Xray $cur → $XRAY_VERSION"
}

xui_installer() { # USER PASS BASEPATH — the pinned 3X-UI installer, non-interactive (needs XUI_VERSION)
  local inst="$HERE/x-ui-install.sh"
  [ -n "$XUI_VERSION" ] || fail "неизвестна версия 3X-UI"
  if [ -s "$ART/x-ui-install.sh" ]; then cp "$ART/x-ui-install.sh" "$inst"
  elif [ ! -s "$inst" ]; then curl -fsSL --max-time 60 --retry 3 -o "$inst" "https://raw.githubusercontent.com/MHSanaei/3x-ui/$XUI_VERSION/install.sh"; fi
  apt_wait
  if ! XUI_NONINTERACTIVE=1 XUI_SSL_MODE=none XUI_ENABLE_FAIL2BAN=false XUI_PANEL_PORT="$XUI_API_PORT" \
       XUI_WEB_BASE_PATH="$3" XUI_USERNAME="$1" XUI_PASSWORD="$2" \
       bash "$inst" "$XUI_VERSION" </dev/null >"$HERE/x-ui-install.log" 2>&1; then
    tail -n 15 "$HERE/x-ui-install.log" >&2; fail "установка 3X-UI не удалась (журнал: $HERE/x-ui-install.log)"
  fi
  okm "3X-UI $XUI_VERSION установлен"
}
xui_present() { [ -x /usr/local/x-ui/x-ui ] && systemctl cat x-ui.service >/dev/null 2>&1; }

# ------------------------------------------------------------------ 3X-UI API (admin token, localhost only)
TOK=""; TOK_NAME=""; TOK_OPEN=0; API=""; API_K=""
xset() { sqlite3 "$XDB" "select value from settings where key='$1';" 2>/dev/null | head -1 || true; }   # a panel setting
# shellcheck disable=SC2086
api()   { curl -sS $API_K --max-time 30 -H "Authorization: Bearer $TOK" "$@"; }
apij()  { local u="$1"; shift; api -X POST -H 'Content-Type: application/json' -d "$1" "$u"; }   # URL JSON
need_ok() { jq -e '.success == true' >/dev/null 2>&1 <<<"$1" || fail "$2: $(jq -r '.msg // "нет ответа"' <<<"$1" 2>/dev/null || printf 'нет ответа')"; }
xui_api_url() { # API of the running panel: port, base path and TLS from its own settings
  local port base scheme=http
  port="$(xset webPort)"; base="$(xset webBasePath)"
  if [ -n "$(xset webCertFile)" ]; then scheme=https; API_K=-k; fi
  base="/${base#/}"; base="${base%/}/"
  API="$scheme://127.0.0.1:${port:-$XUI_API_PORT}${base}panel/api"
}
xui_token() { # an admin API token: the installer leaves one in install-result.env; otherwise the CLI issues one
  TOK="$(sed -n 's/^XUI_API_TOKEN=//p' /etc/x-ui/install-result.env 2>/dev/null | head -1 | tr -d "'\"" || true)"; TOK_NAME=install
  if [ -n "$TOK" ] && [ "$(api -o /dev/null -w '%{http_code}' "$API/inbounds/list" 2>/dev/null || true)" = 200 ]; then TOK_OPEN=1; return 0; fi
  TOK_NAME=vr-setup
  TOK="$(/usr/local/x-ui/x-ui setting -getApiToken -tokenName "$TOK_NAME" -tokenScope admin 2>/dev/null | grep -oE 'apiToken: .+' | awk '{print $2}' | head -1 || true)"
  [ -n "$TOK" ] || fail "не удалось получить токен API 3X-UI"
  TOK_OPEN=1
}
xui_tokens_drop() { # setup tokens go away (admin keys nobody needs); ours last: deleting it ends our API access
  local tid
  for tid in $(api "$API/setting/apiTokens" | jq -r --arg n "$TOK_NAME" \
      '[.obj[]? | select(.name == "install" or .name == "cli-fallback" or .name == "vr-setup")] | sort_by(.name == $n) | .[].id' 2>/dev/null); do
    apij "$API/setting/apiTokens/delete/$tid" '{"expectedScope":"admin"}' >/dev/null 2>&1 || true
  done
  rm -f /etc/x-ui/install-result.env
  TOK_OPEN=0
}
reality_inbound_id() { sqlite3 "$XDB" "select id from inbounds where enable=1 and protocol='vless' and (CASE WHEN json_valid(stream_settings) THEN json_extract(stream_settings,'\$.security') END)='reality' order by id limit 1;" 2>/dev/null || true; }

# ------------------------------------------------------------------ firewall
arm_deadman() { # MINUTES — UFW switches itself off unless the computer confirms that a fresh SSH login works
  systemctl stop vr-ufw-deadman.timer >/dev/null 2>&1 || true
  systemctl reset-failed vr-ufw-deadman.service vr-ufw-deadman.timer >/dev/null 2>&1 || true
  systemd-run --quiet --unit=vr-ufw-deadman --on-active="${1}min" "$(command -v ufw)" disable
}
s_ufw() { # SSH, 80, every enabled inbound port from the DB (tcp+udp), the proxies' ports, plus EXTRA_UFW_PORTS
  local p c ports pp="" label="22, 80"; ports="$(inbound_ports)"
  for c in $(proxy_containers); do pp="$pp $(proxy_ports "$c" | tr '\n' ' ')"; done
  pp="$(printf '%s' "$pp" | tr -s ' ' | sed 's/^ //; s/ $//')"
  if [ -n "$pp" ]; then label="$label, прокси: $pp"; fi
  step "Фаервол UFW: $label, Xray: ${ports:-?}${EXTRA_UFW_PORTS:+, SSH через TLS: $EXTRA_UFW_PORTS}"
  ufw allow 22/tcp comment 'SSH' >/dev/null
  ufw allow 80/tcp comment 'Caddy: certificates (HTTP-01) and http->https' >/dev/null
  for p in $pp; do ufw allow "$p" comment 'proxy (proxy.sh)' >/dev/null; done
  for p in $ports; do ufw allow "$p" comment 'Xray inbound' >/dev/null; done
  for p in $EXTRA_UFW_PORTS; do ufw allow "$p/tcp" comment 'SSH over TLS (restore)' >/dev/null; done
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  if ufw status | grep -q '^Status: active'; then okm "UFW уже был включён, правила добавлены"; return 0; fi
  arm_deadman 10
  ufw --force enable >/dev/null
  okm "UFW включён; страховка: выключится сам через 10 минут, если компьютер не подтвердит вход по SSH"
}

# ------------------------------------------------------------------ self check
s_selfcheck() {
  local ip bad=0 rp sp sid raw body code d f end c k p
  ip="${NEW_IP:-$(server_ip)}"; rp="$(reality_port)"; rp="${rp:-443}"
  step "Самопроверка на сервере ($ip)"
  chk() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then okm "$name"; else printf '    FAIL: %s\n' "$name"; bad=$((bad + 1)); fi; }
  chk "Xray (Reality) слушает :$rp"              listening "$rp"
  chk "Caddy слушает 127.0.0.1:7443"             listening 7443 127.0.0.1
  chk "Caddy слушает :80"                        listening 80
  for c in $(proxy_containers); do
    k="$(proxy_kind "$c")"
    chk "прокси ${k:-$c}: контейнер $c работает" test "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true
    for p in $(proxy_ports "$c"); do chk "прокси ${k:-$c} слушает :${p%/*}" listening "${p%/*}"; done
  done
  chk "панель 3X-UI — только на 127.0.0.1:2053"  listening 2053 127.0.0.1
  chk "подписки — только на 127.0.0.1:2096"      listening 2096 127.0.0.1
  chk "служба caddy"                             systemctl is-active --quiet caddy
  chk "служба x-ui"                              systemctl is-active --quiet x-ui
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$DOMAIN_SNI:$rp:$ip" "https://$DOMAIN_SNI:$rp/" 2>/dev/null || true)"
  chk "сайт-заглушка через Xray :$rp (так его видят снаружи): HTTP $code" test "$code" = 200
  sp="$(sqlite3 "$XDB" "select value from settings where key='subPath';" 2>/dev/null || true)"
  sid="$(sqlite3 "$XDB" "select sub_id from clients where enable=1 and ifnull(sub_id,'')<>'' order by id limit 1;" 2>/dev/null || true)"
  if [ -z "$sid" ]; then
    okm "людей пока нет — ссылки подписки проверю, когда появятся (./clients.sh)"
  else
    raw="$(curl -sS --max-time 10 --resolve "$DOMAIN_SUB:$rp:$ip" "https://$DOMAIN_SUB:$rp$sp$sid" 2>/dev/null || true)"
    body="$(printf '%s' "$raw" | base64 -d 2>/dev/null || true)"
    has "$body" 'vless://' || body="$raw"
    chk "подписка на $DOMAIN_SUB отдаёт ссылки vless://"  has "$body" 'vless://'
    chk "в ссылках домен VPN $DOMAIN_SNI"                 has "$body" "sni=$DOMAIN_SNI"
    if [ -n "$NEW_IP" ]; then chk "в ссылках адрес $NEW_IP" has "$body" "@$NEW_IP:"; fi
  fi
  for d in "$DOMAIN_SNI" "$DOMAIN_SUB"; do
    f="$(cert_file "$d")"
    if [ -n "$f" ]; then
      end="$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2 || true)"
      chk "сертификат $d действует ещё больше 10 дней (до $end)" openssl x509 -checkend 864000 -noout -in "$f"
    else chk "сертификат $d" false; fi
  done
  if ufw status 2>/dev/null | grep -q '^Status: active'; then okm "фаервол UFW включён"; else wrn "фаервол UFW выключен"; fi
  if [ -s /usr/local/x-ui/internal/web/dist/subpage.html ]; then okm "на странице подписки в «Приложениях» есть Karing"
  elif [ -n "$sid" ]; then wrn "страница подписки штатная, без Karing"; fi
  if [ "$bad" -eq 0 ]; then okm "все проверки пройдены"; else printf '!! не прошло проверок: %s\n' "$bad" >&2; exit 2; fi
}
