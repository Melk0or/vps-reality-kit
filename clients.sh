#!/bin/bash
# Люди на VPN-сервере: у каждого своя ссылка на подписку.
#   ./clients.sh               меню: добавить людей, показать всех и их ссылки
#   ./clients.sh add <имя>…    добавить людей (латиница, цифры, точка, дефис, подчёркивание)
#   ./clients.sh list          показать всех и их ссылки
# Убрать человека, выключить его или поставить лимит — в панели 3X-UI (адрес и пароль — private/panel.txt).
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

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
case "${1:-}" in -h|--help|help) usage 0 ;; esac
load_config
mkdir -p "$VR_PRIVATE"; chmod 700 "$VR_PRIVATE"

connect() {
  if [ -n "${SSH_ROUTE:-}" ]; then return 0; fi
  TARGET_IP="$SERVER_IP"; ROUTES="direct proxy-self tls"
  ssh_to_known_server "$SERVER_IP" || die "Нет SSH до $SERVER_IP"
}
remote() { # list | add NAME... — names are checked before they get here
  connect
  cat "$VR_LIB/server_lib.sh" "$VR_LIB/remote_clients.sh" | vssh_t 180 "$(remote_env); bash -s $*"
}
valid_name() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_.-]{1,32}$'; }

show() { # the server's C| lines -> a table on screen and private/clients.txt
  local out="$1" n=0 tag name on link
  : > "$VR_PRIVATE/clients.txt.new"
  while IFS='|' read -r tag name on link; do
    [ "$tag" = C ] || continue
    n=$((n + 1))
    printf '%-16s %s\n' "$name" "$link" >> "$VR_PRIVATE/clients.txt.new"
    if [ "$on" = on ]; then printf '  %s%-16s%s %s\n' "$C_B" "$name" "$C_0" "$link"
    else printf '  %s%-16s%s %s %s(выключен в панели)%s\n' "$C_D" "$name" "$C_0" "$link" "$C_D" "$C_0"; fi
  done <<EOF
$out
EOF
  mv -f "$VR_PRIVATE/clients.txt.new" "$VR_PRIVATE/clients.txt"; chmod 600 "$VR_PRIVATE/clients.txt"
  if [ "$n" = 0 ]; then log "Людей пока нет. Добавить: ./clients.sh add <имя>"; fi
}

do_list() {
  local out
  out="$(remote list)" || die "Не удалось получить список с сервера"
  hdr "Люди и их ссылки на подписку"
  show "$out"
}

do_add() { # NAME...
  local n names="" seen=" " bad="" out tag name rest
  for n in "$@"; do
    if ! valid_name "$n"; then bad="$bad $n"; continue; fi
    case "$seen" in *" $n "*) continue ;; esac
    seen="$seen$n "; names="$names $n"
  done
  [ -z "$bad" ] || die "Не подходят:$bad — только латиница, цифры, точка, дефис, подчёркивание (до 32 знаков)"
  names="${names# }"; [ -n "$names" ] || die "Кого добавить? Например: ./clients.sh add mama papa"
  hdr "Добавляю: $names"
  # shellcheck disable=SC2086
  out="$(remote add $names)" || die "Не удалось добавить (причина выше)"
  while IFS='|' read -r tag name rest; do
    case "$tag" in A) ok "добавлен(а): $name" ;; E) warn "$name уже есть — оставил как было" ;; esac
  done <<EOF
$out
EOF
  hdr "Люди и их ссылки на подписку"
  show "$out"
  cat <<'EOF'

  Отправьте каждому его ссылку. В приложении — «Добавить подписку»
  и вставить ссылку целиком. Ещё проще: открыть ссылку в браузере телефона —
  на вкладке «Приложения» есть кнопки «Добавить». Список — в private/clients.txt.
EOF
  if "$VR_HOME/backup.sh" >/dev/null 2>&1; then ok "Снята свежая копия сервера — новые люди в ней есть"
  else warn "Свежую копию снимите позже: ./backup.sh (иначе при восстановлении новых людей не будет)"; fi
}

ask_names() {
  local names
  ui_input NAMES "Кого добавить? Имена латиницей, через пробел" ""
  names="$NAMES"
  [ -n "$names" ] || { warn "Никого не добавил"; return 0; }
  # shellcheck disable=SC2086
  do_add $names
}

case "${1:-}" in
  list) do_list ;;
  add)  shift; if [ $# -gt 0 ]; then do_add "$@"; else ui_splash clients; ask_names; fi ;;
  "")
    ui_splash clients
    while :; do
      ui_choose ACT "Что сделать?" add \
        "add|Добавить людей|у каждого будет своя ссылка на подписку" \
        "list|Показать всех|и их ссылки на подписку" \
        "quit|Выйти"
      case "$ACT" in add) ask_names ;; list) do_list ;; *) break ;; esac
      if [ -n "${INSTALL_ACT+x}" ]; then break; fi   # an answer given in advance: one round only
      echo
    done ;;
  *) usage 1 ;;
esac
