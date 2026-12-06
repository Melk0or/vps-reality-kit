#!/bin/bash
# Runs ON THE SERVER as root (restore.sh uploads it with server_lib.sh, or pipes both into `bash -s check`).
#   remote_provision.sh new-server   rebuild the whole stack on a fresh Ubuntu VPS from ./backup
#   remote_provision.sh new-ip       same server, new public IP: the IP inside share links
#   remote_provision.sh new-sni      move REALITY SNI + decoy site to another domain (make-before-break)
#   remote_provision.sh check        read-only self check
# DNS is not touched here: the computer points the domains (restore.sh).
# Exit codes: 0 ok, 2 work done but some self-checks failed, anything else = failed (re-running is safe).
MODE="${1:?usage: remote_provision.sh new-server|new-ip|new-sni|check}"
if ! declare -F s_selfcheck >/dev/null 2>&1; then
  HERE="$(cd "$(dirname "$0")" && pwd)"
  # shellcheck source=server_lib.sh
  . "$HERE/server_lib.sh"
fi

s_proxies() { # proxies from the backup (proxy.sh), each recreated as it ran: same image, arguments and ports
  local f name kind img digest
  local -a args=() ports=()
  if ! ls "$B"/proxies/*.json >/dev/null 2>&1; then s_gost_v1; return; fi
  docker_ready
  for f in "$B"/proxies/*.json; do
    name="$(jq -r .name "$f")"; kind="$(jq -r '.kind // "?"' "$f")"
    img="$(jq -r .image "$f")"; digest="$(jq -r '.digest // ""' "$f")"
    step "Прокси $kind (контейнер $name)"
    if docker ps --format '{{.Names}}' | grep -qx "$name"; then okm "уже работает"; continue; fi
    if [ -n "$digest" ] && timeout 600 docker pull -q "$digest" >/dev/null 2>&1; then img="$digest"
    else timeout 600 docker pull -q "$img" >/dev/null || fail "не скачался образ $img"; fi
    mapfile -t args < <(jq -r '.cmd[]?' "$f")
    mapfile -t ports < <(jq -r '.ports | to_entries[] | .key as $k | .value[]? | "-p", "\(.HostPort):\($k)"' "$f")
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 \
      --label "vps-reality.proxy=$kind" "${ports[@]}" "$img" "${args[@]}" >/dev/null
    sleep 3
    [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] || fail "контейнер $name не запустился (docker logs $name)"
    okm "$kind работает"
  done
}
s_gost_v1() { # a backup of the first kit version: GOST only, in gost/ (container gost-server-<port>)
  local name="gost-server-$GOST_PORT" img digest pub
  local -a args=()
  [ -s "$B/gost/cmd.json" ] || return 0
  docker_ready
  step "GOST на :$GOST_PORT (контейнер $name)"
  if docker ps --format '{{.Names}}' | grep -qx "$name"; then okm "уже работает"; return 0; fi
  img="$(cat "$B/gost/image")"; digest="$(cat "$B/gost/digest" 2>/dev/null || true)"
  if [ -n "$digest" ] && timeout 600 docker pull -q "$digest" >/dev/null 2>&1; then img="$digest"
  else timeout 600 docker pull -q "$img" >/dev/null || fail "не скачался образ $img"; fi
  pub="$(jq -r '(. // {}) | keys[0] // "443/tcp"' "$B/gost/ports.json")"
  mapfile -t args < <(jq -r '.[]' "$B/gost/cmd.json")
  [ "${#args[@]}" -gt 0 ] || fail "в копии нет параметров запуска GOST"
  gost_run "$img" "$pub" "${args[@]}"
}

s_caddy() {
  local want custom
  step "Caddy, сайт-заглушка и сертификаты из копии"
  caddy_pkg
  systemctl stop caddy >/dev/null 2>&1 || true
  custom="$(meta CADDY_CUSTOM)"
  if [ -z "$custom" ]; then if grep -q 'acme_dns' "$B/caddy/Caddyfile"; then custom=yes; else custom=no; fi; fi
  if [ "$custom" = yes ]; then   # the server ran its own build with a DNS module: put exactly that build back
    want="$(meta CADDY_SHA256)"
    [ -n "$want" ] && [ -s "$ART/caddy" ] && [ "$(sha256sum "$ART/caddy" | cut -d' ' -f1)" = "$want" ] \
      || fail "в комплекте нет сборки Caddy с sha256 ${want:-?} (копия — с сервера на своей сборке Caddy)"
    caddy_custom_install "$ART/caddy"
  fi
  install -d -m 0755 /etc/caddy
  if [ -s "$B/caddy/etc-caddy.tgz" ]; then
    tar -xzf "$B/caddy/etc-caddy.tgz" -C /etc
  elif [ -s "$B/caddy/duckdns.env" ]; then   # a backup made by the first version of these scripts
    install -o root -g root -m 0600 "$B/caddy/duckdns.env" /etc/caddy/duckdns.env
  fi
  install -o root -g caddy -m 0640 "$B/caddy/Caddyfile" "$CF"
  if [ -s "$B/systemd/caddy-dropins.tgz" ]; then
    tar -xzf "$B/systemd/caddy-dropins.tgz" -C /etc/systemd/system
  elif [ -s "$B/systemd/caddy-10-duckdns.conf" ]; then
    install -d -m 0755 /etc/systemd/system/caddy.service.d
    install -m 0644 "$B/systemd/caddy-10-duckdns.conf" /etc/systemd/system/caddy.service.d/10-duckdns.conf
  fi
  decoy_install "$B/decoy.tgz"
  install -d -o caddy -g caddy -m 0700 /var/lib/caddy/.local /var/lib/caddy/.local/share
  tar -xzf "$B/caddy/caddy-data.tgz" -C /var/lib/caddy/.local/share
  chown -R caddy:caddy /var/lib/caddy/.local
  systemctl daemon-reload
  caddy_validate || fail "Caddyfile не прошёл проверку (caddy validate)"
  systemctl enable caddy >/dev/null 2>&1 || true
  systemctl restart caddy
  wait_listen 7443 127.0.0.1 30 || fail "Caddy не слушает 127.0.0.1:7443 (journalctl -u caddy)"
  cert_wait "$DOMAIN_SNI" || fail "нет сертификата $DOMAIN_SNI (journalctl -u caddy)"
  cert_wait "$DOMAIN_SUB" || fail "нет сертификата $DOMAIN_SUB (journalctl -u caddy)"
  okm "$(caddy version | cut -d' ' -f1), сертификаты на месте"
}

s_xui() {
  step "3X-UI ${XUI_VERSION:-?} и база из копии (клиенты, ключи Reality, настройки панели)"
  # (re)install when the binary or the unit is missing — a previous run may have died inside the installer;
  # the temporary random credentials are replaced by the restored database right after
  if ! xui_present; then xui_installer "tmp$(openssl rand -hex 4)" "$(openssl rand -hex 16)" "$(openssl rand -hex 12)"; fi
  rm -f /etc/x-ui/install-result.env
  xui_stop
  install -d -m 0700 /etc/x-ui
  if [ -s "$XDB" ]; then db_snapshot "$XDB.bak-$(date +%s)" || true; fi   # whatever was there is kept, not overwritten
  rm -f "$XDB-wal" "$XDB-shm"
  install -o root -g root -m 0600 "$B/x-ui/x-ui.db" "$XDB"
  if [ -n "$NEW_IP" ]; then patch_share_addr "$NEW_IP"; fi
  if [ -s "$B/x-ui/x-ui-admin.txt" ]; then install -m 0600 "$B/x-ui/x-ui-admin.txt" /root/x-ui-admin.txt; fi
  subpage_extras_install
  xui_dropin
  s_xray_binary
  systemctl daemon-reload
  systemctl enable x-ui >/dev/null 2>&1 || true
  xui_start
  wait_listen 2053 127.0.0.1 60 || fail "панель 3X-UI не поднялась на 127.0.0.1:2053 (journalctl -u x-ui)"
  wait_listen "$(reality_port)" '' 60 || fail "Xray не слушает порт Reality (journalctl -u x-ui)"
  okm "3X-UI $(/usr/local/x-ui/x-ui -v 2>/dev/null | head -1 || true), $("/usr/local/x-ui/bin/$XR_BIN" version 2>/dev/null | head -1 | awk '{print $1, $2}' || true)"
}

s_new_ip() {
  step "Новый IP $NEW_IP в ссылках подписки"
  xui_stop
  db_snapshot "$XDB.bak-$(date +%s)"
  patch_share_addr "$NEW_IP"
  xui_start
  wait_listen "$(reality_port)" '' 60 || fail "Xray не поднялся (journalctl -u x-ui)"
}

# new-sni, make-before-break: (1) Caddy serves the new name next to the old one and gets its certificate,
# (2) REALITY switches to the new name, (3) the old name leaves Caddy. Every stage checks the current state,
# so a re-run after any failure continues where it stopped; a failure in (1) leaves everything as it was.
# The new domain must already point at this server (restore.sh makes sure of it): Let's Encrypt checks that.
s_new_sni() {
  local old="${OLD_SNI:?}" new="$DOMAIN_SNI" oldre newre ts n
  oldre="$(re "$old")"; newre="$(re "$new")"; ts="$(date +%s)"
  step "Домен VPN (SNI) и сайт-заглушка: $old → $new"
  in_caddyfile "$old" || in_caddyfile "$new" || fail "в Caddyfile нет ни $old, ни $new"
  if ! in_caddyfile "$new"; then
    cp -p "$CF" "$CF.bak-$ts"
    sed -E -i "s/^([[:space:]]*)$oldre:7443([[:space:]]*)\{/\1$old:7443, $new:7443\2{/" "$CF"
    grep -q "$newre:7443" "$CF" || { cp -p "$CF.bak-$ts" "$CF"; fail "в Caddyfile не нашёлся блок сайта $old:7443"; }
    caddy_apply "$CF.bak-$ts" || fail "Caddy не принял новый домен — всё оставлено как было"
    okm "Caddy обслуживает оба имени, жду сертификат $new"
  fi
  if ! cert_wait "$new"; then
    if [ -f "$CF.bak-$ts" ]; then cp -p "$CF.bak-$ts" "$CF"; systemctl reload caddy >/dev/null 2>&1 || true; fi
    fail "Caddy не получил сертификат для $new за 3 минуты — всё оставлено как было. Домен указывает на этот сервер? (journalctl -u caddy)"
  fi
  okm "сертификат $new есть"
  if [ "$(sni_rows "$old")" -ge 1 ]; then
    xui_stop
    db_snapshot "$XDB.bak-$ts"
    # exact JSON string values only: "old" -> "new"
    n="$(sqlite3 "$XDB" "UPDATE inbounds SET stream_settings=replace(stream_settings,'\"$old\"','\"$new\"') WHERE instr(stream_settings,'\"$old\"')>0; SELECT changes();")"
    xui_start
    okm "Reality переведён на $new (записей: $n)"
  elif [ "$(sni_rows "$new")" -ge 1 ]; then
    okm "Reality уже на $new"
  else
    fail "в базе нет inbound ни с $old, ни с $new"
  fi
  wait_listen "$(reality_port)" '' 60 || fail "Xray не поднялся (journalctl -u x-ui)"
  if in_caddyfile "$old"; then
    cp -p "$CF" "$CF.bak2-$ts"
    sed -E -i \
      -e "s/^([[:space:]]*)$oldre:7443, $newre:7443([[:space:]]*)\{/\1$new:7443\2{/" \
      -e "s/^([[:space:]]*default_sni[[:space:]]+)$oldre([[:space:]]*)\$/\1$new\2/" \
      -e "s#http://$oldre([,[:space:]])#http://$new\1#g" "$CF"
    if caddy_apply "$CF.bak2-$ts"; then
      if in_caddyfile "$old"; then wrn "в Caddyfile остались упоминания $old — VPN работает, их можно убрать вручную"; else okm "Caddy обслуживает только $new"; fi
    else
      wrn "Caddy пока обслуживает оба имени — VPN уже работает на $new"
    fi
  fi
  if ls "$CF".bak*-"$ts" "$XDB.bak-$ts" >/dev/null 2>&1; then okm "копии для отката (если понадобятся): $CF.bak*-$ts, $XDB.bak-$ts"; fi
}

case "$MODE" in
  new-server)
    [ -n "$NEW_IP" ] || fail "NEW_IP не задан"
    s_preflight; s_packages; s_proxies; s_caddy; s_xui; s_ufw; s_selfcheck ;;
  new-ip)
    [ -n "$NEW_IP" ] || fail "NEW_IP не задан"
    s_new_ip; s_selfcheck ;;
  new-sni)
    NEW_IP="${NEW_IP:-$(server_ip)}"
    s_new_sni; s_selfcheck ;;
  check) s_selfcheck ;;
  *) fail "неизвестный режим $MODE" ;;
esac
