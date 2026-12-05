# shellcheck shell=bash
# DNS on the computer side (sourced after common.sh). The server needs no DNS credentials: Caddy gets its
# certificates from Let's Encrypt over port 80 (HTTP-01) or through Xray on 443 (TLS-ALPN-01), so the domains
# only have to point at the server.
#
# Who changes the A records — DNS_PROVIDER in config.env:
#   manual      you, at your registrar or DNS hosting; the scripts show what to set and wait until it is live
#   duckdns     the scripts, for names on duckdns.org        (token: DNS_TOKEN=... in private/dns.env)
#   cloudflare  the scripts, for zones on Cloudflare DNS     (API token with Zone → DNS → Edit, same file)
#   hook        your own program DNS_HOOK, run as `program <domain> <ipv4>`; exit code 0 = the record is set
DNS_ENV="$VR_PRIVATE/dns.env"
DUCKDNS_API="${VR_DUCKDNS_API:-https://www.duckdns.org}"            # VR_* overrides exist for tests only
CF_API="${VR_CF_API:-https://api.cloudflare.com/client/v4}"
IPV4_RE='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
DNS_PENDING=""

dns_auto() { case "${DNS_PROVIDER:-manual}" in duckdns|cloudflare|hook) return 0 ;; esac; return 1; }
dns_label() {
  case "${DNS_PROVIDER:-manual}" in
    duckdns) echo "DuckDNS, автоматически" ;;
    cloudflare) echo "Cloudflare, автоматически" ;;
    hook) echo "программа ${DNS_HOOK:-?}" ;;
    *) echo "вручную у регистратора" ;;
  esac
}

# ---------------------------------------------------------------- lookups
dns_a() { # NAME [NAME_SERVER] — the first IPv4 address of NAME, "" if none
  if command -v dig >/dev/null 2>&1; then
    dig +short +time=3 +tries=2 A "$1" ${2:+"@$2"} 2>/dev/null | grep -E "$IPV4_RE" | head -1
  elif command -v host >/dev/null 2>&1; then
    host -W 3 -t A "$1" ${2:+"$2"} 2>/dev/null | awk '/has address/ { print $NF; exit }'
  else   # neither dig nor host (a fresh Ubuntu, WSL): DNS over HTTPS, then the system resolver
    local a
    if a="$(doh "$1" 1)"; then
      printf '%s\n' "$a" | grep -E "$IPV4_RE"
    elif [ -n "$PY" ]; then
      "$PY" -I -c 'import socket, sys
try: print(socket.getaddrinfo(sys.argv[1], None, socket.AF_INET)[0][4][0])
except Exception: pass' "$1" 2>/dev/null
    fi
  fi
}
dns_aaaa() { # NAME — the first IPv6 address of NAME, "" if none
  if command -v dig >/dev/null 2>&1; then
    dig +short +time=3 +tries=2 AAAA "$1" 2>/dev/null | grep ':' | head -1
  elif command -v host >/dev/null 2>&1; then
    host -W 3 -t AAAA "$1" 2>/dev/null | awk '/has IPv6 address/ { print $NF; exit }'
  else
    doh "$1" 28 | grep ':'
  fi
}
doh() { # NAME TYPE (1 = A, 28 = AAAA) — the first answer through DNS over HTTPS (Cloudflare, then Google).
  # Plain text parsing: works without perl modules or python. Returns 1 only if neither service answered.
  local u r
  for u in "https://cloudflare-dns.com/dns-query?name=$1&type=$2" "https://dns.google/resolve?name=$1&type=$2"; do
    r="$(curl -sS --max-time 8 -H 'accept: application/dns-json' "$u" 2>/dev/null)" || continue
    case "$r" in *'"Status"'*) ;; *) continue ;; esac
    printf '%s' "$r" | tr '{}' '\n\n' | grep -E "\"type\": *$2," | sed -n 's/.*"data": *"\([^"]*\)".*/\1/p' | head -1
    return 0
  done
  return 1
}
dns_zone_ns() { # NAME — one name server of the zone NAME lives in
  local z="$1" ns
  command -v dig >/dev/null 2>&1 || return 1
  while :; do
    ns="$(dig +noall +answer +time=3 +tries=2 NS "$z" 2>/dev/null | awk '$4 == "NS" { print $5; exit }')"
    if [ -n "$ns" ]; then printf '%s' "${ns%.}"; return 0; fi
    case "$z" in *.*.*) z="${z#*.}" ;; *) return 1 ;; esac
  done
}
dns_auth_a() { # NAME — the A record as the domain's own name servers give it now (resolver caches lag by the TTL)
  local ns a=""
  if ns="$(dns_zone_ns "$1")"; then a="$(dns_a "$1" "$ns")"; fi
  if [ -z "$a" ]; then a="$(dns_a "$1")"; fi
  printf '%s' "$a"
}
dns_left() { # IP NAME... — the NAMEs whose own name servers do not answer with IP yet
  local ip="$1" n out=""; shift
  for n in "$@"; do
    [ -n "$n" ] || continue
    [ "$(dns_auth_a "$n")" = "$ip" ] || out="$out $n"
  done
  printf '%s' "${out# }"
}
dns_status() { # IP NAME... — where each NAME points now (changes nothing)
  local ip="$1" n a; shift
  for n in "$@"; do
    [ -n "$n" ] || continue
    a="$(dns_auth_a "$n")"
    if [ "$a" = "$ip" ]; then ok "DNS: $n → $a"
    elif [ -n "$a" ]; then warn "DNS: $n → $a, а сервер — $ip"
    else warn "DNS: у $n нет A-записи"; fi
  done
}

# ---------------------------------------------------------------- credentials
dns_save_token() { mkdir -p "$VR_PRIVATE" && chmod 700 "$VR_PRIVATE" && ( umask 077; printf 'DNS_TOKEN=%s\n' "$1" > "$DNS_ENV" ); }
dns_legacy_token() { # the first version of these scripts kept the DuckDNS token only on the server (so: in its backups)
  local d t
  { printf '%s\n' "$VR_BACKUPS/latest"; ls -1d "$VR_BACKUPS"/20??-??-??_?????? 2>/dev/null | sort -r; } | while IFS= read -r d; do
    t="$(meta_get DUCKDNS_API_TOKEN "$d/caddy/duckdns.env")"
    [ -n "$t" ] || t="$(tar -xzOf "$d/caddy/etc-caddy.tgz" caddy/duckdns.env 2>/dev/null | sed -n 's/^DUCKDNS_API_TOKEN=//p' | head -1)"
    if [ -n "$t" ]; then printf '%s' "$t"; break; fi
  done
}
dns_token() {
  local t="${DNS_TOKEN:-}"
  if [ -z "$t" ] && [ -s "$DNS_ENV" ]; then t="$(meta_get DNS_TOKEN "$DNS_ENV")"; fi
  if [ -z "$t" ] && [ "${DNS_PROVIDER:-}" = duckdns ]; then
    t="$(dns_legacy_token)"
    if [ -n "$t" ]; then dns_save_token "$t"; fi
  fi
  printf '%s' "$t"
}
curl_secret() { # CURL_CONFIG CURL_ARG... — the secret goes in a curl config on stdin, never into the process list.
  # Directly first, then through the local GOST proxy (some networks cannot reach the provider's API).
  local cfg="$1"; shift
  printf '%s\n' "$cfg" | curl -sS --max-time 30 -K - "$@" 2>/dev/null && return 0
  [ -n "${LOCAL_GOST_PROXY:-}" ] || return 1
  printf '%s\n' "$cfg" | curl -sS --max-time 30 -x "http://$LOCAL_GOST_PROXY" -K - "$@" 2>/dev/null
}

# ---------------------------------------------------------------- providers
dns_duckdns() { # NAME IP
  local label r tok
  case "$1" in *.duckdns.org) ;; *) warn "$1 — не имя на duckdns.org, DuckDNS его не изменит"; return 1 ;; esac
  label="${1%.duckdns.org}"; label="${label##*.}"
  tok="$(dns_token)"; [ -n "$tok" ] || { warn "Нет токена DuckDNS ($DNS_ENV)"; return 1; }
  r="$(curl_secret "url = \"$DUCKDNS_API/update?domains=$label&token=$tok&ip=$2\"")"
  [ "$r" = OK ] || { warn "DuckDNS ответил «${r:-ничего}» на $1 — имя создано в аккаунте этого токена?"; return 1; }
}
cf_api() { # METHOD PATH [JSON]
  local tok; tok="$(dns_token)"
  if [ -n "${3:-}" ]; then
    curl_secret "header = \"Authorization: Bearer $tok\"" -X "$1" -H 'Content-Type: application/json' --data "$3" "$CF_API$2"
  else
    curl_secret "header = \"Authorization: Bearer $tok\"" -X "$1" "$CF_API$2"
  fi
}
cf_ok()  { [ "$(printf '%s' "$1" | json_get '$d->{success} ? 1 : 0')" = 1 ]; }
cf_err() { printf '%s' "$1" | json_get '$d->{errors}[0]{message}'; }
dns_cloudflare_verify() { local r; r="$(cf_api GET /user/tokens/verify)"; cf_ok "$r" || { warn "Cloudflare не принял токен: $(cf_err "$r")"; return 1; }; }
dns_cloudflare() { # NAME IP — upsert the A record, unproxied (the orange cloud would break the VPN), TTL 60
  local z="$1" zid="" r rid n
  [ -n "$(dns_token)" ] || { warn "Нет токена Cloudflare ($DNS_ENV)"; return 1; }
  while :; do
    r="$(cf_api GET "/zones?name=$z")" || { warn "Cloudflare не отвечает"; return 1; }
    zid="$(printf '%s' "$r" | json_get '$d->{result}[0]{id}')"
    [ -z "$zid" ] || break
    case "$z" in *.*.*) z="${z#*.}" ;; *) warn "Cloudflare: не нашёл зону для $1 — токену нужен доступ к ней (Zone → DNS → Edit)"; return 1 ;; esac
  done
  r="$(cf_api GET "/zones/$zid/dns_records?type=A&name=$1")"
  cf_ok "$r" || { warn "Cloudflare: $(cf_err "$r")"; return 1; }
  rid="$(printf '%s' "$r" | json_get '$d->{result}[0]{id}')"
  n="$(printf '%s' "$r" | json_get 'scalar @{ $d->{result} || [] }')"
  if [ "${n:-0}" -gt 1 ]; then warn "У $1 в Cloudflare $n A-записей — меняю первую, лишние удалите сами"; fi
  if [ -n "$rid" ]; then
    r="$(cf_api PATCH "/zones/$zid/dns_records/$rid" "{\"content\":\"$2\",\"proxied\":false,\"ttl\":60}")"
  else
    r="$(cf_api POST "/zones/$zid/dns_records" "{\"type\":\"A\",\"name\":\"$1\",\"content\":\"$2\",\"proxied\":false,\"ttl\":60}")"
  fi
  cf_ok "$r" || { warn "Cloudflare не принял запись $1: $(cf_err "$r")"; return 1; }
}
dns_update() { # NAME IP — set the A record through DNS_PROVIDER; 0 = done
  case "${DNS_PROVIDER:-manual}" in
    duckdns)    dns_duckdns "$1" "$2" ;;
    cloudflare) dns_cloudflare "$1" "$2" ;;
    hook)
      if [ -z "${DNS_HOOK:-}" ] || [ ! -x "$DNS_HOOK" ]; then warn "Программа DNS_HOOK не найдена или не исполняемая: ${DNS_HOOK:-не задана}"; return 1; fi
      with_timeout 120 "$DNS_HOOK" "$1" "$2" || { warn "$DNS_HOOK завершилась с ошибкой для $1"; return 1; } ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------- what the scripts call
dns_manual_hint() { # IP NAME...
  local ip="$1" n; shift
  printf '\n%sНаправьте домены на сервер — у регистратора, в настройках DNS домена, нужны A-записи:%s\n' "$C_B" "$C_0"
  for n in "$@"; do printf '    %-42s A    %s\n' "$n" "$ip"; done
  cat <<'EOF'
  • TTL — поменьше (60–300 секунд), если регистратор даёт выбрать;
  • других A-записей и AAAA-записей (IPv6) у этих имён быть не должно;
  • на Cloudflare — серое облако («DNS only»): через прокси Cloudflare VPN не заработает.

EOF
}
# dns_point IP NAME... — point NAMEs at IP: through DNS_PROVIDER, or by showing what to set by hand.
# 0 = every NAME already answers with IP at its own name servers; 1 = not yet (DNS_PENDING lists the rest).
dns_point() {
  local ip="$1" n a6 i updated="" failed=""; shift
  for n in "$@"; do
    [ -n "$n" ] || continue
    a6="$(dns_aaaa "$n")"
    if [ -n "$a6" ]; then warn "У $n есть IPv6-запись (AAAA) $a6 — если это не адрес сервера, удалите её: туда уйдут клиенты с IPv6 и проверка Let's Encrypt"; fi
  done
  DNS_PENDING="$(dns_left "$ip" "$@")"
  for n in "$@"; do
    [ -n "$n" ] || continue
    case " $DNS_PENDING " in *" $n "*) ;; *) ok "DNS: $n → $ip" ;; esac
  done
  [ -n "$DNS_PENDING" ] || return 0
  if ! dns_auto; then dns_manual_hint "$ip" $DNS_PENDING; return 1; fi
  for n in $DNS_PENDING; do
    if dns_update "$n" "$ip"; then updated="$updated $n"; log "DNS: $n → $ip — запись изменена ($DNS_PROVIDER)"
    else failed="$failed $n"; fi
  done
  if [ -n "$updated" ]; then
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do   # the provider's own name servers usually follow within seconds
      [ -n "$(dns_left "$ip" $updated)" ] || break
      sleep 5
    done
  fi
  DNS_PENDING="$(dns_left "$ip" $DNS_PENDING)"
  for n in $updated; do case " $DNS_PENDING " in *" $n "*) ;; *) ok "DNS: $n → $ip" ;; esac; done
  [ -n "$DNS_PENDING" ] || return 0
  if [ -n "$failed" ]; then dns_manual_hint "$ip" $failed; fi
  return 1
}
# dns_wait IP NAME... — until every NAME answers with IP at its own name servers.
# Enter stops the wait (returns 1); without a terminal it gives up after 30 minutes.
dns_wait() {
  local ip="$1" left tty=0 t=0; shift
  left="$(dns_left "$ip" "$@")"
  [ -n "$left" ] || return 0
  if (: </dev/tty) 2>/dev/null; then tty=1; fi
  if ! command -v dig >/dev/null 2>&1; then
    log "Подсказка: с программой dig (на Debian/Ubuntu — sudo apt install dnsutils) новые записи видны сразу, без неё — когда истечёт кэш DNS"
  fi
  if [ "$tty" = 1 ]; then log "Жду, пока DNS обновится: $left → $ip (проверяю каждые 15 секунд; Enter — не ждать)"
  else log "Жду, пока DNS обновится: $left → $ip (проверяю каждые 15 секунд, до 30 минут)"; fi
  while [ "$t" -lt 1800 ]; do
    if [ "$tty" = 1 ]; then
      if read -r -t 15 </dev/tty; then warn "Дальше DNS не жду"; return 1; fi
    else
      sleep 15
    fi
    t=$((t + 15))
    left="$(dns_left "$ip" $left)"
    if [ -z "$left" ]; then ok "DNS обновился: все имена → $ip"; return 0; fi
    if [ $((t % 120)) -eq 0 ]; then log "…всё ещё жду: $left"; fi
  done
  warn "За 30 минут DNS так и не обновился: $left"
  return 1
}
