# shellcheck shell=bash
# Shared helpers for install.sh / backup.sh / restore.sh.
# Works on macOS (/bin/bash 3.2, BSD tools) and Linux (bash 4+, GNU tools): no mapfile, no associative arrays.

VR_HOME="${VR_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"
VR_CONFIG="$VR_HOME/config.env"
VR_BACKUPS="$VR_HOME/backups"
VR_ARTIFACTS="$VR_HOME/artifacts"
VR_LOGS="$VR_HOME/logs"
VR_LIB="$VR_HOME/lib"
VR_PRIVATE="$VR_HOME/private"
VR_KNOWN_HOSTS="$VR_HOME/known_hosts"
TLS_SSH_PORT=9443
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin:$PATH"
PY="$(command -v python3 2>/dev/null || true)"
OPENSSL="$(command -v openssl 2>/dev/null || echo openssl)"
OS="$(uname -s)"
HKA=""                      # HostKeyAlias override: demand the host key of a known server on another address
SSH_STRICT=yes              # known servers: the host key must match; only connect_new (fresh VPS) accepts a new one
PROBE=""; PROBE_DENIED_ROUTE=""; PROBE_HOSTKEY=0

if [ -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_D=$'\033[2m'; C_B=$'\033[1m'; C_0=$'\033[0m'; C_A=$'\033[36m'
else
  C_R=; C_G=; C_Y=; C_D=; C_B=; C_0=; C_A=
fi
log()  { printf '  %s%s%s %s\n' "$C_D" "$(date '+%H:%M:%S')" "$C_0" "$*"; }
ok()   { printf '  %s✔%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '  %s⚠ %s%s\n' "$C_Y" "$*" "$C_0" >&2; }
die()  { printf '  %s✖ %s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }
hdr()  { # a section: its name and a rule after it
  local t="$*" r=""
  if [ -z "$C_0" ]; then printf '\n== %s ==\n' "$t"; return 0; fi
  printf -v r '%*s' $(( ${#t} < 54 ? 56 - ${#t} : 2 )) ''
  printf '\n  %s━━ %s%s%s %s%s%s\n' "$C_A" "$C_B" "$t" "$C_0" "$C_A" "${r// /─}" "$C_0"
}
rline() { # a progress line from the server scripts, drawn like the rest: ▸ step, ✔ done, ⚠ warning, ✖ failure
  case "$1" in
    '==> '*)      printf '  %s▸ %s%s%s\n' "$C_A" "$C_B" "${1#==> }" "$C_0" ;;
    '    ok: '*)  printf '    %s✔%s %s\n' "$C_G" "$C_0" "${1#    ok: }" ;;
    '    !!: '*)  printf '    %s⚠ %s%s\n' "$C_Y" "${1#    !!: }" "$C_0" ;;
    '    FAIL: '*) printf '    %s✖ %s%s\n' "$C_R" "${1#    FAIL: }" "$C_0" ;;
    '!! '*)       printf '  %s✖ %s%s\n' "$C_R" "${1#!! }" "$C_0" ;;
    *)            printf '%s\n' "$1" ;;
  esac
}

is_ipv4()   { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' && printf '%s\n' "$1" | awk -F. '{for (i = 1; i <= 4; i++) if ($i + 0 > 255) exit 1}'; }
is_fqdn()   { printf '%s' "$1" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$'; }
norm_domain() { printf '%s' "$1" | tr 'A-Z' 'a-z' | sed -E 's#^[a-z]+://##; s#/.*$##; s/\.$//; s/[[:space:]]//g'; }
meta_get()  { [ -f "$2" ] && sed -n "s/^$1=//p" "$2" | head -1; }   # KEY FILE — never `source` files that came from a server
with_timeout() { local s="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }   # macOS has no `timeout`
rand_hex()  { "$OPENSSL" rand -hex "$1"; }
new_uuid()  {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr 'A-Z' 'a-z'
  elif [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid
  else "$PY" -c 'import uuid; print(uuid.uuid4())'; fi
}
sha256_of() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -d' ' -f1; }
sums_ok()   { ( cd "$1" && if command -v shasum >/dev/null 2>&1; then shasum -a 256 -c SHA256SUMS; else sha256sum -c SHA256SUMS; fi ) >/dev/null 2>&1; }
tar_dir()   { # DIR OUT.tgz — pack the contents of DIR (without macOS metadata files)
  if tar --version 2>/dev/null | grep -qi bsdtar; then ( cd "$1" && COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -czf "$2" . )
  else ( cd "$1" && tar -czf "$2" . ); fi
}
notify() { # TITLE TEXT — desktop notification (used by the scheduled backup on failure)
  local t m; t="$(printf '%s' "$1" | tr '"\\' "''")"; m="$(printf '%s' "$2" | tr '"\\' "''")"
  if [ "$OS" = Darwin ]; then /usr/bin/osascript -e "display notification \"$m\" with title \"$t\"" >/dev/null 2>&1 || true
  elif is_wsl; then win_toast "$1" "$2" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then notify-send "$t" "$m" >/dev/null 2>&1 || true; fi
}
port_busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }   # PORT — something listens on this computer
abs_path()  { # PATH [BASE] — ~/ and relative paths made absolute (relative to BASE, by default the current folder)
  case "$1" in "~/"*) printf '%s/%s' "$HOME" "${1#\~/}" ;; /*) printf '%s' "$1" ;; *) printf '%s/%s' "${2:-$PWD}" "$1" ;; esac
}

# ---------------------------------------------------------------- Windows: the scripts run inside WSL there
is_wsl()   { [ "$OS" = Linux ] && grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; }
ps_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }   # TEXT -> a PowerShell string literal
win_ps() { # SCRIPT — run Windows PowerShell from WSL; the script travels base64-encoded, so no quoting can break it
  local ps
  ps="$(command -v powershell.exe 2>/dev/null || true)"
  [ -n "$ps" ] || ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
  [ -x "$ps" ] || return 1
  "$ps" -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -EncodedCommand "$(printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')" </dev/null
}
win_toast() { # TITLE TEXT — a Windows notification (shown under the name of Windows PowerShell)
  win_ps "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
\$x = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
\$n = \$x.GetElementsByTagName('text')
\$n.Item(0).AppendChild(\$x.CreateTextNode($(ps_quote "$1"))) | Out-Null
\$n.Item(1).AppendChild(\$x.CreateTextNode($(ps_quote "$2"))) | Out-Null
\$app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier(\$app).Show([Windows.UI.Notifications.ToastNotification]::new(\$x))"
}
json_get()  { # PERL_EXPR on $d — read JSON from stdin, print one value (core Perl only, no jq needed)
  perl -MJSON::PP -e 'local $/; my $d = eval { decode_json(<STDIN>) } || {}; my $r = eval { '"$1"' }; print defined $r ? $r : ""'
}

# ---------------------------------------------------------------- config
gost_on()   { [ "${GOST_ENABLED:-no}" = yes ]; }
gost_host() { printf '%s' "${DOMAIN_GOST:-$DOMAIN_SUB}"; }     # GOST clients connect to this domain
dns_names() { # domains that must point at the server (space-separated; the spare one is pointed only when used)
  local n="$DOMAIN_SUB $DOMAIN_SNI"
  if gost_on && [ -n "${DOMAIN_GOST:-}" ] && [ "$DOMAIN_GOST" != "$DOMAIN_SUB" ] && [ "$DOMAIN_GOST" != "$DOMAIN_SNI" ]; then n="$n $DOMAIN_GOST"; fi
  printf '%s' "$n"
}
load_config() {
  [ -f "$VR_CONFIG" ] || die "Не найден $VR_CONFIG. Сначала установка: $VR_HOME/install.sh"
  # shellcheck disable=SC1090
  . "$VR_CONFIG"
  # configs from the first version kept DuckDNS names without the suffix (D_SUB=name): read them as full domains
  local legacy=""; if [ -n "${D_SUB:-}" ]; then legacy=1; fi
  DOMAIN_SUB="${DOMAIN_SUB-${D_SUB:+$D_SUB.duckdns.org}}"
  DOMAIN_SNI="${DOMAIN_SNI-${D_SNI:+$D_SNI.duckdns.org}}"
  DOMAIN_SPARE="${DOMAIN_SPARE-${D_SPARE:+$D_SPARE.duckdns.org}}"
  DOMAIN_GOST="${DOMAIN_GOST-${D_GOST:+$D_GOST.duckdns.org}}"
  DNS_PROVIDER="${DNS_PROVIDER:-${legacy:+duckdns}}"; DNS_PROVIDER="${DNS_PROVIDER:-manual}"
  DNS_HOOK="${DNS_HOOK:-}"; BURNED_SNI="${BURNED_SNI:-}"
  if [ -n "$DNS_HOOK" ]; then DNS_HOOK="$(abs_path "$DNS_HOOK" "$VR_HOME")"; fi
  local k
  for k in SERVER_IP SSH_KEY DOMAIN_SUB DOMAIN_SNI; do
    eval "[ -n \"\${$k:-}\" ]" || die "В $VR_CONFIG не задан $k"
  done
  case "$SSH_KEY" in "~/"*) SSH_KEY="$HOME/${SSH_KEY#\~/}" ;; esac
  if [ -z "${GOST_ENABLED:-}" ]; then if [ -n "$DOMAIN_GOST" ]; then GOST_ENABLED=yes; else GOST_ENABLED=no; fi; fi
  GOST_PORT="${GOST_PORT:-8443}"
  if gost_on; then LOCAL_GOST_PROXY="${LOCAL_GOST_PROXY-127.0.0.1:8080}"; else LOCAL_GOST_PROXY=""; fi
  [ -s "$SSH_KEY" ] || die "Нет SSH-ключа $SSH_KEY"
}
set_config() { # KEY VALUE — rewrite one key in config.env atomically; the value is shell-quoted (config.env is sourced)
  local k="$1" q="" tmp
  if [ -n "$2" ]; then q="$(printf '%q' "$2")"; fi
  tmp="$(mktemp "$VR_HOME/.config.XXXXXX")" || die "mktemp"
  if grep -q "^$k=" "$VR_CONFIG"; then
    K="$k" V="$q" awk 'index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; next } { print }' "$VR_CONFIG" > "$tmp"
  else
    cat "$VR_CONFIG" > "$tmp"; printf '%s=%s\n' "$k" "$q" >> "$tmp"
  fi
  chmod 600 "$tmp"; mv "$tmp" "$VR_CONFIG"
}

# resolve_backup [dir] -> B = absolute path of a verified backup directory
resolve_backup() {
  B="${1:-$VR_BACKUPS/latest}"
  [ -d "$B" ] || die "Нет резервной копии: $B (сначала запустите backup.sh)"
  B="$(cd "$B" && pwd -P)"
  local f need="meta.env SHA256SUMS x-ui/x-ui.db caddy/Caddyfile caddy/caddy-data.tgz decoy.tgz"
  # GOST in a backup of the first kit version (newer ones keep every proxy in proxies/, covered by SHA256SUMS)
  if [ -s "$B/gost/cmd.json" ] || [ "$(meta_get GOST_ENABLED "$B/meta.env")" = yes ]; then need="$need gost/cmd.json gost/image gost/ports.json"; fi
  for f in $need; do [ -s "$B/$f" ] || die "В копии $B нет файла $f"; done
  sums_ok "$B" || die "Копия $B повреждена: контрольные суммы не сходятся"
}
backup_caddy_custom() { # the backed-up server runs its own Caddy build (with a DNS module): restoring needs that build
  local v; v="$(meta_get CADDY_CUSTOM "$B/meta.env")"
  if [ -n "$v" ]; then [ "$v" = yes ]; else grep -q 'acme_dns' "$B/caddy/Caddyfile" 2>/dev/null; fi
}

# ---------------------------------------------------------------- SSH routes
# direct     : ssh root@IP:22
# proxy      : through the local GOST client (HTTP proxy) to IP:22 — needs a live GOST server somewhere
# proxy-self : through the local GOST client to 172.17.0.1:22 = the very host that runs that GOST server
# tls        : SSH wrapped in TLS on IP:9443 (after the one-line command in the hoster's web console)
ssh_setup() { # IP ROUTE  -> SSH_OPTS[] SSH_DEST SSH_ROUTE   (-F /dev/null: ~/.ssh/config cannot interfere)
  local ip="$1" route="$2" ph="${LOCAL_GOST_PROXY%:*}" pp="${LOCAL_GOST_PROXY##*:}"
  SSH_OPTS=(-F /dev/null -i "$SSH_KEY" -o IdentitiesOnly=yes -o IdentityAgent=none -o ConnectTimeout=15
            -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR
            -o StrictHostKeyChecking="$SSH_STRICT" -o UserKnownHostsFile="$VR_KNOWN_HOSTS" -o HostKeyAlias="${HKA:-$ip}")
  SSH_ROUTE="$route"; SSH_DEST="root@$ip"
  case "$route" in
    direct) ;;
    proxy)      SSH_OPTS+=(-o "ProxyCommand=$PY -I '$VR_LIB/http_connect.py' $ph $pp %h %p") ;;
    proxy-self) SSH_OPTS+=(-o "ProxyCommand=$PY -I '$VR_LIB/http_connect.py' $ph $pp 172.17.0.1 22") ;;
    tls)        SSH_OPTS+=(-o "ProxyCommand=$OPENSSL s_client -quiet -connect %h:$TLS_SSH_PORT 2>/dev/null") ;;
    *) die "неизвестный маршрут $route" ;;
  esac
}
vssh()   { ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_DEST" "$@"; }
vssh_t() { local t="$1"; shift; with_timeout "$t" ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_DEST" "$@"; }

# ssh_probe IP ROUTE — log in with the key. Leaves SSH_* set for that route; PROBE = ok|denied|hostkey|unreachable
ssh_probe() {
  ssh_setup "$1" "$2"
  local err
  if err="$(with_timeout 40 ssh -n "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_DEST" true 2>&1 </dev/null)"; then PROBE=ok; return 0; fi
  case "$err" in
    *"IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*|*"No "*" host key is known"*) PROBE=hostkey ;;
    *"Permission denied"*|*"Too many authentication failures"*) PROBE=denied ;;
    *) PROBE=unreachable ;;
  esac
  return 1
}

local_proxy_ok() { # the local GOST client works (only when GOST is part of this setup)
  [ -n "${LOCAL_GOST_PROXY:-}" ] && [ -n "$PY" ] || return 1
  [ "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 12 -x "http://$LOCAL_GOST_PROXY" https://www.google.com/generate_204 2>/dev/null)" = 204 ]
}
tls_port_open() { # IP — a full TLS handshake on the SSH-over-TLS port (a bare TCP connect proves nothing here)
  echo | with_timeout 10 "$OPENSSL" s_client -connect "$1:$TLS_SSH_PORT" 2>/dev/null | grep -q 'BEGIN CERTIFICATE'
}

# pick_route IP ROUTE... : the first route that logs in with the key wins (returns 0, SSH_* set).
# PROBE_DENIED_ROUTE = a route that answered but refused the key (fresh VPS); PROBE_HOSTKEY=1 = host key mismatch.
pick_route() {
  local ip="$1" r; shift
  PROBE_DENIED_ROUTE=""; PROBE_HOSTKEY=0
  for r in "$@"; do
    case "$r" in
      proxy|proxy-self) local_proxy_ok || continue ;;
      tls) tls_port_open "$ip" || continue ;;
    esac
    ssh_probe "$ip" "$r" && return 0
    case "$PROBE" in
      denied)  [ -n "$PROBE_DENIED_ROUTE" ] || PROBE_DENIED_ROUTE="$r" ;;
      hostkey) PROBE_HOSTKEY=1 ;;
    esac
  done
  return 1
}
hostkey_hint() {
  [ "$PROBE_HOSTKEY" = 1 ] || return 0
  warn "Сервер ответил, но его SSH-ключ не совпал с запомненным ($VR_KNOWN_HOSTS)."
  warn "Если сервер переустанавливали — это restore.sh new-server <IP>. Если нет — не продолжайте: возможна подмена."
}

print_tls_bootstrap() { # shown when no SSH route works (e.g. this network blocks SSH to foreign servers)
  cat <<EOF

${C_B}SSH до сервера из этой сети не проходит.${C_0} Два способа:
  1) Подключите компьютер к другой сети (раздача с телефона, другой Wi-Fi) и запустите команду ещё раз.
  2) Откройте веб-консоль сервера в панели хостера (VNC / Console), войдите как root и вставьте ОДНУ строку:

${C_Y}apt-get -o DPkg::Lock::Timeout=300 update -qq; apt-get -o DPkg::Lock::Timeout=300 install -y -qq socat; openssl req -x509 -nodes -newkey rsa:2048 -subj /CN=x -days 9 -keyout /root/t.pem -out /root/t.pem 2>/dev/null; ufw allow ${TLS_SSH_PORT}/tcp; setsid socat OPENSSL-LISTEN:${TLS_SSH_PORT},fork,reuseaddr,verify=0,cert=/root/t.pem TCP:127.0.0.1:22 & sleep 2; ss -Htln '( sport = :${TLS_SSH_PORT} )' | grep -q . && echo SSL-SSH-READY || echo SSL-SSH-FAILED${C_0}

     Это SSH, завёрнутый в TLS на порту ${TLS_SSH_PORT}: для провайдера он выглядит как обычное HTTPS-соединение.
     Работает до перезагрузки сервера. Когда в консоли появится SSL-SSH-READY, вернитесь сюда
     (SSL-SSH-FAILED — значит, что-то не установилось: посмотрите, что вывела консоль).
EOF
}

# install_key_with_password IP ROUTE — fresh VPS: put our public key into root's authorized_keys.
# The password is read silently from the terminal, passed to ssh via a one-shot askpass and never written to disk.
install_key_with_password() {
  local ip="$1" route="$2" pw askd out
  [ -s "$SSH_KEY.pub" ] || die "Нет $SSH_KEY.pub"
  printf 'Пароль root для %s (ввод не отображается): ' "$ip" >&2
  IFS= read -rs pw </dev/tty || die "Нужен терминал, чтобы ввести пароль"
  echo >&2
  [ -n "$pw" ] || { warn "Пустой пароль"; return 1; }
  askd="$(mktemp -d)"; printf '#!/bin/sh\nprintf "%%s\\n" "$VR_PW"\n' > "$askd/askpass"; chmod 700 "$askd/askpass"
  ssh_setup "$ip" "$route"
  out="$(VR_PW="$pw" SSH_ASKPASS="$askd/askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=none \
    with_timeout 60 ssh "${SSH_OPTS[@]}" -o BatchMode=no -o PubkeyAuthentication=no \
      -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1 "$SSH_DEST" \
      'umask 077; mkdir -p ~/.ssh; k=$(cat); touch ~/.ssh/authorized_keys; grep -qxF "$k" ~/.ssh/authorized_keys || printf "%s\n" "$k" >> ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys; echo KEY_OK' \
      < "$SSH_KEY.pub" 2>&1)"
  rm -rf "$askd"; pw=""
  case "$out" in *KEY_OK*) return 0 ;; esac
  case "$out" in
    *[Ee]xpired*|*"change your password"*)
      warn "Хостер требует сменить пароль при первом входе: зайдите один раз вручную (ssh root@$ip), смените пароль и запустите команду снова" ;;
  esac
  return 1
}

# ---------------------------------------------------------------- daily backup schedule
# A failure here never stops the caller: it warns and returns 1 (install.sh must still show its summary).
sched_id()    { printf '%s' "$VR_HOME" | cksum | cut -d' ' -f1; }
sched_label() { printf 'local.vps-reality.backup.%s' "$(sched_id)"; }   # launchd
sched_task()  { printf 'vps-reality backup %s' "$(sched_id)"; }         # Windows Task Scheduler
sched_cron_drop() { # remove our crontab line, if there is one
  local tag="# vps-reality:$VR_HOME"
  command -v crontab >/dev/null 2>&1 || return 0
  crontab -l 2>/dev/null | grep -qF "$tag" || return 0
  { crontab -l 2>/dev/null | grep -vF "$tag"; } | crontab - 2>/dev/null || true
}
sched_install() { # macOS: launchd (catches up after sleep); Windows (WSL): Task Scheduler (starts WSL itself); Linux: cron
  mkdir -p "$VR_LOGS"
  if is_wsl; then sched_install_wsl; return; fi
  if [ "$OS" = Darwin ]; then
    local label plist; label="$(sched_label)"; plist="$HOME/Library/LaunchAgents/$label.plist"
    mkdir -p "$HOME/Library/LaunchAgents"
    # a job from the first version of these scripts (fixed label) for this same folder would make a second daily copy
    local legacy="$HOME/Library/LaunchAgents/local.vps-reality.backup.plist"
    if [ -f "$legacy" ] && grep -qF "$VR_HOME/backup.sh" "$legacy"; then
      launchctl bootout "gui/$(id -u)/local.vps-reality.backup" >/dev/null 2>&1 || true; rm -f "$legacy"
    fi
    cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$VR_HOME/backup.sh</string><string>--quiet</string></array>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>13</integer><key>Minute</key><integer>17</integer></dict>
  <key>StandardOutPath</key><string>$VR_LOGS/backup.log</string>
  <key>StandardErrorPath</key><string>$VR_LOGS/backup.log</string>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
EOF
    chmod 644 "$plist"
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
    if ! launchctl bootstrap "gui/$(id -u)" "$plist"; then
      warn "launchd не принял задачу — ежедневная копия не включена. Повторить: $VR_HOME/backup.sh --install-schedule"; return 1
    fi
    ok "Ежедневная копия включена: в 13:17 (если компьютер спал — после пробуждения). Журнал: $VR_LOGS/backup.log"
  else
    if ! command -v crontab >/dev/null 2>&1; then
      warn "На компьютере нет cron — ежедневная копия не включена. Поставьте cron (на Debian/Ubuntu: sudo apt install cron) и запустите $VR_HOME/backup.sh --install-schedule. А пока копию можно снимать вручную: $VR_HOME/backup.sh"
      return 1
    fi
    local tag="# vps-reality:$VR_HOME" line
    line="17 13 * * * /bin/bash '$VR_HOME/backup.sh' --quiet >> '$VR_LOGS/backup.log' 2>&1 $tag"
    if ! { crontab -l 2>/dev/null | grep -vF "$tag"; echo "$line"; } | crontab -; then
      warn "cron не принял задачу — ежедневная копия не включена. Повторить: $VR_HOME/backup.sh --install-schedule"; return 1
    fi
    ok "Ежедневная копия включена: cron, в 13:17. Журнал: $VR_LOGS/backup.log"
  fi
}
sched_install_wsl() { # cron inside WSL would fire only while WSL happens to run: Windows Task Scheduler starts it instead
  local distro="${WSL_DISTRO_NAME:-}" args
  if [ -z "$distro" ]; then
    warn "Не удалось узнать имя дистрибутива WSL — ежедневная копия не включена. Снимайте копию вручную: $VR_HOME/backup.sh"; return 1
  fi
  args="-d \"$distro\" -u \"$(id -un)\" -- /bin/bash \"$VR_HOME/backup.sh\" --quiet"
  if ! win_ps "\$ErrorActionPreference = 'Stop'
\$a = New-ScheduledTaskAction -Execute 'wsl.exe' -Argument $(ps_quote "$args")
\$t = New-ScheduledTaskTrigger -Daily -At '13:17'
\$s = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
Register-ScheduledTask -TaskName $(ps_quote "$(sched_task)") -Action \$a -Trigger \$t -Settings \$s -Description $(ps_quote "VPN server backup: $VR_HOME") -Force | Out-Null" >/dev/null 2>&1; then
    warn "Планировщик заданий Windows не принял задачу — ежедневная копия не включена. Снимайте копию вручную: $VR_HOME/backup.sh"
    return 1
  fi
  sched_cron_drop   # a cron line from an earlier install would make a second copy whenever WSL happens to run
  ok "Ежедневная копия включена: Планировщик заданий Windows, в 13:17 (если компьютер был выключен — после включения). Журнал: $VR_LOGS/backup.log"
}
sched_uninstall() {
  if is_wsl; then
    win_ps "Unregister-ScheduledTask -TaskName $(ps_quote "$(sched_task)") -Confirm:\$false -ErrorAction SilentlyContinue" >/dev/null 2>&1 || true
    sched_cron_drop
  elif [ "$OS" = Darwin ]; then
    local label; label="$(sched_label)"
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/LaunchAgents/$label.plist"
  else
    sched_cron_drop
  fi
  ok "Ежедневная копия выключена"
}
