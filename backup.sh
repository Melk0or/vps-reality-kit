#!/bin/bash
# Резервная копия VPN-сервера в backups/<дата_время>/ рядом с этим скриптом (хранятся последние 14).
#   backup.sh                       снять копию сейчас
#   backup.sh --quiet               режим для расписания: уведомление только при ошибке
#   backup.sh --install-schedule    включить ежедневную копию (macOS — launchd, Linux — cron; в 13:17)
#   backup.sh --uninstall-schedule  выключить ежедневную копию
set -u
umask 077
VR_HOME="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$VR_HOME/lib/common.sh"
KEEP=14; QUIET=0

case "${1:-}" in
  --install-schedule)   sched_install; exit $? ;;
  --uninstall-schedule) sched_uninstall; exit 0 ;;
  --quiet) QUIET=1 ;;
  "") ;;
  -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "Неизвестный аргумент $1 (см. backup.sh --help)" ;;
esac

fail() { if [ "$QUIET" = 1 ]; then notify "VPN-сервер: копия не снята" "$1"; fi; die "$1"; }

if [ "$QUIET" = 1 ]; then   # the schedule (launchd, cron, Windows Task Scheduler): everything goes to the log
  mkdir -p "$VR_LOGS"; exec >>"$VR_LOGS/backup.log" 2>&1
  log "---- backup.sh --quiet"
fi
load_config
mkdir -p "$VR_BACKUPS" "$VR_ARTIFACTS" "$VR_LOGS"

if ! pick_route "$SERVER_IP" direct proxy-self tls; then
  [ "$PROBE_HOSTKEY" = 1 ] && fail "SSH-ключ сервера $SERVER_IP не совпал с запомненным — копию не снимаю (переустановка или подмена?)"
  fail "Нет SSH до $SERVER_IP: ни напрямую$(gost_on && printf ', ни через GOST (%s)' "$LOCAL_GOST_PROXY"). Сервер работает?"
fi
log "SSH до $SERVER_IP: маршрут $SSH_ROUTE"

ts="$(date '+%Y-%m-%d_%H%M%S')"
dest="$VR_BACKUPS/$ts"; tmp="$VR_BACKUPS/.partial-$ts"
trap 'rm -rf "$tmp" "$VR_ARTIFACTS/.caddy.part" "$VR_ARTIFACTS/.inst.part"' EXIT
mkdir -p "$tmp"
vssh_t 900 "GOST_ENABLED=$GOST_ENABLED bash -s" < "$VR_LIB/remote_backup.sh" > "$tmp/stream.tgz" || fail "Снимок с сервера не получен"
tar -xzf "$tmp/stream.tgz" -C "$tmp" 2>/dev/null || fail "Архив снимка повреждён"
rm -f "$tmp/stream.tgz"
sums_ok "$tmp" || fail "Контрольные суммы снимка не сошлись"
if command -v sqlite3 >/dev/null 2>&1; then
  [ "$(sqlite3 "file:$tmp/x-ui/x-ui.db?immutable=1" 'PRAGMA integrity_check;' 2>/dev/null)" = ok ] || fail "База 3X-UI в снимке повреждена"
fi

# Stored once per version: the pinned 3X-UI installer and — only for servers on their own Caddy build
# (certificates via a DNS API module) — that build, because a stock Caddy could not read their Caddyfile.
sha="$(meta_get CADDY_SHA256 "$tmp/meta.env")"; xv="$(meta_get XUI_VERSION "$tmp/meta.env")"
if [ "$(meta_get CADDY_CUSTOM "$tmp/meta.env")" = yes ] && [ -n "$sha" ] && [ ! -s "$VR_ARTIFACTS/caddy-$sha" ]; then
  log "Сохраняю сборку Caddy сервера (≈20 МБ, один раз на версию)…"
  if vssh_t 1800 'gzip -1 -c "$(readlink -f /usr/bin/caddy)"' | gunzip -c > "$VR_ARTIFACTS/.caddy.part" \
     && [ "$(sha256_of "$VR_ARTIFACTS/.caddy.part")" = "$sha" ]; then
    chmod 700 "$VR_ARTIFACTS/.caddy.part"; mv "$VR_ARTIFACTS/.caddy.part" "$VR_ARTIFACTS/caddy-$sha"
  else
    warn "Не удалось сохранить сборку Caddy — без неё new-server не сработает. Повторю при следующей копии."
  fi
fi
if [ -n "$xv" ] && [ ! -s "$VR_ARTIFACTS/x-ui-install-$xv.sh" ]; then
  url="https://raw.githubusercontent.com/MHSanaei/3x-ui/$xv/install.sh"
  if curl --noproxy '*' -fsSL --max-time 60 -o "$VR_ARTIFACTS/.inst.part" "$url" 2>/dev/null \
     || { [ -n "$LOCAL_GOST_PROXY" ] && curl -fsSL --max-time 60 -x "http://$LOCAL_GOST_PROXY" -o "$VR_ARTIFACTS/.inst.part" "$url" 2>/dev/null; }; then
    mv "$VR_ARTIFACTS/.inst.part" "$VR_ARTIFACTS/x-ui-install-$xv.sh"
  else
    warn "Не удалось сохранить install.sh 3X-UI $xv (при восстановлении скачается с GitHub)"
  fi
fi

chmod -R go-rwx "$tmp"
mv "$tmp" "$dest" || fail "Не удалось сохранить копию в $dest"
trap - EXIT
ln -sfn "$ts" "$VR_BACKUPS/latest"
ls -1d "$VR_BACKUPS"/20??-??-??_?????? 2>/dev/null | sort -r | tail -n +$((KEEP + 1)) | while IFS= read -r d; do rm -rf "$d"; done

ok "Копия $ts: клиентов $(meta_get CLIENTS "$dest/meta.env"), $(du -sh "$dest" | cut -f1 | tr -d ' '); хранятся последние $KEEP"
sip="$(meta_get SERVER_IPV4 "$dest/meta.env")"
if [ -n "$sip" ] && [ "$sip" != "$SERVER_IP" ]; then warn "На сервере IP $sip, а в config.env записан $SERVER_IP"; fi
exit 0
