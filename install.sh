#!/bin/bash
# Первая установка VPN-сервера с нуля. Запускается один раз из этой папки:
#   ./install.sh             вопросы → DNS → VPN на сервере → первая копия → меню «Что ещё сделать?»
#   ./install.sh --dry-run   только вопросы и проверки (доступ к серверу, DNS); ничего не меняется
# Получится: VLESS + Reality на 443 (маскировка под собственный сайт-заглушку), панель 3X-UI и подписки на вашем
# домене. Людей добавляет ./clients.sh, прокси (GOST для компьютера, MTProto для Telegram) ставит ./proxy.sh —
# установка предложит и то и другое в конце. Подробности — README.md.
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
XUI_VERSION=v3.11.0        # проверенные версии; менять осознанно
XRAY_VERSION=v26.11.9

case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

again() { unset "INSTALL_$1"; }   # an answer given in advance did not fit: ask in the terminal
domain_q() { # VAR "Вопрос" [optional] — a full domain name
  local v
  while :; do
    ui_input "$1" "$2"; eval "v=\$$1"; v="$(norm_domain "$v")"
    if [ -z "$v" ] && [ "${3:-}" = optional ]; then eval "$1=''"; return 0; fi
    if is_fqdn "$v"; then eval "$1=\$v"; return 0; fi
    if printf '%s' "$v" | LC_ALL=C grep -q '[^ -~]'; then   # letters outside ASCII: a Cyrillic (.рф) domain
      ui_retry "Домен кириллицей — в виде xn--…: пример.рф → xn--e1afmkfd.xn--p1ai"
    else
      ui_retry "Нужно полное имя домена, например notes.example.com или name.duckdns.org"
    fi
    again "$1"
  done
}
sched_explain() {
  cat <<'EOF'

  Ежедневная копия: каждый день в 13:17 этот компьютер сам заходит на сервер
  и сохраняет копию (люди и их ключи, настройки панели, сертификаты, прокси)
  в папку backups/. Если сервер умрёт или его заблокируют, restore.sh поднимет
  всё на новой VPS из последней копии — ссылки у людей не поменяются.
EOF
  if is_wsl; then printf '  На Windows это задача в Планировщике заданий: она запускает WSL,\n  и на несколько секунд открывается окно терминала.\n'
  elif [ "$OS" = Darwin ]; then echo "  На Mac это задача launchd: если компьютер спал, копия снимется после пробуждения."
  else echo "  На Linux это строка в cron."; fi
}

# ------------------------------------------------------------------ questions
ui_splash install
export UI_LOG="$LOGFILE" UI_COMPACT=1   # clients.sh and proxy.sh started from here: the same log, a one-line title
if [ -f "$VR_CONFIG" ]; then
  warn "В этой папке уже есть установка ($VR_CONFIG)."
  warn "Восстановление и переезд — это restore.sh (см. README). Новая установка перезапишет config.env и private/."
  [ "$DRY" = 1 ] || confirm_hard "Ставить заново?"
fi
cat <<'EOF'
  Понадобится:
    • VPS: свежая Ubuntu 24.04/26.04 или Debian 12, x86_64 или ARM,
      от 1 ГБ памяти, с IPv4 и паролем root;
    • два имени домена: для VPN (на нём будет сайт-заглушка) и для подписки
      и панели. Подойдут поддомены вашего домена (notes.example.com,
      sub.example.com) или бесплатные имена DuckDNS — лучше нейтральные,
      без «vpn» и «proxy». Третье, запасное, пригодится, если домен VPN
      заблокируют (можно не заводить);
    • доступ к DNS-записям этих доменов — чтобы направить их на сервер
      сейчас и при переездах.

EOF
while :; do ui_input SERVER_IP "IP сервера"; is_ipv4 "$SERVER_IP" && break; ui_retry "Это не IPv4-адрес — нужны четыре числа через точку, например 203.0.113.10"; again SERVER_IP; done
domain_q DOMAIN_SNI "Домен для VPN и сайта-заглушки"
while :; do domain_q DOMAIN_SUB "Домен для подписки и панели"; [ "$DOMAIN_SUB" != "$DOMAIN_SNI" ] && break
  ui_retry "Нужен другой домен, не $DOMAIN_SNI"; again DOMAIN_SUB; done
while :; do domain_q DOMAIN_SPARE "Запасной домен для VPN (пусто — без него)" optional
  { [ -z "$DOMAIN_SPARE" ] || { [ "$DOMAIN_SPARE" != "$DOMAIN_SNI" ] && [ "$DOMAIN_SPARE" != "$DOMAIN_SUB" ]; }; } && break
  ui_retry "Запасной домен должен отличаться от двух первых"; again DOMAIN_SPARE; done

all_duck=yes
for d in $DOMAIN_SNI $DOMAIN_SUB $DOMAIN_SPARE; do case "$d" in *.duckdns.org) ;; *) all_duck=no ;; esac; done
def=manual; if [ "$all_duck" = yes ]; then def=duckdns; fi
DNS_HOOK=""; DNS_TOKEN=""
ui_choose DNS_PROVIDER "Как направлять домены на сервер?" "$def" \
  "manual|Вы сами, у регистратора|скрипты покажут, какие записи прописать" \
  "duckdns|Скрипты, через DuckDNS|нужен токен со страницы duckdns.org" \
  "cloudflare|Скрипты, через Cloudflare|нужен API-токен с правом Zone → DNS → Edit" \
  "hook|Скрипты, через вашу программу|она вызывается как «программа домен IP»"
case "$DNS_PROVIDER" in
  duckdns)
    if [ "$all_duck" = no ]; then ui_note "Не все домены на duckdns.org — для остальных скрипты покажут, что прописать вручную"; fi
    while :; do ui_input DNS_TOKEN "Токен DuckDNS" "" -s
      printf '%s' "$DNS_TOKEN" | grep -Eq '^[0-9a-fA-F-]{30,40}$' && break
      ui_retry "Не похоже на токен DuckDNS — он выглядит как 1a2b3c4d-…"; again DNS_TOKEN; done ;;
  cloudflare)
    perl -MJSON::PP -e 1 2>/dev/null || die "Для Cloudflare нужен perl с модулем JSON::PP"
    while :; do ui_input DNS_TOKEN "API-токен Cloudflare" "" -s
      printf '%s' "$DNS_TOKEN" | grep -Eq '^[A-Za-z0-9_-]{30,}$' && break
      ui_retry "Не похоже на API-токен Cloudflare"; again DNS_TOKEN; done
    if dns_cloudflare_verify; then ok "Cloudflare принял токен"; else warn "Если токен неверный, записи придётся прописать вручную"; fi ;;
  hook)
    while :; do ui_input DNS_HOOK "Путь к программе"
      DNS_HOOK="$(abs_path "$DNS_HOOK")"
      [ -x "$DNS_HOOK" ] && break
      ui_retry "Файл $DNS_HOOK не найден или не исполняемый (chmod +x)"; again DNS_HOOK; done ;;
esac

ui_choose SETUP "Что ставим?" vpn \
  "vpn|Только VPN|VLESS + Reality, панель 3X-UI и подписки" \
  "proxy|VPN и прокси|после VPN выберете: GOST для компьютера или MTProto для Telegram"

GOST_ENABLED=no; GOST_PORT=8443; DOMAIN_GOST=""; LOCAL_GOST_PROXY=""
if [ "$SETUP" = proxy ]; then what="VPN, затем прокси"; else what="VPN"; fi
ui_box "Проверка" \
       "Сервер            $SERVER_IP" \
       "VPN и заглушка    $DOMAIN_SNI" \
       "Подписка, панель  $DOMAIN_SUB" \
       "Запасной домен    ${DOMAIN_SPARE:-нет}" \
       "DNS               $(dns_label)" \
       "Ставим            $what" \
       "" \
       "Людей и ежедневную копию предложу в конце."
REQ_NAMES="$(dns_names)"   # these must point at the server before Let's Encrypt issues the certificates
if [ "$DRY" = 1 ]; then
  hdr "DNS сейчас"
  # shellcheck disable=SC2086
  dns_status "$SERVER_IP" $REQ_NAMES $DOMAIN_SPARE
else
  ui_confirm GO "Ставить?" y || die "Отменено"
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
    [ "$DRY" = 1 ] || confirm_hard "Продолжить? Установка перенастроит их (люди из прошлой установки останутся в панели)"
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
if [ -s "$SECRETS" ] && [ "$(meta_get SERVER_IP "$SECRETS")" = "$SERVER_IP" ]; then
  # shellcheck disable=SC1090
  . "$SECRETS"
  log "Продолжаю прошлую установку на $SERVER_IP: логин, пароль и адреса панели — прежние"
else
  XUI_USER="u$(rand_hex 5)"; XUI_PASS="$(rand_hex 16)"; XUI_PATH="$(rand_hex 12)"; SUB_PATH="$(rand_hex 8)"
fi
{ printf 'SERVER_IP=%s\n' "$SERVER_IP"
  for v in XUI_USER XUI_PASS XUI_PATH SUB_PATH; do eval "printf '%s=%q\n' $v \"\$$v\""; done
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
{ for v in XUI_USER XUI_PASS XUI_PATH SUB_PATH; do eval "printf '%s=%q\n' $v \"\$$v\""; done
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
hdr "Установка VPN на сервер $SERVER_IP (обычно 10–15 минут)"
remote_job remote_install.sh install "$STAGE"; rc=$?
rm -rf "$STAGE"; STAGE=""
confirm_access "$SERVER_IP"
remote_result "$rc" "Установка"
remote_cleanup

# ------------------------------------------------------------------ this computer: config, private files
{ printf '# Создан install.sh %s. restore.sh сам меняет SERVER_IP, DOMAIN_SNI и DOMAIN_SPARE, proxy.sh — строки GOST.\n' "$(date '+%Y-%m-%d %H:%M')"
  printf 'SERVER_IP=%s\n' "$SERVER_IP"
  printf 'SSH_KEY=%s\n' "$(printf '%s' "$SSH_KEY" | sed "s#^$HOME/#~/#")"
  printf '# домен подписки и панели: он в ссылках у людей, не меняется\nDOMAIN_SUB=%s\n' "$DOMAIN_SUB"
  printf '# домен VPN и сайта-заглушки (restore.sh new-sni меняет его на запасной)\nDOMAIN_SNI=%s\n' "$DOMAIN_SNI"
  printf '# запасной домен для restore.sh new-sni (пусто — нет)\nDOMAIN_SPARE=%s\n' "$DOMAIN_SPARE"
  printf '# домены VPN, заблокированные раньше (для справки)\nBURNED_SNI=\n'
  printf '# кто меняет A-записи: manual | duckdns | cloudflare | hook (токен — в private/dns.env)\n'
  printf 'DNS_PROVIDER=%s\nDNS_HOOK=%q\n' "$DNS_PROVIDER" "$DNS_HOOK"
  printf '# клиент GOST на этом компьютере (ставит ./proxy.sh): yes/no, порт GOST на сервере, прокси на этом компьютере\n'
  printf 'GOST_ENABLED=%s\nGOST_PORT=%s\nDOMAIN_GOST=%s\nLOCAL_GOST_PROXY=%s\n' "$GOST_ENABLED" "$GOST_PORT" "$DOMAIN_GOST" "$LOCAL_GOST_PROXY"
} > "$VR_CONFIG"
chmod 600 "$VR_CONFIG"
load_config
PANEL_URL="https://$DOMAIN_SUB/$XUI_PATH/"
printf 'Панель 3X-UI: %s\nЛогин:  %s\nПароль: %s\n' "$PANEL_URL" "$XUI_USER" "$XUI_PASS" > "$VR_PRIVATE/panel.txt"
chmod 600 "$VR_PRIVATE/panel.txt"

hdr "Первая копия сервера"
# taken in any case: without it restore.sh has nothing to rebuild from
"$VR_HOME/backup.sh" || warn "Первая копия не снялась — снимите её позже: ./backup.sh"

if [ "$SETUP" = proxy ]; then
  hdr "Прокси"
  ui_choose PROXY_KIND "Какой прокси поставить?" gost \
    "gost|GOST|прокси для компьютера: браузер, программы, консоль" \
    "mtproto|MTProto|прокси для Telegram, людям одна ссылка"
  "$VR_HOME/proxy.sh" add "$PROXY_KIND" || warn "Прокси не поставился — попробуйте ещё раз: ./proxy.sh"
fi

# ------------------------------------------------------------------ what else
SCHED_OK=no; PEOPLE=no
while :; do
  set -- "clients|Добавить людей|у каждого будет своя ссылка на подписку"
  if [ "$SCHED_OK" = no ]; then set -- "$@" "schedule|Включить ежедневную копию|чтобы поднять всё на новой VPS, если эта умрёт"; fi
  set -- "$@" "proxy|Прокси|GOST для компьютера, MTProto для Telegram" "done|Готово"
  if [ "$PEOPLE" = no ]; then next_def=clients; elif [ "$SCHED_OK" = no ]; then next_def=schedule; else next_def=done; fi
  echo
  ui_choose NEXT "Что ещё сделать?" "$next_def" "$@"
  case "$NEXT" in
    clients)  "$VR_HOME/clients.sh" add; if [ -s "$VR_PRIVATE/clients.txt" ]; then PEOPLE=yes; fi ;;
    schedule) sched_explain; if sched_install; then SCHED_OK=yes; fi ;;
    proxy)    "$VR_HOME/proxy.sh" ;;
    *) break ;;
  esac
  if [ -n "${INSTALL_NEXT+x}" ]; then break; fi   # an answer given in advance: one round only
done

set -- "Панель 3X-UI   $PANEL_URL" \
       "               логин   $XUI_USER" \
       "               пароль  $XUI_PASS" \
       "               (всё это — в private/panel.txt)" \
       "" \
       "Люди           ./clients.sh — добавить и показать их ссылки" \
       "Прокси         ./proxy.sh — GOST для компьютера, MTProto для Telegram"
if [ "$SCHED_OK" = yes ]; then set -- "$@" "Копии          снимаются сами каждый день в backups/"
else set -- "$@" "Копии          ./backup.sh — снять сейчас" "               ./backup.sh --install-schedule — каждый день"; fi
set -- "$@" "Что случилось  README, раздел «Что случилось»"
ui_box "Готово" "$@"
LOGREL="${LOGFILE#"$VR_HOME"/}"
cat <<EOF

  В приложении — «Добавить подписку» и вставить ссылку целиком,
  или просто открыть ссылку в браузере телефона.
    iPhone, iPad, Mac — Happ, Streisand или Karing
    Android — Happ, v2rayNG или Karing
    Windows — Happ, v2rayN, Hiddify или Karing;  Linux — Karing
  Папка теперь содержит ключи от сервера: не пересылайте её.
  Поделиться набором — ./pack.sh (соберёт архив без ключей).
  Журнал установки: $LOGREL
EOF
