#!/bin/bash
# Первая установка VPN-сервера с нуля. Запускается один раз из этой папки:
#   ./install.sh             вопросы → DNS → настройка сервера → первая копия → ежедневная копия по расписанию
#   ./install.sh --dry-run   только вопросы и проверки (доступ к серверу, DNS); ничего не меняется
# Получится: VLESS + Reality на 443 (маскировка под собственный сайт-заглушку), панель 3X-UI и подписки
# на вашем домене, по желанию — прокси GOST для компьютера. Подробности — README.md.
set -u
umask 077
VR_HOME="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$VR_HOME/lib/common.sh"
# shellcheck source=lib/dns.sh
. "$VR_HOME/lib/dns.sh"
# shellcheck source=lib/ops.sh
. "$VR_HOME/lib/ops.sh"
XUI_VERSION=v3.11.0        # проверенные версии; менять осознанно
XRAY_VERSION=v26.11.9

case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "Неизвестный аргумент $1 (см. ./install.sh --help)" ;;
esac
mkdir -p "$VR_LOGS" "$VR_PRIVATE"; chmod 700 "$VR_LOGS" "$VR_PRIVATE"
LOGFILE="$VR_LOGS/install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOGFILE") 2>&1
STAGE=""; DRY_KEY_DIR=""
trap '[ -z "$STAGE" ] || rm -rf "$STAGE"; [ -z "$DRY_KEY_DIR" ] || rm -rf "$DRY_KEY_DIR"' EXIT

for c in ssh ssh-keygen curl openssl perl tar; do command -v "$c" >/dev/null 2>&1 || die "На этом компьютере нет программы $c"; done
if is_wsl; then
  case "$VR_HOME" in
    /mnt/*) warn "Папка лежит на диске Windows ($VR_HOME): там не работают права на файлы, а «Документы» и «Рабочий стол» часто синхронизируются с OneDrive — ключи от сервера уедут в облако. Лучше склонировать набор в домашнюю папку WSL (cd ~) и запустить оттуда." ;;
  esac
fi

# ask VAR "Вопрос" [DEFAULT] [-s] — answer from the terminal; INSTALL_<VAR> in the environment answers it in advance
ask() {
  local __v="" __p="$2" __d="${3:-}" __pre="" __set=""
  eval "__set=\${INSTALL_$1+x}; __pre=\${INSTALL_$1:-}"
  if [ -n "$__set" ]; then   # answered in advance (an empty answer = the default / skip)
    __v="$__pre"; [ -n "$__v" ] || __v="$__d"
    if [ "${4:-}" = -s ]; then printf '%s: (задано заранее)\n' "$__p"; else printf '%s: %s\n' "$__p" "$__v"; fi
  else
    if [ -n "$__d" ]; then __p="$__p [$__d]"; fi
    printf '%s: ' "$__p"
    if [ "${4:-}" = -s ]; then IFS= read -rs __v </dev/tty || die "Нужен терминал"; echo; else IFS= read -r __v </dev/tty || die "Нужен терминал"; fi
    [ -n "$__v" ] || __v="$__d"
  fi
  eval "$1=\$__v"
}
again()  { unset "INSTALL_$1"; }   # the answer given in advance did not fit: ask in the terminal
yes_no() { local __a; ask "$1" "$2 (y/n)" "$3"; eval "__a=\$$1"; case "$__a" in y|Y|yes|д|Д|да|Да) return 0 ;; esac; return 1; }
domain_q() { # VAR "Вопрос" [optional] — a full domain name
  local v
  while :; do
    ask "$1" "$2"; eval "v=\$$1"; v="$(norm_domain "$v")"
    if [ -z "$v" ] && [ "${3:-}" = optional ]; then eval "$1=''"; return 0; fi
    if is_fqdn "$v"; then eval "$1=\$v"; return 0; fi
    warn "Нужно полное имя домена, например notes.example.com или name.duckdns.org"; again "$1"
  done
}

# ------------------------------------------------------------------ questions
if [ -f "$VR_CONFIG" ]; then
  warn "В этой папке уже есть установка ($VR_CONFIG)."
  warn "Восстановление и переезд — это restore.sh (см. README). Новая установка перезапишет config.env и private/."
  [ "$DRY" = 1 ] || confirm_hard "Ставить заново?"
fi
hdr "Установка VPN-сервера"
cat <<'EOF'
Понадобится:
  • VPS: свежая Ubuntu 24.04/26.04 или Debian 12, x86_64 или ARM, от 1 ГБ памяти, с IPv4 и паролем root;
  • два имени домена: для VPN (на нём будет сайт-заглушка) и для подписки и панели.
    Подойдут поддомены вашего домена (например, notes.example.com и sub.example.com)
    или бесплатные имена DuckDNS. Лучше нейтральные — без «vpn» и «proxy» в названии.
    Третье, запасное, пригодится, если домен VPN заблокируют (можно не заводить);
  • доступ к DNS-записям этих доменов, чтобы направить их на сервер.

EOF
while :; do ask SERVER_IP "IP сервера"; is_ipv4 "$SERVER_IP" && break; warn "Это не IPv4-адрес"; again SERVER_IP; done
domain_q DOMAIN_SNI "Домен для VPN и сайта-заглушки"
while :; do domain_q DOMAIN_SUB "Домен для подписки и панели"; [ "$DOMAIN_SUB" != "$DOMAIN_SNI" ] && break
  warn "Нужен другой домен, не $DOMAIN_SNI"; again DOMAIN_SUB; done
while :; do domain_q DOMAIN_SPARE "Запасной домен для VPN (Enter — без него)" optional
  { [ -z "$DOMAIN_SPARE" ] || { [ "$DOMAIN_SPARE" != "$DOMAIN_SNI" ] && [ "$DOMAIN_SPARE" != "$DOMAIN_SUB" ]; }; } && break
  warn "Запасной домен должен отличаться от двух первых"; again DOMAIN_SPARE; done

GOST_ENABLED=no; GOST_PORT=8443; DOMAIN_GOST=""; LOCAL_GOST_PROXY=""
echo
echo "Кто будет направлять домены на сервер — сейчас и при переездах:"
echo "  1) вы, у регистратора: скрипты покажут, какие записи прописать (подходит для любого домена)"
echo "  2) скрипты, через DuckDNS — нужен токен со страницы duckdns.org"
echo "  3) скрипты, через Cloudflare — нужен API-токен с правом Zone → DNS → Edit"
echo "  4) скрипты, через вашу программу — она вызывается как «программа домен IP»"
all_duck=yes
for d in $DOMAIN_SNI $DOMAIN_SUB $DOMAIN_SPARE; do case "$d" in *.duckdns.org) ;; *) all_duck=no ;; esac; done
def=1; if [ "$all_duck" = yes ]; then def=2; fi
DNS_PROVIDER=""; DNS_HOOK=""; DNS_TOKEN=""
while [ -z "$DNS_PROVIDER" ]; do
  ask DNS_CHOICE "Выбор" "$def"
  case "$DNS_CHOICE" in
    1) DNS_PROVIDER=manual ;;
    2) DNS_PROVIDER=duckdns ;;
    3) DNS_PROVIDER=cloudflare ;;
    4) DNS_PROVIDER=hook ;;
    *) warn "Нужно число от 1 до 4"; again DNS_CHOICE ;;
  esac
done
case "$DNS_PROVIDER" in
  duckdns)
    if [ "$all_duck" = no ]; then warn "Не все домены на duckdns.org — для остальных скрипты покажут, что прописать вручную"; fi
    while :; do ask DNS_TOKEN "Токен DuckDNS (ввод не отображается)" "" -s
      printf '%s' "$DNS_TOKEN" | grep -Eq '^[0-9a-fA-F-]{30,40}$' && break
      warn "Не похоже на токен DuckDNS (он выглядит как 1a2b3c4d-…)"; again DNS_TOKEN; done ;;
  cloudflare)
    perl -MJSON::PP -e 1 2>/dev/null || die "Для Cloudflare нужен perl с модулем JSON::PP"
    while :; do ask DNS_TOKEN "API-токен Cloudflare (ввод не отображается)" "" -s
      printf '%s' "$DNS_TOKEN" | grep -Eq '^[A-Za-z0-9_-]{30,}$' && break
      warn "Не похоже на API-токен Cloudflare"; again DNS_TOKEN; done
    if dns_cloudflare_verify; then ok "Cloudflare принял токен"; else warn "Если токен неверный, записи придётся прописать вручную"; fi ;;
  hook)
    while :; do ask DNS_HOOK "Путь к программе"
      DNS_HOOK="$(abs_path "$DNS_HOOK")"
      [ -x "$DNS_HOOK" ] && break
      warn "Файл $DNS_HOOK не найден или не исполняемый (chmod +x)"; again DNS_HOOK; done ;;
esac

echo
echo "GOST — отдельный прокси для компьютера (браузер, программы). Для VPN на телефонах не нужен."
if yes_no GOST_Q "Поставить GOST?" n; then
  GOST_ENABLED=yes
  while :; do
    ask GOST_PORT "Порт GOST на сервере" 8443
    case "$GOST_PORT" in ''|*[!0-9]*) warn "Нужно число"; again GOST_PORT; continue ;; esac
    case " 22 80 443 2053 2096 7443 9443 11111 62789 " in *" $GOST_PORT "*) warn "Порт $GOST_PORT занят схемой, выберите другой"; again GOST_PORT; continue ;; esac
    [ "$GOST_PORT" -ge 1 ] && [ "$GOST_PORT" -le 65535 ] && break; warn "Порт от 1 до 65535"; again GOST_PORT
  done
  while :; do domain_q DOMAIN_GOST "Домен для GOST (Enter — тот же, что для подписки: $DOMAIN_SUB)" optional
    { [ "$DOMAIN_GOST" != "$DOMAIN_SNI" ] && [ "$DOMAIN_GOST" != "$DOMAIN_SPARE" ]; } && break
    warn "Для GOST не берите домен VPN или запасной"; again DOMAIN_GOST; done
  if [ "$DOMAIN_GOST" = "$DOMAIN_SUB" ]; then DOMAIN_GOST=""; fi
  while :; do ask LPORT "Порт прокси на этом компьютере" 8080
    case "$LPORT" in ''|*[!0-9]*) warn "Нужно число"; again LPORT ;; *) break ;; esac; done
  LOCAL_GOST_PROXY="127.0.0.1:$LPORT"
fi

echo
while :; do
  ask CLIENT_NAMES "Люди — имена через пробел, латиницей (у каждого будет своя ссылка)" me
  bad=""; seen=" "
  for n in $CLIENT_NAMES; do
    printf '%s' "$n" | grep -Eq '^[A-Za-z0-9_.-]{1,32}$' || bad="$bad $n"
    case "$seen" in *" $n "*) bad="$bad $n(повтор)" ;; esac; seen="$seen$n "
  done
  [ -n "$CLIENT_NAMES" ] && [ -z "$bad" ] && break
  warn "Не подходят:${bad:- пустой список} (только латиница, цифры, точка, дефис, подчёркивание)"; again CLIENT_NAMES
done

echo
echo "Ежедневная копия сервера. Каждый день в 13:17 этот компьютер сам заходит на сервер и сохраняет копию"
echo "(люди и их ключи, настройки панели, сертификаты) в папку backups/. Если сервер умрёт или его заблокируют,"
echo "restore.sh поднимет всё на новой VPS из последней копии — и ссылки у людей не поменяются."
echo "Без расписания копию нужно снимать самому: ./backup.sh — особенно после того, как добавили людей."
if is_wsl; then
  echo "На Windows это задача в Планировщике заданий: она запускает WSL, и на несколько секунд открывается окно терминала."
elif [ "$OS" = Darwin ]; then
  echo "На Mac это задача launchd: если компьютер спал, копия снимется после пробуждения."
elif command -v crontab >/dev/null 2>&1; then
  echo "На Linux это строка в cron."
else
  echo "На Linux это строка в cron, но cron здесь не установлен: поставьте его (sudo apt install cron) — можно и позже."
fi
SCHED=no
if yes_no SCHED_Q "Включить ежедневную копию?" y; then SCHED=yes; fi

hdr "Проверка"
echo "  Сервер:            $SERVER_IP"
echo "  VPN и заглушка:    $DOMAIN_SNI"
echo "  Подписка и панель: $DOMAIN_SUB"
echo "  Запасной домен:    ${DOMAIN_SPARE:-нет}"
echo "  DNS:               $(dns_label)"
if gost_on; then echo "  GOST:              $(gost_host):$GOST_PORT, на этом компьютере — $LOCAL_GOST_PROXY"; else echo "  GOST:              нет"; fi
echo "  Люди:              $CLIENT_NAMES"
if [ "$SCHED" = yes ]; then echo "  Ежедневная копия:  да, в 13:17"; else echo "  Ежедневная копия:  нет — вручную: ./backup.sh"; fi
REQ_NAMES="$(dns_names)"   # these must point at the server before Let's Encrypt issues the certificates
if [ "$DRY" = 1 ]; then
  hdr "DNS сейчас"
  # shellcheck disable=SC2086
  dns_status "$SERVER_IP" $REQ_NAMES $DOMAIN_SPARE
else
  confirm "Ставить?"
  case "$DNS_PROVIDER" in duckdns|cloudflare) dns_save_token "$DNS_TOKEN" ;; esac
  hdr "DNS"
  # shellcheck disable=SC2086
  dns_point "$SERVER_IP" $REQ_NAMES $DOMAIN_SPARE || true
fi

# ------------------------------------------------------------------ access to the server
hdr "Доступ к серверу"
SSH_KEY="${INSTALL_SSH_KEY:-$HOME/.ssh/vps_reality_ed25519}"
if [ ! -s "$SSH_KEY" ] && [ "$DRY" = 1 ]; then   # a check run leaves no key behind: a throwaway one is enough to probe SSH
  DRY_KEY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vr-key.XXXXXX")" || die "mktemp"
  SSH_KEY="$DRY_KEY_DIR/id"
fi
if [ ! -s "$SSH_KEY" ]; then
  mkdir -p "$(dirname "$SSH_KEY")"; chmod 700 "$(dirname "$SSH_KEY")"
  ssh-keygen -q -t ed25519 -N '' -C vps-reality -f "$SSH_KEY" || die "Не создал SSH-ключ $SSH_KEY"
  ok "Создан SSH-ключ $SSH_KEY"
fi
if [ "$DRY" = 0 ]; then ssh-keygen -R "$SERVER_IP" -f "$VR_KNOWN_HOSTS" >/dev/null 2>&1 || true; fi
HKA=""; TARGET_IP="$SERVER_IP"; ROUTES="direct proxy proxy-self tls"
connect_new "$SERVER_IP"
if [ "$KEY_ACCESS" = 1 ]; then
  remote_os_check "$SERVER_IP"
  if vssh_t 30 'systemctl cat x-ui.service >/dev/null 2>&1 || grep -qs ":7443" /etc/caddy/Caddyfile' 2>/dev/null; then
    warn "На сервере уже стоят 3X-UI или Caddy от прошлой установки."
    [ "$DRY" = 1 ] || confirm_hard "Продолжить? Установка перенастроит их (клиенты из прошлой установки останутся в панели)"
  fi
fi
if [ "$DRY" = 1 ]; then ok "Проверка пройдена. В режиме --dry-run ничего не меняю."; exit 0; fi
# shellcheck disable=SC2086
if [ -n "$(dns_left "$SERVER_IP" $REQ_NAMES)" ]; then
  hdr "Ожидание DNS"
  # shellcheck disable=SC2086
  dns_wait "$SERVER_IP" $REQ_NAMES \
    || die "Пока домены не указывают на $SERVER_IP, Let's Encrypt не выдаст сертификаты. Поправьте DNS и запустите ./install.sh ещё раз"
fi

# ------------------------------------------------------------------ secrets (kept for a re-run of the same install)
SECRETS="$VR_PRIVATE/install.env"
CLIENTS=""
if [ -s "$SECRETS" ] && [ "$(meta_get SERVER_IP "$SECRETS")" = "$SERVER_IP" ]; then
  # shellcheck disable=SC1090
  . "$SECRETS"
  log "Продолжаю прошлую установку на $SERVER_IP: пароли, пути и ключи людей — прежние"
else
  XUI_USER="u$(rand_hex 5)"; XUI_PASS="$(rand_hex 16)"; XUI_PATH="$(rand_hex 12)"; SUB_PATH="$(rand_hex 8)"
  GOST_USER="g$(rand_hex 5)"; GOST_PASS="$(rand_hex 16)"
fi
for n in $CLIENT_NAMES; do
  case " $CLIENTS " in *" $n:"*) ;; *) CLIENTS="$CLIENTS $n:$(new_uuid):$(rand_hex 8)" ;; esac
done
CLIENTS="${CLIENTS# }"
{ printf 'SERVER_IP=%s\n' "$SERVER_IP"
  for v in XUI_USER XUI_PASS XUI_PATH SUB_PATH GOST_USER GOST_PASS CLIENTS; do eval "printf '%s=%q\n' $v \"\$$v\""; done
} > "$SECRETS"
chmod 600 "$SECRETS"

# ------------------------------------------------------------------ the bundle for the server
ago()  { perl -MPOSIX -e 'print strftime("%Y-%m-%d", gmtime(time - 86400 * $ARGV[0]))' "$1"; }
agoh() { perl -MPOSIX -e 'setlocale(LC_TIME, "C"); my $s = strftime("%e %B %Y", gmtime(time - 86400 * $ARGV[0])); $s =~ s/^ +//; print $s' "$1"; }
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/vr-stage.XXXXXX")" || die "mktemp"
cp "$VR_LIB/server_lib.sh" "$VR_LIB/remote_install.sh" "$VR_LIB/subpage-extras.sh" "$STAGE/" || die "Не собрал файлы для сервера"
sed -e "s/{{SNI}}/$DOMAIN_SNI/g" -e "s/{{SUB}}/$DOMAIN_SUB/g" \
    -e "s/{{PANEL_PATH}}/$XUI_PATH/g" -e "s/{{SUB_PATH}}/$SUB_PATH/g" "$VR_LIB/Caddyfile.tmpl" > "$STAGE/Caddyfile"
# the decoy site: its own name and dates for every install, so no two installs serve the same page
cp -R "$VR_LIB/decoy" "$STAGE/decoy"
a1=$((20 + RANDOM % 40)); a2=$((a1 + 60 + RANDOM % 70)); a3=$((a2 + 60 + RANDOM % 90))
brand="$(printf '%s' "$DOMAIN_SNI" | awk -F. '{ l = $1; if ((l == "www" || l == "vpn" || l == "proxy") && NF > 2) l = $2; print l }' | tr -cd 'a-z0-9-' | sed 's/-lab$//')"
[ -n "$brand" ] || brand=notes
D1="$(ago $a1)"; D2="$(ago $a2)"; D3="$(ago $a3)"; H1="$(agoh $a1)"; H2="$(agoh $a2)"; H3="$(agoh $a3)"; YEAR="$(date +%Y)"
find "$STAGE/decoy" -type f \( -name '*.html' -o -name '*.svg' \) | while IFS= read -r f; do
  sed -e "s/{{SITE}}/$brand-lab/g" -e "s/{{BRAND}}/$brand/g" -e "s/{{YEAR}}/$YEAR/g" \
      -e "s/{{D1H}}/$H1/g" -e "s/{{D2H}}/$H2/g" -e "s/{{D3H}}/$H3/g" \
      -e "s/{{D1}}/$D1/g" -e "s/{{D2}}/$D2/g" -e "s/{{D3}}/$D3/g" "$f" > "$f.new" && mv "$f.new" "$f"
done
{ for v in XUI_USER XUI_PASS XUI_PATH SUB_PATH GOST_USER GOST_PASS CLIENTS; do eval "printf '%s=%q\n' $v \"\$$v\""; done
  printf 'DECOY_DATE=%q\n' "$D1 12:00"
} > "$STAGE/secrets.env"
mkdir -p "$STAGE/artifacts" "$VR_ARTIFACTS"
if [ ! -s "$VR_ARTIFACTS/x-ui-install-$XUI_VERSION.sh" ]; then
  curl --noproxy '*' -fsSL --max-time 60 -o "$VR_ARTIFACTS/x-ui-install-$XUI_VERSION.sh" \
    "https://raw.githubusercontent.com/MHSanaei/3x-ui/$XUI_VERSION/install.sh" 2>/dev/null || rm -f "$VR_ARTIFACTS/x-ui-install-$XUI_VERSION.sh"
fi
if [ -s "$VR_ARTIFACTS/x-ui-install-$XUI_VERSION.sh" ]; then cp "$VR_ARTIFACTS/x-ui-install-$XUI_VERSION.sh" "$STAGE/artifacts/x-ui-install.sh"; fi

# ------------------------------------------------------------------ install on the server
R_NEW_IP="$SERVER_IP"; R_XUI_VERSION="$XUI_VERSION"; R_XRAY_VERSION="$XRAY_VERSION"; R_EXTRA_PORTS=""
if [ "$SSH_ROUTE" = tls ]; then R_EXTRA_PORTS="$TLS_SSH_PORT"; fi
hdr "Установка на сервер $SERVER_IP (обычно 10–15 минут)"
remote_job remote_install.sh install "$STAGE"; rc=$?
rm -rf "$STAGE"; STAGE=""
confirm_access "$SERVER_IP"
remote_result "$rc" "Установка"
remote_cleanup

# ------------------------------------------------------------------ this computer: config, private files, schedule
{ printf '# Создан install.sh %s. restore.sh сам меняет SERVER_IP, DOMAIN_SNI и DOMAIN_SPARE.\n' "$(date '+%Y-%m-%d %H:%M')"
  printf 'SERVER_IP=%s\n' "$SERVER_IP"
  printf 'SSH_KEY=%s\n' "$(printf '%s' "$SSH_KEY" | sed "s#^$HOME/#~/#")"
  printf '# домен подписки и панели: он в ссылках у людей, не меняется\nDOMAIN_SUB=%s\n' "$DOMAIN_SUB"
  printf '# домен VPN и сайта-заглушки (restore.sh new-sni меняет его на запасной)\nDOMAIN_SNI=%s\n' "$DOMAIN_SNI"
  printf '# запасной домен для restore.sh new-sni (пусто — нет)\nDOMAIN_SPARE=%s\n' "$DOMAIN_SPARE"
  printf '# домены VPN, заблокированные раньше (для справки)\nBURNED_SNI=\n'
  printf '# кто меняет A-записи: manual | duckdns | cloudflare | hook (токен — в private/dns.env)\n'
  printf 'DNS_PROVIDER=%s\nDNS_HOOK=%q\n' "$DNS_PROVIDER" "$DNS_HOOK"
  printf '# GOST: yes/no, порт на сервере, свой домен (пусто — домен подписки), прокси на этом компьютере\n'
  printf 'GOST_ENABLED=%s\nGOST_PORT=%s\nDOMAIN_GOST=%s\nLOCAL_GOST_PROXY=%s\n' "$GOST_ENABLED" "$GOST_PORT" "$DOMAIN_GOST" "$LOCAL_GOST_PROXY"
} > "$VR_CONFIG"
chmod 600 "$VR_CONFIG"
load_config

PANEL_URL="https://$DOMAIN_SUB/$XUI_PATH/"
printf 'Панель 3X-UI: %s\nЛогин:  %s\nПароль: %s\n' "$PANEL_URL" "$XUI_USER" "$XUI_PASS" > "$VR_PRIVATE/panel.txt"
: > "$VR_PRIVATE/clients.txt"
for c in $CLIENTS; do
  n="${c%%:*}"; s="${c##*:}"
  printf '%-16s https://%s/%s/%s\n' "$n" "$DOMAIN_SUB" "$SUB_PATH" "$s" >> "$VR_PRIVATE/clients.txt"
done
if gost_on; then
  GOST_URL="http+wss://$GOST_USER:$GOST_PASS@$(gost_host):$GOST_PORT"
  cat > "$VR_PRIVATE/gost-client.sh" <<EOF
#!/bin/sh
# Клиент GOST на этом компьютере (нужен Docker): прокси http://$LOCAL_GOST_PROXY
docker rm -f gost-client >/dev/null 2>&1
exec docker run -d --name gost-client --restart unless-stopped -p $LOCAL_GOST_PROXY:8080 --dns 1.1.1.1 --dns 77.88.8.8 \\
  gogost/gost:latest -L "http://:8080" -F "$GOST_URL"
EOF
  chmod 700 "$VR_PRIVATE/gost-client.sh"
fi
chmod 600 "$VR_PRIVATE/panel.txt" "$VR_PRIVATE/clients.txt"

hdr "Копии"
# the first copy is taken in any case: without it restore.sh has nothing to rebuild from
"$VR_HOME/backup.sh" || warn "Первая копия не снялась — снимите её позже: $VR_HOME/backup.sh"
SCHED_OK=no
if [ "$SCHED" = yes ]; then
  if sched_install; then SCHED_OK=yes; fi
else
  log "Ежедневная копия не включена — так вы выбрали"
fi

if gost_on && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  echo
  if docker ps -a --format '{{.Names}}' | grep -qx gost-client; then
    warn "Контейнер gost-client на этом компьютере уже есть — не трогаю. Свой клиент: $VR_PRIVATE/gost-client.sh"
  elif port_busy "${LOCAL_GOST_PROXY##*:}"; then
    warn "Порт ${LOCAL_GOST_PROXY##*:} на этом компьютере занят — клиент GOST не запускаю. Скрипт клиента: $VR_PRIVATE/gost-client.sh"
  elif yes_no GOST_CLIENT_Q "Запустить клиент GOST на этом компьютере (Docker)?" y; then
    if "$VR_PRIVATE/gost-client.sh" >/dev/null && sleep 3 && local_proxy_ok; then ok "Прокси работает: http://$LOCAL_GOST_PROXY"
    else warn "Клиент GOST запущен, но прокси пока не отвечает — проверьте через минуту"; fi
  fi
fi

hdr "Готово"
cat <<EOF
Панель 3X-UI:  $PANEL_URL
  логин $XUI_USER, пароль $XUI_PASS   (сохранено в private/panel.txt)

Ссылки на подписку — каждому свою (сохранено в private/clients.txt):
$(sed 's/^/  /' "$VR_PRIVATE/clients.txt")

В приложении: «Добавить подписку» (или «+» → «Из буфера») и вставить ссылку целиком.
  iPhone, iPad, Mac — Happ, Streisand или Karing;  Android — Happ, v2rayNG или Karing;
  Windows — Happ, v2rayN, Hiddify или Karing;  Linux — Karing.
EOF
if gost_on; then
  cat <<EOF

GOST: прокси для компьютера — http://$LOCAL_GOST_PROXY (клиент в Docker: private/gost-client.sh).
  Другим компьютерам — тот же скрипт или параметр -F "http+wss://логин:пароль@$(gost_host):$GOST_PORT" из него.
EOF
fi
echo
if [ "$SCHED_OK" = yes ]; then
  echo "Копии сервера снимаются сами каждый день в backups/."
else
  if [ "$SCHED" = yes ]; then echo "Ежедневная копия не включилась (причина выше) — пока снимайте копию сами: ./backup.sh"
  else echo "Ежедневная копия выключена — снимайте копию сами: ./backup.sh, особенно после того, как добавили людей в панели."; fi
  echo "Включить расписание: ./backup.sh --install-schedule"
fi
cat <<EOF
Если сервер умрёт или сменится IP — README, раздел «Что случилось».
Папка теперь содержит ключи от сервера: не пересылайте её. Поделиться набором — ./pack.sh (соберёт архив без них).
Журнал установки: $LOGFILE
EOF
