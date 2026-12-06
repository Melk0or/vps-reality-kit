#!/bin/bash
# Прокси на VPN-сервере — готовые программы в Docker, отдельно от VPN:
#   GOST     прокси для компьютера: браузер, программы, консоль. Ходит через WebSocket + TLS на своём порту;
#            на компьютере нужен клиент GOST — его запускает private/gost-client.sh (Docker).
#   MTProto  прокси для Telegram (mtg): притворяется TLS-сайтом вашего домена подписки; людям — одна ссылка.
#
#   ./proxy.sh                          меню
#   ./proxy.sh list                     что стоит и как подключиться
#   ./proxy.sh add gost|mtproto [порт]  поставить
#   ./proxy.sh remove gost|mtproto      убрать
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

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
case "${1:-}" in -h|--help|help) usage 0 ;; esac
load_config
mkdir -p "$VR_PRIVATE"; chmod 700 "$VR_PRIVATE"
PROXY_ENV=""; PLINES=""
trap '[ -z "$PLINES" ] || rm -f "$PLINES"' EXIT

connect() {
  if [ -n "${SSH_ROUTE:-}" ]; then return 0; fi
  TARGET_IP="$SERVER_IP"; ROUTES="direct proxy-self tls"
  ssh_to_known_server "$SERVER_IP" || die "Нет SSH до $SERVER_IP"
}
run_remote() { # ARGS... — progress on screen, the P| lines into $PLINES; the server's exit code
  local line
  connect
  [ -n "$PLINES" ] || PLINES="$(mktemp "${TMPDIR:-/tmp}/vr-proxy.XXXXXX")" || die "mktemp"
  : > "$PLINES"
  # secrets (PROXY_ENV) travel inside the script on stdin, never on a command line
  { printf '%s\n' "$PROXY_ENV"; cat "$VR_LIB/server_lib.sh" "$VR_LIB/remote_proxy.sh"; } \
    | vssh_t 900 "$(remote_env); bash -s $*" \
    | while IFS= read -r line; do case "$line" in P\|*) printf '%s\n' "$line" >> "$PLINES" ;; *) rline "$line" ;; esac; done
  return "${PIPESTATUS[1]}"
}
show() { # $PLINES -> on screen and private/proxies.txt
  local tag kind port st conn n=0 state
  : > "$VR_PRIVATE/proxies.txt.new"
  while IFS='|' read -r tag kind port st conn; do
    [ "$tag" = P ] || continue
    n=$((n + 1)); state="работает"; [ "$st" = running ] || state="ОСТАНОВЛЕН"
    case "$kind" in
      gost)
        printf '  %sGOST%s — прокси для компьютера, порт %s, %s\n    клиенту GOST: -F "%s"\n' "$C_B" "$C_0" "$port" "$state" "$conn"
        printf 'GOST     -F "%s"\n' "$conn" >> "$VR_PRIVATE/proxies.txt.new" ;;
      mtproto)
        printf '  %sMTProto%s — прокси для Telegram, порт %s, %s\n    ссылка: %s\n    или:    %s\n' "$C_B" "$C_0" "$port" "$state" "$conn" "${conn/tg:\/\/proxy/https://t.me/proxy}"
        printf 'MTProto  %s\n' "$conn" >> "$VR_PRIVATE/proxies.txt.new" ;;
      *) printf '  %s, порт %s, %s\n' "$kind" "$port" "$state" ;;
    esac
  done < "$PLINES"
  mv -f "$VR_PRIVATE/proxies.txt.new" "$VR_PRIVATE/proxies.txt"; chmod 600 "$VR_PRIVATE/proxies.txt"
  if [ "$n" = 0 ]; then log "Прокси не стоят. Поставить: ./proxy.sh add gost (компьютер) или ./proxy.sh add mtproto (Telegram)"; fi
}
installed() { [ -n "$PLINES" ] && grep -q "^P|$1|" "$PLINES"; }   # KIND — after a list
fresh_backup() { # after any change, so that a restore brings back exactly what is there now
  if "$VR_HOME/backup.sh" >/dev/null 2>&1; then ok "Снята свежая копия сервера — в ней прокси такие, как сейчас"
  else warn "Свежую копию снимите позже: ./backup.sh (иначе восстановление вернёт прокси, какими они были в прошлой копии)"; fi
}
ask_port() { # VAR "Вопрос" DEFAULT — a port the scheme does not use already
  local __p
  while :; do
    ui_input "$1" "$2" "$3"; eval "__p=\$$1"
    case "$__p" in ''|*[!0-9]*) ui_retry "Нужно число"; unset "INSTALL_$1"; continue ;; esac
    case " 22 80 443 2053 2096 7443 9443 11111 62789 " in *" $__p "*) ui_retry "Порт $__p занят схемой — выберите другой"; unset "INSTALL_$1"; continue ;; esac
    if [ "$__p" -ge 1 ] && [ "$__p" -le 65535 ]; then return 0; fi
    ui_retry "Порт — от 1 до 65535"; unset "INSTALL_$1"
  done
}

do_list() {
  run_remote list || die "Не удалось получить список с сервера"
  hdr "Прокси на сервере"
  show
}

add_gost() { # [PORT] — a port given on the command line goes through the same checks as a typed one
  local port lport
  if [ -n "${1:-}" ]; then INSTALL_GOST_PORT_Q="$1"; fi
  ask_port GOST_PORT_Q "Порт GOST на сервере" 8443; port="$GOST_PORT_Q"
  GOST_USER="g$(rand_hex 5)"; GOST_PASS="$(rand_hex 16)"
  PROXY_ENV="$(printf 'GOST_USER=%q\nGOST_PASS=%q' "$GOST_USER" "$GOST_PASS")"
  hdr "GOST на сервере"
  run_remote add gost "$port" || die "GOST не поставился (причина выше)"
  PROXY_ENV=""
  ask_port GOST_LPORT "Порт прокси на этом компьютере" 8080; lport="$GOST_LPORT"
  cat > "$VR_PRIVATE/gost-client.sh" <<EOF
#!/bin/sh
# Клиент GOST на этом компьютере (нужен Docker): прокси http://127.0.0.1:$lport
docker rm -f gost-client >/dev/null 2>&1
exec docker run -d --name gost-client --restart unless-stopped -p 127.0.0.1:$lport:8080 --dns 1.1.1.1 --dns 77.88.8.8 \\
  gogost/gost:latest -L "http://:8080" -F "http+wss://$GOST_USER:$GOST_PASS@$DOMAIN_SUB:$port"
EOF
  chmod 700 "$VR_PRIVATE/gost-client.sh"
  set_config GOST_ENABLED yes; set_config GOST_PORT "$port"; set_config DOMAIN_GOST ""; set_config LOCAL_GOST_PROXY "127.0.0.1:$lport"
  GOST_ENABLED=yes; GOST_PORT="$port"; DOMAIN_GOST=""; LOCAL_GOST_PROXY="127.0.0.1:$lport"
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    if docker ps -a --format '{{.Names}}' | grep -qx gost-client; then
      warn "Контейнер gost-client на этом компьютере уже есть — не трогаю. Новый клиент: private/gost-client.sh"
    elif port_busy "$lport"; then
      warn "Порт $lport на этом компьютере занят — клиент не запускаю. Скрипт клиента: private/gost-client.sh"
    elif ui_confirm GOST_CLIENT_Q "Запустить клиент GOST на этом компьютере (Docker)?" y; then
      if "$VR_PRIVATE/gost-client.sh" >/dev/null && sleep 3 && local_proxy_ok; then ok "Прокси на компьютере работает: http://127.0.0.1:$lport"
      else warn "Клиент запущен, но прокси пока не отвечает — проверьте через минуту"; fi
    fi
  else
    log "Docker на этом компьютере не найден — клиент GOST запустите позже: private/gost-client.sh"
  fi
  hdr "Прокси на сервере"; show
  fresh_backup
}

add_mtproto() { # [PORT]
  local port
  if [ -n "${1:-}" ]; then INSTALL_MTPROTO_PORT_Q="$1"; fi
  ask_port MTPROTO_PORT_Q "Порт MTProto на сервере" 8444; port="$MTPROTO_PORT_Q"
  hdr "MTProto-прокси для Telegram"
  run_remote add mtproto "$port" || die "MTProto-прокси не поставился (причина выше)"
  hdr "Прокси на сервере"; show
  echo
  printf '  Отправьте ссылку людям: по ней Telegram сам предложит включить прокси.\n  Ссылки — в private/proxies.txt.\n'
  fresh_backup
}

remove_proxy() { # [KIND]
  local kind="${1:-}"
  run_remote list || die "Не удалось получить список с сервера"
  if [ -z "$kind" ]; then
    local -a opts=()
    installed gost && opts+=("gost|GOST|прокси для компьютера")
    installed mtproto && opts+=("mtproto|MTProto|прокси для Telegram")
    [ "${#opts[@]}" -gt 0 ] || { log "Прокси не стоят — убирать нечего"; return 0; }
    ui_choose RM_KIND "Какой прокси убрать?" "${opts[0]%%|*}" "${opts[@]}"; kind="$RM_KIND"
  fi
  installed "$kind" || die "$kind не стоит"
  ui_confirm RM_SURE "Убрать $kind? У всех, кто им пользуется, он перестанет работать" n || { log "Оставил как есть"; return 0; }
  run_remote remove "$kind" || die "Не удалось убрать (причина выше)"
  if [ "$kind" = gost ]; then
    set_config GOST_ENABLED no; set_config LOCAL_GOST_PROXY ""; GOST_ENABLED=no; LOCAL_GOST_PROXY=""
    if command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' | grep -qx gost-client; then
      log "Если контейнер gost-client на этом компьютере запускали для этого прокси, он больше не нужен: docker rm -f gost-client"
    fi
  fi
  hdr "Прокси на сервере"; show
  fresh_backup
}

case "${1:-}" in
  list)   do_list ;;
  add)
    case "${2:-}" in
      gost)    ui_splash proxy; add_gost "${3:-}" ;;
      mtproto) ui_splash proxy; add_mtproto "${3:-}" ;;
      *) die "Что поставить? ./proxy.sh add gost (компьютер) или ./proxy.sh add mtproto (Telegram)" ;;
    esac ;;
  remove) remove_proxy "${2:-}" ;;
  "")
    ui_splash proxy
    while :; do
      ui_choose ACT "Что сделать?" list \
        "list|Показать, что стоит|и как подключиться" \
        "gost|Поставить GOST|прокси для компьютера: браузер, программы, консоль" \
        "mtproto|Поставить MTProto|прокси для Telegram, людям одна ссылка" \
        "remove|Убрать прокси" \
        "quit|Выйти"
      case "$ACT" in
        list) do_list ;; gost) add_gost ;; mtproto) add_mtproto ;; remove) remove_proxy ;; *) break ;;
      esac
      if [ -n "${INSTALL_ACT+x}" ]; then break; fi   # an answer given in advance: one round only
      echo
    done ;;
  *) usage 1 ;;
esac
