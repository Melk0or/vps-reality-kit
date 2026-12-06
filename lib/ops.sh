# shellcheck shell=bash
# Server operations shared by install.sh and restore.sh (sourced after common.sh and dns.sh).
# Globals the caller sets: DRY YES B TARGET_IP ROUTES R_NEW_IP R_SNI R_OLD_SNI R_EXTRA_PORTS R_XUI_VERSION R_XRAY_VERSION
DRY="${DRY:-0}"; YES="${YES:-0}"; B="${B:-}"; TARGET_IP=""; ROUTES=""; KEY_ACCESS=0
R_NEW_IP=""; R_SNI=""; R_OLD_SNI=""; R_EXTRA_PORTS=""; R_XUI_VERSION=""; R_XRAY_VERSION=""

confirm() {
  if [ "$YES" = 1 ] || [ "$DRY" = 1 ]; then return 0; fi
  if declare -F ui_confirm >/dev/null 2>&1; then ui_confirm CONFIRM "$1" n && return 0; die "Отменено"; fi
  local a=""; printf '%s [y/N] ' "$1"; read -r a </dev/tty || die "Нужен терминал для подтверждения (или --yes)"
  case "$a" in y|Y|yes|д|Д|да|Да|ДА) return 0 ;; esac
  die "Отменено"
}
confirm_hard() { # always asks — --yes does not skip it
  if declare -F ui_type_yes >/dev/null 2>&1; then ui_type_yes "$1" && return 0; die "Отменено"; fi
  local a=""; printf '%s\nВведите «да»: ' "$1"; read -r a </dev/tty || die "Нужен терминал для подтверждения"
  case "$a" in да|Да|ДА) return 0 ;; esac
  die "Отменено"
}
press_enter() {
  if declare -F ui_pause >/dev/null 2>&1; then ui_pause "Когда строка в консоли выполнится, нажмите Enter"; return 0; fi
  printf '\nНажмите Enter, когда строка в консоли выполнится (Ctrl+C — отмена)… '; read -r REPLY </dev/tty || die "Нужен терминал"; }
wait_local_proxy() { # up to 3 minutes for the local GOST client to reach a GOST server again
  local i
  [ -n "${LOCAL_GOST_PROXY:-}" ] || return 1
  local_proxy_ok && return 0
  log "Жду, пока GOST на этом компьютере переподключится к серверу (до 3 минут)…"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18; do sleep 10; local_proxy_ok && return 0; done
  return 1
}
server_identity_https() { # IP — our Caddy (behind Xray) answers there with a valid certificate for the subscription domain
  curl --noproxy '*' -sS -o /dev/null --max-time 12 --resolve "$DOMAIN_SUB:443:$1" "https://$DOMAIN_SUB/" 2>/dev/null
}

# ------------------------------------------------------------------ jobs on the server
remote_env() { # one line of non-secret settings for the server scripts
  local xv="$R_XUI_VERSION" yv="$R_XRAY_VERSION"
  if [ -n "$B" ]; then
    [ -n "$xv" ] || xv="$(meta_get XUI_VERSION "$B/meta.env")"
    [ -n "$yv" ] || yv="$(meta_get XRAY_VERSION "$B/meta.env")"
  fi
  printf 'export NEW_IP=%q DOMAIN_SUB=%q DOMAIN_SNI=%q DOMAIN_GOST=%q GOST_ENABLED=%q GOST_PORT=%q XUI_VERSION=%q XRAY_VERSION=%q OLD_SNI=%q EXTRA_UFW_PORTS=%q\n' \
    "$R_NEW_IP" "$DOMAIN_SUB" "${R_SNI:-$DOMAIN_SNI}" "$DOMAIN_GOST" "$GOST_ENABLED" "$GOST_PORT" "$xv" "$yv" "$R_OLD_SNI" "$R_EXTRA_PORTS"
}
upload_stage() { # DIR — becomes /root/vps-restore on the server
  local tgz rc
  tgz="$(mktemp "${TMPDIR:-/tmp}/vr-upload.XXXXXX")" || return 1
  if ! tar_dir "$1" "$tgz"; then rm -f "$tgz"; return 1; fi
  log "Загружаю файлы на сервер ($(du -h "$tgz" | cut -f1 | tr -d ' '))…"
  vssh_t 3600 'rm -rf /root/vps-restore && mkdir -m 700 /root/vps-restore && tar -xzf - -C /root/vps-restore' < "$tgz"; rc=$?
  rm -f "$tgz"
  return $rc
}
remote_cleanup()    { vssh_t 60 'rm -rf /root/vps-restore' >/dev/null 2>&1 || true; }
remote_job_active() { vssh_t 30 'systemctl is-active --quiet vr-restore.service' >/dev/null 2>&1; }

start_remote() { # SCRIPT MODE — run detached under systemd (unit vr-restore): Ctrl+C here or a dropped link do not stop it
  { printf '#!/bin/bash\ncd /root/vps-restore || exit 1\nexec 9>/run/vr-restore.lock\nflock -n 9 || exit 75\nexport HOME=/root LANG=C.UTF-8\n'
    remote_env
    printf 'bash ./%s %s > run.log 2>&1\necho $? > run.rc\n' "$1" "$2"
  } | vssh_t 120 'systemctl is-active --quiet vr-restore.service && exit 75; cd /root/vps-restore && cat > run.sh.new && mv -f run.sh.new run.sh && rm -f run.rc && { systemctl reset-failed vr-restore.service >/dev/null 2>&1 || true; } && systemd-run --quiet --collect --unit=vr-restore /bin/bash /root/vps-restore/run.sh' \
    || return 1
  log "Запущено на сервере (служба vr-restore). Ход работы:"
}
start_or_attach() { # SCRIPT MODE
  start_remote "$1" "$2" && return 0
  if remote_job_active; then warn "Ответ сервера потерялся, но запуск состоялся — подключаюсь к нему"; return 0; fi
  die "Не удалось запустить работу на сервере"
}
FOLLOW_SCRIPT='f=/root/vps-restore/run.log; r=/root/vps-restore/run.rc; n=${SKIP:-0}; dead=0
emit() { [ -f "$f" ] || return 0; c=$(wc -l < "$f"); if [ "$c" -gt "$n" ]; then sed -n "$((n + 1)),${c}p" "$f"; n=$c; fi; }
i=0
while [ "$i" -lt 2700 ]; do
  emit
  if [ -s "$r" ]; then emit; echo "__RC__=$(cat "$r")"; exit 0; fi
  if systemctl is-active --quiet vr-restore.service; then dead=0; else dead=$((dead + 1)); fi
  if [ "$dead" -ge 3 ]; then emit; echo "__RC__=99"; exit 0; fi
  sleep 2; i=$((i + 1))
done
echo "__TIMEOUT__"'
follow_remote() { # streams the server log (reconnecting if needed); returns the server-side exit code (99 = job died)
  local seen=0 rc="" line drops=0 saved got
  while :; do
    got=0
    while IFS= read -r line; do
      case "$line" in
        __RC__=*) rc="${line#__RC__=}" ;;
        __TIMEOUT__) warn "На сервере работа идёт дольше 90 минут — похоже, что-то зависло"; return 1 ;;
        *) rline "$line"; seen=$((seen + 1)); got=1 ;;
      esac
    done < <(printf '%s\n' "$FOLLOW_SCRIPT" | vssh "SKIP=$seen bash -s" 2>/dev/null)
    if [ -n "$rc" ]; then return "$rc"; fi
    if [ "$got" = 1 ]; then drops=0; fi
    drops=$((drops + 1))
    if [ "$drops" -gt 30 ]; then warn "Не удаётся переподключиться к серверу. Работа там могла закончиться — проверьте позже: restore.sh check"; return 1; fi
    warn "Связь с сервером прервалась — переподключаюсь (работа на сервере продолжается)…"
    sleep 10
    saved="$SSH_ROUTE"
    # shellcheck disable=SC2086
    pick_route "$TARGET_IP" $ROUTES || ssh_setup "$TARGET_IP" "$saved"
  done
}
# remote_job SCRIPT MODE STAGE_DIR — run the job on the server and return its exit code.
# If the same job is still running there (Ctrl+C, dropped link) it attaches instead of starting a second one;
# if the same job already finished successfully within the last 6 hours, it reuses that result.
remote_job() {
  local script="$1" mode="$2" stage="$3" st state rest job prc rc
  st="$(vssh_t 30 'a=idle; systemctl is-active --quiet vr-restore.service && a=running; j=""; r=""
    if [ -d /root/vps-restore ]; then
      j=$(grep -oE "remote_[a-z_]+\.sh [a-z-]+" /root/vps-restore/run.sh 2>/dev/null | head -1)
      if [ -s /root/vps-restore/run.rc ] && [ -n "$(find /root/vps-restore/run.rc -mmin -360 2>/dev/null)" ]; then r=$(cat /root/vps-restore/run.rc); fi
    fi
    printf "%s|%s|%s" "$a" "$j" "$r"' 2>/dev/null)"
  state="${st%%|*}"; rest="${st#*|}"; job="${rest%%|*}"; prc="${rest#*|}"
  if [ "$state" = running ]; then
    if [ "$job" = "$script $mode" ]; then
      warn "На сервере уже идёт эта же работа — подключаюсь к ней, новую не начинаю"
      follow_remote; return $?
    fi
    warn "На сервере идёт другая работа (${job:-?}) — показываю её до конца"
    follow_remote; rc=$?
    die "Та работа закончилась с кодом $rc (журнал выше). Запустите команду ещё раз."
  fi
  if [ "$job" = "$script $mode" ] && { [ "$prc" = 0 ] || [ "$prc" = 2 ]; }; then
    log "Эта работа уже закончилась на сервере (код $prc) — доделываю остальное"
    return "$prc"
  fi
  upload_stage "$stage" || die "Не удалось загрузить файлы на сервер"
  start_or_attach "$script" "$mode"
  follow_remote
}
remote_result() { # RC WHAT — 0 ok; 2 done with warnings; otherwise stop
  case "$1" in
    0) return 0 ;;
    2) warn "$2: сделано, но часть самопроверок не прошла (строки FAIL выше) — посмотрите журнал"; return 0 ;;
    99) die "$2: работа на сервере оборвалась (перезагрузка или нехватка памяти?). Журнал выше; запустите команду ещё раз — шаги повторяемы." ;;
    *) die "$2: не удалось (причина выше). Команду можно запустить ещё раз — шаги повторяемы." ;;
  esac
}

# The firewall goes up at the end of a server rebuild under a dead-man timer. A NEW SSH login must work; then disarm it.
ufw_state_cmd='if systemctl is-active --quiet vr-ufw-deadman.timer; then echo TIMER; elif ufw status | grep -q "^Status: active"; then echo ON; else echo OFF; fi'
disarm_cmd="systemctl stop vr-ufw-deadman.timer >/dev/null 2>&1; systemctl reset-failed vr-ufw-deadman.service vr-ufw-deadman.timer >/dev/null 2>&1; $ufw_state_cmd"
confirm_access() { # IP
  local st
  if ! ssh_probe "$1" "$SSH_ROUTE"; then
    warn "Новое SSH-подключение не прошло. Если его отрезал фаервол, он сам выключится через 10 минут после включения — потом запустите: restore.sh check"
    return 1
  fi
  st="$(vssh_t 30 "$disarm_cmd" 2>/dev/null)"
  case "$st" in
    ON)  ok "Новое SSH-подключение при включённом фаерволе работает — страховка снята" ;;
    OFF) rearm_ufw "$1" ;;
    *)   warn "Не удалось снять страховку фаервола (ответ: ${st:-нет}). Через 10 минут после включения он выключится сам — потом: restore.sh check" ;;
  esac
}
rearm_ufw() { # IP — UFW is off (the dead-man fired during a long reconnect): switch it on again under a 5-minute dead-man
  local st
  warn "Фаервол сейчас выключен (сработала страховка). Включаю снова, со страховкой на 5 минут…"
  if ! vssh_t 30 'systemctl stop vr-ufw-deadman.timer >/dev/null 2>&1; systemctl reset-failed vr-ufw-deadman.service vr-ufw-deadman.timer >/dev/null 2>&1; systemd-run --quiet --unit=vr-ufw-deadman --on-active=5min "$(command -v ufw)" disable && ufw --force enable >/dev/null'; then
    warn "Не удалось включить фаервол. Позже: restore.sh check"; return 1
  fi
  sleep 3
  if ssh_probe "$1" "$SSH_ROUTE"; then
    st="$(vssh_t 30 "$disarm_cmd" 2>/dev/null)"
    if [ "$st" = ON ]; then ok "Фаервол включён, SSH работает, страховка снята"; return 0; fi
  fi
  warn "С включённым фаерволом SSH не проходит — он выключится сам через 5 минут. Потом: restore.sh check"
  return 1
}

# ------------------------------------------------------------------ SSH access
ssh_to_known_server() { # IP — a server that has our key: direct → through GOST → SSH-over-TLS via the web console
  local ip="$1"
  pick_route "$ip" direct proxy-self tls && return 0
  hostkey_hint
  if [ -n "${LOCAL_GOST_PROXY:-}" ] && ! local_proxy_ok && wait_local_proxy; then pick_route "$ip" proxy-self && return 0; fi
  [ "$DRY" = 1 ] && return 1
  print_tls_bootstrap
  while :; do
    press_enter
    pick_route "$ip" tls && return 0
    hostkey_hint
    warn "SSH через TLS на $ip:$TLS_SSH_PORT пока не отвечает"
  done
}
connect_new() { # IP — fresh VPS: the only place where an unknown host key is accepted (first contact)
  local rc=0
  SSH_STRICT=accept-new
  connect_new_inner "$1" || rc=$?
  SSH_STRICT=yes
  ssh_setup "$1" "$SSH_ROUTE"      # from here on the key is known: strict checking again
  return $rc
}
connect_new_inner() {
  local ip="$1"
  if pick_route "$ip" direct proxy tls; then ok "SSH по ключу (маршрут: $SSH_ROUTE)"; KEY_ACCESS=1; return 0; fi
  if [ "$PROBE_HOSTKEY" = 1 ]; then  # same address, another key: the server was reinstalled
    if [ "$DRY" = 1 ]; then ok "SSH-ключ сервера на $ip сменился (переустановка) — в обычном режиме забуду старый"; return 0; fi
    log "SSH-ключ сервера на $ip сменился (переустановка) — забываю старый"
    ssh-keygen -R "$ip" -f "$VR_KNOWN_HOSTS" >/dev/null 2>&1 || true
    if pick_route "$ip" direct proxy tls; then ok "SSH по ключу (маршрут: $SSH_ROUTE)"; KEY_ACCESS=1; return 0; fi
  fi
  if [ -n "$PROBE_DENIED_ROUTE" ]; then
    if [ "$DRY" = 1 ]; then
      ssh_setup "$ip" "$PROBE_DENIED_ROUTE"
      ok "Сервер отвечает по SSH (маршрут: $SSH_ROUTE), нашего ключа на нём ещё нет — в обычном режиме спрошу пароль root"; return 0
    fi
    install_key_with_password "$ip" "$PROBE_DENIED_ROUTE" || die "Пароль не подошёл (или хостер запретил вход root по паролю)"
    ssh_probe "$ip" "$PROBE_DENIED_ROUTE" || die "Ключ добавлен, но вход по ключу не работает"
    ok "Ключ установлен (маршрут: $SSH_ROUTE)"; KEY_ACCESS=1; return 0
  fi
  [ "$DRY" = 1 ] && die "SSH до $ip не проходит ни напрямую, ни через GOST (в обычном режиме предложу веб-консоль хостера)"
  print_tls_bootstrap
  while :; do
    press_enter
    if ! tls_port_open "$ip"; then warn "Порт $TLS_SSH_PORT пока не отвечает"; continue; fi
    if ssh_probe "$ip" tls; then ok "SSH через TLS работает"; KEY_ACCESS=1; return 0; fi
    case "$PROBE" in
      denied)
        if install_key_with_password "$ip" tls && ssh_probe "$ip" tls; then ok "Ключ установлен (SSH через TLS)"; KEY_ACCESS=1; return 0; fi
        warn "Пароль не подошёл — попробуйте ещё раз" ;;
      hostkey) PROBE_HOSTKEY=1; hostkey_hint ;;
      *) warn "SSH через TLS не отвечает" ;;
    esac
  done
}
remote_os_check() { # IP [ARCH] — Ubuntu/Debian with systemd; amd64/arm64; the given architecture if any
  local out arch want="${2:-}"
  out="$(vssh_t 40 '. /etc/os-release 2>/dev/null; printf "%s|%s|" "$(dpkg --print-architecture 2>/dev/null)" "${PRETTY_NAME:-?}"; command -v systemctl >/dev/null && command -v apt-get >/dev/null && echo ok' 2>/dev/null)" \
    || die "Не удалось выполнить команду на $1"
  arch="${out%%|*}"
  case "$arch" in amd64|arm64) ;; *) die "Архитектура VPS ${arch:-?} не поддерживается: нужна обычная x86_64 (amd64) или ARM64" ;; esac
  if [ -n "$want" ] && [ "$arch" != "$want" ]; then die "На VPS архитектура $arch, а копия — с сервера $want. Возьмите VPS $want"; fi
  case "$out" in *"|ok") ;; *) die "Нужна Ubuntu или Debian с systemd (на VPS: $(printf '%s' "$out" | cut -d'|' -f2))" ;; esac
  ok "VPS: $(printf '%s' "$out" | cut -d'|' -f2), $arch"
}
copy_hostkey() { # FROM TO — remember the server's host key under its new address as well
  local lines
  lines="$(ssh-keygen -F "$1" -f "$VR_KNOWN_HOSTS" 2>/dev/null | grep -v '^#' | awk -v h="$2" '{ $1 = h; print }')"
  [ -n "$lines" ] || return 0
  ssh-keygen -R "$2" -f "$VR_KNOWN_HOSTS" >/dev/null 2>&1 || true
  printf '%s\n' "$lines" >> "$VR_KNOWN_HOSTS"
}

# ------------------------------------------------------------------ after a change
point_domains() { # IP — the domains (and the spare one) at IP; waits for the main ones unless the user skips it
  local ip="$1"
  hdr "DNS"
  # shellcheck disable=SC2046
  dns_point "$ip" $(dns_names) $DOMAIN_SPARE && return 0
  # shellcheck disable=SC2046
  dns_wait "$ip" $(dns_names) && return 0
  warn "Когда домены будут указывать на $ip, у людей всё заработает после обновления подписки. Проверить: restore.sh check"
  return 1
}
post_checks() { # IP
  local ip="$1" code
  hdr "Проверка с этого компьютера"
  # shellcheck disable=SC2046
  dns_status "$ip" $(dns_names)
  if [ -n "$DOMAIN_SPARE" ] && [ "$(dns_auth_a "$DOMAIN_SPARE")" != "$ip" ]; then
    warn "Запасной домен $DOMAIN_SPARE пока не указывает на сервер — направьте его заранее, тогда смена домена займёт минуту"
  fi
  if gost_on && [ -n "$LOCAL_GOST_PROXY" ]; then
    if wait_local_proxy; then ok "GOST с этого компьютера работает"
    else warn "Клиент GOST на этом компьютере пока не отвечает (если он у вас запущен — перезапустите его)"; fi
  fi
  code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' --max-time 12 --resolve "$DOMAIN_SNI:443:$ip" "https://$DOMAIN_SNI/" 2>/dev/null)"
  if [ "$code" = 200 ]; then ok "Сайт-заглушка через 443 открывается и из этой сети"
  else warn "Из этой сети 443 сервера не открылся (HTTP ${code:-нет ответа}). Если самопроверка на сервере выше прошла — порт режет провайдер этой сети, а не сервер"; fi
}
after_change_backup() {
  if "$VR_HOME/backup.sh" >/dev/null 2>&1; then ok "Снята свежая копия нового состояния"
  else warn "Свежую копию снимите позже: $VR_HOME/backup.sh"; fi
}
