#!/bin/bash
# Runs ON THE SERVER as root: first install of the VPN on a clean Ubuntu/Debian VPS — Caddy with the decoy site,
# 3X-UI with the REALITY inbound, firewall. People come later (clients.sh), proxies too (proxy.sh).
# install.sh uploads it together with server_lib.sh, subpage-extras.sh, Caddyfile and decoy/ (rendered), secrets.env
# and artifacts/x-ui-install.sh, then starts it detached (systemd-run). Re-running is safe: every step checks first.
# The domains must already point at this server: Let's Encrypt checks that before it issues the certificates.
# Exit codes: 0 ok, 2 installed but some self-checks failed, anything else = failed.
MODE="${1:-install}"
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=server_lib.sh
. "$HERE/server_lib.sh"
CERT_TRIES="${VR_CERT_TRIES:-100}"     # a new certificate usually takes under a minute; wait up to 5
[ -s "$HERE/secrets.env" ] || fail "нет secrets.env"
# secrets.env is written by install.sh on the owner's computer: XUI_USER XUI_PASS XUI_PATH SUB_PATH DECOY_DATE
# shellcheck disable=SC1091
. "$HERE/secrets.env"
: "${NEW_IP:?}" "${XUI_USER:?}" "${XUI_PASS:?}" "${XUI_PATH:?}" "${SUB_PATH:?}"
[ "$MODE" = install ] || fail "неизвестный режим $MODE"

i_caddy() {
  step "Caddy, сайт-заглушка, сертификаты Let's Encrypt"
  caddy_pkg
  install -o root -g caddy -m 0640 "$HERE/Caddyfile" "$CF"
  decoy_install "$HERE/decoy"
  if [ -n "${DECOY_DATE:-}" ]; then find /var/www/decoy -type f -exec touch -d "$DECOY_DATE" {} + 2>/dev/null || true; fi
  caddy_validate || fail "Caddyfile не прошёл проверку (caddy validate)"
  systemctl enable caddy >/dev/null 2>&1 || true
  systemctl restart caddy
  wait_listen 7443 127.0.0.1 30 || fail "Caddy не слушает 127.0.0.1:7443 (journalctl -u caddy)"
  wait_listen 80 '' 30 || fail "Caddy не слушает :80 — без него Let's Encrypt не выдаст сертификат (journalctl -u caddy)"
  okm "жду сертификаты Let's Encrypt (обычно до минуты)"
  cert_wait "$DOMAIN_SNI" || fail "Caddy не получил сертификат $DOMAIN_SNI за 5 минут. Домен указывает на $NEW_IP? Порт 80 открыт у хостера? (journalctl -u caddy)"
  cert_wait "$DOMAIN_SUB" || fail "Caddy не получил сертификат $DOMAIN_SUB за 5 минут. Домен указывает на $NEW_IP? Порт 80 открыт у хостера? (journalctl -u caddy)"
  okm "$(caddy version | cut -d' ' -f1), сертификаты получены"
}

i_xui() {
  local r all new iid keys priv pub sid1 sid2 stream body
  local sniff='{"enabled":true,"destOverride":["http","tls","quic","fakedns"],"metadataOnly":false,"routeOnly":false}'
  step "3X-UI ${XUI_VERSION:-?}: панель, подключение Reality, подписки"
  if ! xui_present; then xui_installer "$XUI_USER" "$XUI_PASS" "$XUI_PATH"; fi
  # credentials and path from secrets.env win (also on a re-run over an existing panel)
  /usr/local/x-ui/x-ui setting -username "$XUI_USER" -password "$XUI_PASS" -webBasePath "/$XUI_PATH/" >/dev/null
  s_xray_binary
  subpage_extras_install
  xui_dropin
  systemctl daemon-reload
  systemctl enable x-ui >/dev/null 2>&1 || true
  systemctl restart x-ui
  wait_listen "$XUI_API_PORT" '' 60 || fail "панель 3X-UI не поднялась (journalctl -u x-ui)"
  API="http://127.0.0.1:$XUI_API_PORT/$XUI_PATH/panel/api"
  xui_token

  # panel and subscriptions only on localhost (Caddy publishes them on the subscription domain)
  all="$(api -X POST "$API/setting/all")"; need_ok "$all" "3X-UI не отдал настройки"
  new="$(jq -c --arg sp "/$SUB_PATH/" --arg su "https://$DOMAIN_SUB/$SUB_PATH/" \
        '.obj | .webListen="127.0.0.1" | .subEnable=true | .subListen="127.0.0.1" | .subPort=2096 | .subPath=$sp | .subURI=$su' <<<"$all")"
  r="$(apij "$API/setting/update" "$new")"; need_ok "$r" "3X-UI не принял настройки"
  okm "панель и подписки слушают только 127.0.0.1"

  # the REALITY inbound on 443 (kept on a re-run)
  iid="$(api "$API/inbounds/list" | jq -r '[.obj[]? | select(.port == 443 and .protocol == "vless")][0].id // empty')"
  if [ -z "$iid" ]; then
    keys="$(api "$API/server/getNewX25519Cert")"; need_ok "$keys" "3X-UI не выдал ключи Reality"
    priv="$(jq -r .obj.privateKey <<<"$keys")"; pub="$(jq -r .obj.publicKey <<<"$keys")"
    sid1="$(openssl rand -hex 8)"; sid2="$(openssl rand -hex 4)"
    stream="$(jq -cn --arg sni "$DOMAIN_SNI" --arg priv "$priv" --arg pub "$pub" --arg s1 "$sid1" --arg s2 "$sid2" \
      '{network:"tcp",security:"reality",externalProxy:[],
        realitySettings:{show:false,xver:0,target:"127.0.0.1:7443",serverNames:[$sni],privateKey:$priv,
          minClientVer:"",maxClientVer:"",maxTimediff:0,shortIds:[$s1,$s2],mldsa65Seed:"",
          settings:{publicKey:$pub,fingerprint:"firefox",serverName:"",spiderX:"/",mldsa65Verify:""}},
        tcpSettings:{acceptProxyProtocol:false,header:{type:"none"}}}')"
    body="$(jq -cn --arg st "$stream" --arg sn "$sniff" --arg ip "$NEW_IP" \
      '{remark:"reality",enable:true,listen:"",port:443,protocol:"vless",expiryTime:0,
        settings:"{\"clients\":[],\"decryption\":\"none\",\"fallbacks\":[]}",
        streamSettings:$st,sniffing:$sn,shareAddrStrategy:"custom",shareAddr:$ip}')"
    r="$(apij "$API/inbounds/add" "$body")"; need_ok "$r" "3X-UI не создал подключение Reality"
    okm "подключение VLESS + Reality: порт 443, домен $DOMAIN_SNI, отпечаток firefox"
  else
    okm "подключение Reality уже есть"
  fi

  xui_tokens_drop
  ( umask 077; printf 'XUI_WEB_BASE_PATH=%s\nXUI_USERNAME=%s\nXUI_PASSWORD=%s\n' "$XUI_PATH" "$XUI_USER" "$XUI_PASS" > /root/x-ui-admin.txt )

  systemctl restart x-ui          # webListen/subListen take effect; Xray starts after Caddy (drop-in)
  wait_listen 2053 127.0.0.1 60 || fail "панель 3X-UI не поднялась на 127.0.0.1:2053 (journalctl -u x-ui)"
  wait_listen 443 '' 60 || fail "Xray не слушает :443 (journalctl -u x-ui)"
  okm "3X-UI $(/usr/local/x-ui/x-ui -v 2>/dev/null | head -1 || true), $("/usr/local/x-ui/bin/$XR_BIN" version 2>/dev/null | head -1 | awk '{print $1, $2}' || true)"
}

s_preflight
s_packages
i_caddy
i_xui
s_ufw
s_selfcheck
