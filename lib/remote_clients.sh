#!/bin/bash
# Runs ON THE SERVER as root (clients.sh pipes it in together with server_lib.sh): the people of the VPN, i.e. the
# clients of the REALITY inbound in 3X-UI. Output is one line per item, for clients.sh to read:
#   list            C|<name>|<on|off>|<subscription link>
#   add <name>...   A|<name> (added) or E|<name> (already there) for each, then the list
# Removing people, limits and expiry dates are for the panel.
MODE="${1:?usage: remote_clients.sh list|add <name>...}"; shift || true

sub_link() { # SUBID — what the panel itself gives out as the subscription link
  local uri; uri="$(xset subURI)"
  if [ -z "$uri" ]; then uri="https://$DOMAIN_SUB/$(xset subPath | sed 's#^/##')"; fi
  printf '%s/%s' "${uri%/}" "$1"
}
clients_list() {
  local name on sid
  sqlite3 -separator '|' "$XDB" "select email, enable, ifnull(sub_id,'') from clients order by id;" 2>/dev/null \
  | while IFS='|' read -r name on sid; do
      [ -n "$name" ] || continue
      if [ "$on" = 1 ]; then on=on; else on=off; fi
      printf 'C|%s|%s|%s\n' "$name" "$on" "$(sub_link "$sid")"
    done
}
clients_add() {
  local iid name uuid subid body r
  iid="$(reality_inbound_id)"
  [ -n "$iid" ] || fail "на сервере нет подключения VLESS + Reality — сначала установка (install.sh)"
  for name in "$@"; do
    printf '%s' "$name" | grep -Eq '^[A-Za-z0-9_.-]{1,32}$' || fail "имя «${name}» не подходит: латиница, цифры, точка, дефис, подчёркивание"
  done
  xui_api_url
  xui_token
  for name in "$@"; do
    if api "$API/clients/get/$name" | jq -e '.success == true and .obj != null' >/dev/null 2>&1; then echo "E|$name"; continue; fi
    uuid="$(cat /proc/sys/kernel/random/uuid)"; subid="$(openssl rand -hex 8)"
    body="$(jq -cn --arg e "$name" --arg u "$uuid" --arg s "$subid" --argjson iid "$iid" \
      '{client:{email:$e,id:$u,flow:"xtls-rprx-vision",subId:$s,enable:true,limitIp:0,totalGB:0,expiryTime:0,tgId:0,comment:"",reset:0},inboundIds:[$iid]}')"
    r="$(apij "$API/clients/add" "$body")"; need_ok "$r" "3X-UI не добавил «${name}»"
    echo "A|$name"
  done
  xui_tokens_drop
  # the subscription page gets its extra apps as soon as there is someone to show it for
  if [ -x "$XUI_EXTRAS" ]; then "$XUI_EXTRAS" || true; fi
}

case "$MODE" in
  list) clients_list ;;
  add)  [ $# -gt 0 ] || fail "кого добавить?"; clients_add "$@"; clients_list ;;
  *)    fail "неизвестный режим $MODE" ;;
esac
