#!/bin/bash
# Аварийное восстановление VPN-сервера.
#   restore.sh new-server <IP>   новая VPS (Ubuntu 22.04+/Debian 12): поднять всё из последней копии
#   restore.sh new-ip <IP>       сервер тот же, хостер выдал ему новый IP
#   restore.sh new-sni [домен]   домен VPN (SNI) заблокирован: перейти на запасной домен
#   restore.sh check             проверить, что всё работает
# Опции: --backup <папка> (по умолчанию последняя копия)   --dry-run (только проверить доступ)   --yes
set -u
umask 077
VR_HOME="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$VR_HOME/lib/common.sh"
# shellcheck source=lib/dns.sh
. "$VR_HOME/lib/dns.sh"
# shellcheck source=lib/ops.sh
. "$VR_HOME/lib/ops.sh"
# shellcheck source=lib/ui.sh
. "$VR_HOME/lib/ui.sh"

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
MODE="${1:-}"
case "$MODE" in
  new-server|new-ip|new-sni|check) shift ;;
  -h|--help|help) usage 0 ;;
  *) usage 1 ;;
esac
ARG=""; BACKUP_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --backup) [ $# -ge 2 ] || die "После --backup нужна папка"; BACKUP_DIR="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) usage 0 ;;
    -*) die "Неизвестная опция $1" ;;
    *) [ -z "$ARG" ] || die "Лишний аргумент $1"; ARG="$1"; shift ;;
  esac
done
load_config
mkdir -p "$VR_LOGS"
LOGFILE="$VR_LOGS/restore-$(date +%Y%m%d-%H%M%S)-$MODE.log"
exec > >(tee -a "$LOGFILE") 2>&1
export UI_LOG="$LOGFILE"
if [ "$MODE" = check ]; then ui_banner restore; else ui_splash restore; fi
STAGE=""
trap '[ -z "$STAGE" ] || rm -rf "$STAGE"' EXIT

stage_new() { STAGE="$(mktemp -d "${TMPDIR:-/tmp}/vr-stage.XXXXXX")" || die "mktemp"; }
stage_scripts() { # the server scripts for new-ip / new-sni
  stage_new
  cp "$VR_LIB/server_lib.sh" "$VR_LIB/remote_provision.sh" "$VR_LIB/subpage-extras.sh" "$STAGE/" || die "Не собрал файлы для сервера"
}
stage_bundle() { # backup + server scripts + artifacts (new-server)
  local xv
  stage_new
  xv="$(meta_get XUI_VERSION "$B/meta.env")"
  mkdir -p "$STAGE/artifacts" && cp -R "$B" "$STAGE/backup" && cp "$VR_LIB/server_lib.sh" "$VR_LIB/remote_provision.sh" "$VR_LIB/subpage-extras.sh" "$STAGE/" \
    || die "Не собрал комплект для сервера"
  if backup_caddy_custom; then cp "$VR_ARTIFACTS/caddy-$(meta_get CADDY_SHA256 "$B/meta.env")" "$STAGE/artifacts/caddy" || die "Нет сборки Caddy"; fi
  if [ -s "$VR_ARTIFACTS/x-ui-install-$xv.sh" ]; then cp "$VR_ARTIFACTS/x-ui-install-$xv.sh" "$STAGE/artifacts/x-ui-install.sh"; fi
}
summary() {
  local base=""; [ -n "$B" ] && base="$(meta_get PANEL_BASE "$B/meta.env")"
  hdr "Готово"
  printf '%s\n' \
    "• Ссылки подписок у всех прежние. Приложения сами подтянут новые настройки при обновлении подписки;" \
    "  чтобы сразу — «Обновить подписку» в приложении." \
    "• Панель 3X-UI: https://$DOMAIN_SUB$base  (логин и пароль прежние)"
  if [ -n "${B:-}" ] && { [ -n "$(meta_get PROXIES "$B/meta.env")" ] || [ -s "$B/gost/cmd.json" ]; }; then echo "• Прокси — как были, с прежними параметрами (./proxy.sh list)"; fi
  echo "• Журнал этого запуска: $LOGFILE"
}

# ------------------------------------------------------------------ modes
mode_new_server() {
  local ip="$ARG" sha rc
  is_ipv4 "$ip" || die "Укажите IPv4 новой VPS: restore.sh new-server 1.2.3.4"
  resolve_backup "$BACKUP_DIR"
  if [ "$ip" = "$SERVER_IP" ]; then
    # same address as the current server: only a reinstalled server (new host key) may be overwritten
    if pick_route "$ip" direct proxy-self; then
      die "На $ip отвечает ваш нынешний сервер с прежним SSH-ключом — он не переустановлен, и new-server затёр бы его свежие данные копией. Проверка: restore.sh check. Если сервер переустановили, ключ сменится и команда пройдёт."
    fi
  elif [ "$DRY" = 0 ] && [ -z "$BACKUP_DIR" ] && pick_route "$SERVER_IP" direct proxy-self; then
    log "Старый сервер $SERVER_IP ещё отвечает — сначала снимаю с него свежую копию"
    if "$VR_HOME/backup.sh"; then resolve_backup ""; else warn "Свежая копия не получилась — беру $(basename "$B")"; fi
  fi
  if backup_caddy_custom; then   # a server on its own Caddy build (certificates via a DNS API): that build is needed
    sha="$(meta_get CADDY_SHA256 "$B/meta.env")"
    [ -n "$sha" ] && [ -s "$VR_ARTIFACTS/caddy-$sha" ] \
      || die "Сервер работал на своей сборке Caddy, а её копии нет ($VR_ARTIFACTS/caddy-${sha:-?}). Её сохраняет backup.sh, пока сервер жив"
  fi
  hdr "Восстановление на новую VPS $ip"
  log "Копия: $(basename "$B") (снята $(meta_get BACKUP_TS "$B/meta.env")), клиентов: $(meta_get CLIENTS "$B/meta.env")"
  log "Порядок: пакеты → $(gost_on && printf 'GOST :%s → ' "$GOST_PORT")Caddy и сайт-заглушка → 3X-UI $(meta_get XUI_VERSION "$B/meta.env") + Xray $(meta_get XRAY_VERSION "$B/meta.env") → фаервол → самопроверка → DNS"
  confirm "Восстановить сервер на $ip?"
  # a different address = a new machine with a new host key: forget whatever was known for it
  if [ "$DRY" = 0 ] && [ "$ip" != "$SERVER_IP" ]; then ssh-keygen -R "$ip" -f "$VR_KNOWN_HOSTS" >/dev/null 2>&1 || true; fi
  HKA=""; TARGET_IP="$ip"; ROUTES="direct proxy proxy-self tls"
  connect_new "$ip"
  if [ "$KEY_ACCESS" = 1 ]; then remote_os_check "$ip" "$(meta_get ARCH "$B/meta.env")"; fi
  if [ "$DRY" = 1 ]; then
    hdr "DNS сейчас"
    # shellcheck disable=SC2046
    dns_status "$ip" $(dns_names)
    ok "Проверка доступа пройдена. В режиме --dry-run больше ничего не делаю."; return 0
  fi
  R_NEW_IP="$ip"; R_EXTRA_PORTS=""
  if [ "$SSH_ROUTE" = tls ]; then R_EXTRA_PORTS="$TLS_SSH_PORT"; fi
  stage_bundle
  remote_job remote_provision.sh new-server "$STAGE"; rc=$?
  confirm_access "$ip"
  remote_result "$rc" "Восстановление"
  remote_cleanup
  set_config SERVER_IP "$ip"; SERVER_IP="$ip"
  point_domains "$ip" || true
  post_checks "$ip"
  after_change_backup
  summary
  echo "• Старый сервер выключите через сутки, когда у всех обновятся подписки."
  if [ "$SSH_ROUTE" = tls ]; then echo "• SSH через TLS (порт $TLS_SSH_PORT) живёт до перезагрузки сервера; после неё закройте порт: ufw delete allow $TLS_SSH_PORT/tcp"; fi
}

mode_new_ip() {
  local ip="$ARG" old="$SERVER_IP" names rc
  is_ipv4 "$ip" || die "Укажите новый IPv4: restore.sh new-ip 1.2.3.4"
  [ "$ip" != "$old" ] || die "Это и так текущий IP ($old)"
  if [ -f "$VR_BACKUPS/latest/meta.env" ]; then B="$(cd "$VR_BACKUPS/latest" && pwd -P)"; fi
  names="$(dns_names)"
  hdr "Тот же сервер, новый IP: $old → $ip"
  confirm "Перевести домены ($names${DOMAIN_SPARE:+ $DOMAIN_SPARE}) и адрес в ссылках подписок на $ip?"
  HKA="$old"   # demand the known host key of this server: a typo in the IP cannot send the setup elsewhere
  TARGET_IP="$ip"; ROUTES="direct proxy-self tls"
  if ! pick_route "$ip" direct tls; then
    [ "$PROBE_HOSTKEY" = 1 ] && die "На $ip отвечает другой сервер: его SSH-ключ не совпал с ключом вашего. DNS не трогаю — проверьте IP."
    if server_identity_https "$ip"; then
      ok "По HTTPS на $ip отвечает ваш сервер (сертификат $DOMAIN_SUB подлинный)"
      [ "$DRY" = 1 ] && { ok "Проверка пройдена: в обычном режиме переведу DNS и зайду через GOST."; return 0; }
    else
      [ "$DRY" = 1 ] && die "До $ip не проходят ни SSH, ни HTTPS — в обычном режиме спрошу, переводить ли DNS вслепую"
      warn "Не могу убедиться, что $ip — ваш сервер: ни SSH, ни HTTPS из этой сети туда не проходят."
      confirm_hard "Всё равно перевести домены на $ip? При опечатке в IP VPN перестанет работать, пока не запустите new-ip с правильным адресом."
    fi
    # the way in through GOST needs the GOST domain at the new address first
    hdr "DNS"
    # shellcheck disable=SC2086
    dns_point "$ip" $names $DOMAIN_SPARE || true
    if gost_on; then dns_wait "$ip" "$(gost_host)" || true; fi
    ssh_to_known_server "$ip" || die "Нет SSH до $ip"
  fi
  ok "SSH: это тот же сервер (ключ совпал), маршрут: $SSH_ROUTE"
  if [ "$DRY" = 1 ]; then ok "Проверка доступа пройдена. В режиме --dry-run больше ничего не делаю."; return 0; fi
  R_NEW_IP="$ip"
  stage_scripts
  remote_job remote_provision.sh new-ip "$STAGE"; rc=$?
  remote_result "$rc" "Смена IP"
  remote_cleanup
  copy_hostkey "$old" "$ip"; HKA=""
  set_config SERVER_IP "$ip"; SERVER_IP="$ip"
  point_domains "$ip" || true
  post_checks "$ip"
  after_change_backup
  summary
}

mode_new_sni() {
  local new="${ARG:-$DOMAIN_SPARE}" old="$DOMAIN_SNI" rc
  [ -n "$new" ] || die "Нет запасного домена. Заведите его, направьте на сервер $SERVER_IP и запустите: restore.sh new-sni <домен>"
  new="$(norm_domain "$new")"
  case "$new" in *.*) ;; *) if [ "$DNS_PROVIDER" = duckdns ]; then new="$new.duckdns.org"; fi ;; esac
  is_fqdn "$new" || die "Это не имя домена: $new"
  [ "$new" != "$old" ] || die "$new и так текущий домен VPN"
  if [ "$new" = "$DOMAIN_SUB" ] || [ "$new" = "$DOMAIN_GOST" ]; then die "$new уже занят под подписку или GOST — нужен отдельный домен"; fi
  if [ -f "$VR_BACKUPS/latest/meta.env" ]; then B="$(cd "$VR_BACKUPS/latest" && pwd -P)"; fi
  hdr "Смена домена VPN (SNI): $old → $new"
  confirm "Перевести Reality и сайт-заглушку на $new?"
  TARGET_IP="$SERVER_IP"; ROUTES="direct proxy-self tls"
  ssh_to_known_server "$SERVER_IP" || die "Нет SSH до $SERVER_IP"
  ok "SSH: маршрут $SSH_ROUTE"
  if [ "$DRY" = 1 ]; then
    dns_status "$SERVER_IP" "$new"
    ok "Проверка доступа пройдена. В режиме --dry-run больше ничего не делаю."; return 0
  fi
  # Let's Encrypt checks the new domain before issuing its certificate: it must point here first
  hdr "DNS для $new"
  if ! dns_point "$SERVER_IP" "$new"; then
    dns_wait "$SERVER_IP" "$new" || die "Пока $new не указывает на $SERVER_IP, сертификат для него не выпустить. Поправьте DNS и запустите команду ещё раз"
  fi
  R_NEW_IP="$SERVER_IP"; R_SNI="$new"; R_OLD_SNI="$old"
  stage_scripts
  remote_job remote_provision.sh new-sni "$STAGE"; rc=$?
  remote_result "$rc" "Смена домена"
  remote_cleanup
  set_config DOMAIN_SNI "$new"
  set_config BURNED_SNI "$(printf '%s %s' "$BURNED_SNI" "$old" | sed 's/^ *//')"
  if [ "$new" = "$DOMAIN_SPARE" ]; then set_config DOMAIN_SPARE ""; DOMAIN_SPARE=""; fi
  DOMAIN_SNI="$new"; R_SNI=""
  post_checks "$SERVER_IP"
  after_change_backup
  summary
  echo "• Заведите новый запасной домен, направьте его на $SERVER_IP и впишите в $VR_CONFIG (строка DOMAIN_SPARE=домен)."
}

mode_check() {
  hdr "Проверка сервера $SERVER_IP"
  TARGET_IP="$SERVER_IP"; ROUTES="direct proxy-self tls"
  ssh_to_known_server "$SERVER_IP" || die "Нет SSH до $SERVER_IP"
  ok "SSH: маршрут $SSH_ROUTE"
  if [ -f "$VR_BACKUPS/latest/meta.env" ]; then B="$(cd "$VR_BACKUPS/latest" && pwd -P)"; fi
  if remote_job_active; then warn "На сервере сейчас идёт работа (служба vr-restore) — проверка может показать промежуточное состояние"; fi
  cat "$VR_LIB/server_lib.sh" "$VR_LIB/remote_provision.sh" | vssh_t 180 "$(remote_env); bash -s check" || warn "На сервере есть проблемы (строки FAIL выше)"
  post_checks "$SERVER_IP"
}

case "$MODE" in
  new-server) mode_new_server ;;
  new-ip)     mode_new_ip ;;
  new-sni)    mode_new_sni ;;
  check)      mode_check ;;
esac
