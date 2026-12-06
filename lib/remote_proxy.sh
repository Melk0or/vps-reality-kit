#!/bin/bash
# Runs ON THE SERVER as root (proxy.sh pipes it in together with server_lib.sh): ready-made proxies in Docker, apart
# from the VPN. Each is a container vr-proxy-<kind> labelled vps-reality.proxy=<kind>; backup.sh saves any such
# container and restore.sh recreates it as it was. Output lines for proxy.sh:
#   list                  P|<kind>|<host port>|<running|stopped>|<how to connect>
#   add gost <port>       GOST — HTTP proxy over WebSocket + TLS (login and password in GOST_USER / GOST_PASS)
#   add mtproto <port>    mtg — MTProto proxy for Telegram, disguised as TLS of the subscription domain
#   remove <kind>
MODE="${1:?usage: remote_proxy.sh list | add gost|mtproto <port> | remove <kind>}"; shift || true
GOST_IMAGE=gogost/gost:latest
MTG_IMAGE=nineseconds/mtg:2

connect_string() { # NAME KIND PORT — what a client needs; the secrets are in the container's own arguments
  local cmd
  cmd="$(docker inspect "$1" 2>/dev/null | jq -r '.[0].Config.Cmd // [] | join(" ")' 2>/dev/null || true)"
  case "$2" in
    gost)    printf '%s' "$cmd" | grep -oE 'http\+wss://[^@ ]+@' | head -1 | sed "s#@\$#@$DOMAIN_SUB:$3#" ;;
    mtproto) printf 'tg://proxy?server=%s&port=%s&secret=%s' "$DOMAIN_SUB" "$3" "${cmd##* }" ;;
    *)       printf '%s' "$cmd" ;;
  esac
}
proxy_list() {
  local c k p st
  for c in $(proxy_containers); do
    k="$(proxy_kind "$c")"; p="$(proxy_ports "$c" | head -1)"; p="${p%/*}"
    if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ]; then st=running; else st=stopped; fi
    printf 'P|%s|%s|%s|%s\n' "${k:-?}" "$p" "$st" "$(connect_string "$c" "$k" "$p")"
  done
}
proxy_of_kind() { # KIND — the existing container of that kind, if any
  local c
  for c in $(proxy_containers); do if [ "$(proxy_kind "$c")" = "$1" ]; then printf '%s' "$c"; return 0; fi; done
  return 1
}
proxy_start() { # KIND PORT CONTAINER_PORT IMAGE ARG... — (re)create vr-proxy-KIND and open its port
  local kind="$1" port="$2" cport="$3" img="$4" name="vr-proxy-$1"; shift 4
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 \
    --label "vps-reality.proxy=$kind" -p "$port:$cport/tcp" "$img" "$@" >/dev/null
  sleep 3
  [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] || fail "контейнер $name не запустился (docker logs $name)"
  wait_listen "$port" '' 20 || fail "прокси не слушает порт $port (docker logs $name)"
  if ufw status 2>/dev/null | grep -q '^Status: active'; then ufw allow "$port/tcp" comment "proxy $kind (proxy.sh)" >/dev/null; fi
  okm "$kind работает на порту $port"
}
proxy_add() { # KIND PORT
  local kind="$1" port="$2" old secret
  case "$port" in ''|*[!0-9]*) fail "порт — число" ;; esac
  if old="$(proxy_of_kind "$kind")"; then fail "$kind уже стоит (контейнер $old). Сначала уберите его: ./proxy.sh remove $kind"; fi
  port_ours_or_free "$port"
  if listening "$port"; then fail "порт $port уже занят — выберите другой"; fi
  docker_ready
  case "$kind" in
    gost)
      : "${GOST_USER:?}" "${GOST_PASS:?}"
      step "GOST на порту $port"
      timeout 600 docker pull -q "$GOST_IMAGE" >/dev/null || fail "не скачался образ $GOST_IMAGE"
      proxy_start gost "$port" 443 "$GOST_IMAGE" -L "http+wss://$GOST_USER:$GOST_PASS@:443" ;;
    mtproto)
      step "MTProto-прокси для Telegram (mtg) на порту $port"
      timeout 600 docker pull -q "$MTG_IMAGE" >/dev/null || fail "не скачался образ $MTG_IMAGE"
      # FakeTLS: the secret carries the subscription domain, so the proxy looks like TLS of that domain, and anyone
      # who is not Telegram is passed on to the real site there (the subscription domain is served by this server)
      secret="$(docker run --rm "$MTG_IMAGE" generate-secret --hex "$DOMAIN_SUB" </dev/null 2>/dev/null | tr -d '\r\n')"
      case "$secret" in ee[0-9a-f]*) ;; *) fail "mtg не выдал секрет" ;; esac
      proxy_start mtproto "$port" 3128 "$MTG_IMAGE" simple-run -i prefer-ipv4 0.0.0.0:3128 "$secret" ;;
    *) fail "неизвестный прокси $kind (есть: gost, mtproto)" ;;
  esac
}
proxy_remove() { # KIND
  local c p
  c="$(proxy_of_kind "$1")" || fail "$1 не стоит"
  for p in $(proxy_ports "$c"); do ufw delete allow "$p" >/dev/null 2>&1 || true; done
  docker rm -f "$c" >/dev/null
  okm "$1 убран (контейнер $c)"
}

case "$MODE" in
  list)   proxy_list ;;
  add)    proxy_add "${1:?}" "${2:?}"; proxy_list ;;
  remove) proxy_remove "${1:?}"; proxy_list ;;
  *)      fail "неизвестный режим $MODE" ;;
esac
