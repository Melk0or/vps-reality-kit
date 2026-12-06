# shellcheck shell=bash
# Questions in the terminal: menus with arrows + Enter, yes/no, text fields — drawn by gum
# (https://github.com/charmbracelet/gum, MIT). Sourced after common.sh.
#
# gum is one binary. The pinned release below is downloaded once from GitHub (reachable from Russian and foreign
# networks alike), checked against the release checksums and kept in .tools/ of this folder; a gum already in PATH
# is the fallback. Without a terminal, without gum, or if gum fails, the same questions are asked as plain prompts.
# Any answer can be given in advance as INSTALL_<NAME>=value (tests, automation); VR_PLAIN_UI=1 turns gum off.
# Esc or Ctrl+C in a menu stops the script.
GUM_VERSION=2.0.2
GUM_SHA_Darwin_arm64=4777a69b1170b8db23c95d5889fb32186cfda1a3ac950d339aa17e3513633890
GUM_SHA_Darwin_x86_64=5374966c7c7199ea879fcaa525ddc6d447a098d3d35496e430a9a1ef38d30485
GUM_SHA_Linux_arm64=8ebf8b54ec1e8c81f2bb58b59ff9b70998186a4d11375f0cf357b80e0ccfa1d5
GUM_SHA_Linux_x86_64=d842e06d93dbed90af48cb8dd10698db6f22e331fc40346bb37bbc753109edc2
GUM=""; GUM_TRIED=0

ui_tty() { (: </dev/tty) 2>/dev/null; }
ui_fetch() { # URL FILE — directly, then through the local GOST proxy if there is one
  curl -fsSL --max-time 120 -o "$2" "$1" 2>/dev/null && return 0
  [ -n "${LOCAL_GOST_PROXY:-}" ] && curl -fsSL --max-time 120 -x "http://$LOCAL_GOST_PROXY" -o "$2" "$1" 2>/dev/null
}
ui_gum() { # 0 = gum can draw here (GUM is set); tries to get it only once per run
  if [ -n "$GUM" ]; then return 0; fi
  if [ "$GUM_TRIED" = 1 ] || [ "${VR_PLAIN_UI:-0}" = 1 ] || ! ui_tty; then return 1; fi
  GUM_TRIED=1
  local arch plat sha dir tgz unp bin
  case "$(uname -m)" in arm64|aarch64) arch=arm64 ;; x86_64|amd64) arch=x86_64 ;; *) arch="" ;; esac
  plat="$(uname -s)_$arch"; dir="$VR_HOME/.tools/gum-$GUM_VERSION"
  if [ -x "$dir/gum" ]; then GUM="$dir/gum"; return 0; fi
  eval "sha=\${GUM_SHA_$plat:-}"
  if [ -n "$arch" ] && [ -n "$sha" ]; then
    printf 'Скачиваю gum — меню со стрелками (≈5 МБ, один раз)…\n'
    tgz="$(mktemp "${TMPDIR:-/tmp}/vr-gum.XXXXXX")" && unp="$(mktemp -d "${TMPDIR:-/tmp}/vr-gum.XXXXXX")" || return 1
    if ui_fetch "https://github.com/charmbracelet/gum/releases/download/v$GUM_VERSION/gum_${GUM_VERSION}_$plat.tar.gz" "$tgz" \
       && [ "$(sha256_of "$tgz")" = "$sha" ] && tar -xzf "$tgz" -C "$unp" 2>/dev/null; then
      bin="$(find "$unp" -type f -name gum | head -1)"
      if [ -n "$bin" ] && mkdir -p "$dir" && mv "$bin" "$dir/gum" && chmod 755 "$dir/gum"; then GUM="$dir/gum"; fi
    fi
    rm -rf "$tgz" "$unp"
  fi
  if [ -z "$GUM" ] && command -v gum >/dev/null 2>&1; then GUM="$(command -v gum)"; fi
  if [ -z "$GUM" ]; then warn "gum не скачался — вопросы будут без меню (вводом)"; return 1; fi
  return 0
}
gum_run() { "$GUM" "$@" </dev/tty 2>/dev/tty; }   # the menu on the terminal, the answer on stdout
ui_preset() { # VAR -> __set (x if INSTALL_VAR is defined) and __pre (its value)
  eval "__set=\${INSTALL_$1+x}; __pre=\${INSTALL_$1:-}"
}
ui_gum_failed() { GUM=""; warn "Меню не открылось — спрашиваю вводом"; }

# ui_choose VAR "Вопрос" DEFAULT "value|Подпись" ... — one of the values into VAR
ui_choose() {
  local __var="$1" __q="$2" __def="$3" __o __v="" __rc __set="" __pre="" __n __i=1 __lab="" __deflab=""
  shift 3
  ui_preset "$__var"
  if [ -n "$__set" ]; then
    __v="${__pre:-$__def}"
  elif ui_gum; then
    local -a __items=()
    for __o in "$@"; do
      __items+=("${__o#*|}|${__o%%|*}")
      if [ "${__o%%|*}" = "$__def" ]; then __deflab="${__o#*|}"; fi
    done
    __v="$(gum_run choose --header "$__q" --label-delimiter '|' ${__deflab:+--selected "$__deflab"} "${__items[@]}")"; __rc=$?
    case "$__rc" in 0) ;; 1|130) die "Отменено" ;; *) ui_gum_failed; __v="" ;; esac
  fi
  if [ -z "$__v" ]; then
    printf '%s\n' "$__q"
    __n=0
    for __o in "$@"; do
      __n=$((__n + 1)); printf '  %d) %s\n' "$__n" "${__o#*|}"
      if [ "${__o%%|*}" = "$__def" ]; then __i=$__n; fi
    done
    while :; do
      printf 'Номер [%s]: ' "$__i"; IFS= read -r __rc </dev/tty || die "Нужен терминал"
      __rc="${__rc:-$__i}"
      case "$__rc" in *[!0-9]*) ;; *) if [ "$__rc" -ge 1 ] && [ "$__rc" -le "$#" ]; then eval "__o=\${$__rc}"; __v="${__o%%|*}"; break; fi ;; esac
      warn "Нужен номер от 1 до $#"
    done
  fi
  for __o in "$@"; do if [ "${__o%%|*}" = "$__v" ]; then __lab="${__o#*|}"; fi; done
  printf '%s%s%s %s\n' "$C_D" "$__q" "$C_0" "${__lab:-$__v}"     # the answer stays on screen and in the log
  eval "$__var=\$__v"
}

# ui_confirm VAR "Вопрос" DEFAULT(y|n) — 0 = да; VAR gets y or n
ui_confirm() {
  local __var="$1" __q="$2" __def="$3" __a="" __rc __set="" __pre=""
  ui_preset "$__var"
  if [ -n "$__set" ]; then
    __a="${__pre:-$__def}"
  elif ui_gum; then
    if [ "$__def" = y ]; then gum_run confirm "$__q" --affirmative "Да" --negative "Нет" --default=true
    else gum_run confirm "$__q" --affirmative "Да" --negative "Нет" --default=false; fi
    __rc=$?
    case "$__rc" in 0) __a=y ;; 1) __a=n ;; 130) die "Отменено" ;; *) ui_gum_failed ;; esac
  fi
  if [ -z "$__a" ]; then
    printf '%s (y/n) [%s]: ' "$__q" "$__def"; IFS= read -r __a </dev/tty || die "Нужен терминал"
    __a="${__a:-$__def}"
  fi
  case "$__a" in
    y|Y|yes|д|Д|да|Да) printf '%s%s%s Да\n' "$C_D" "$__q" "$C_0"; eval "$__var=y"; return 0 ;;
  esac
  printf '%s%s%s Нет\n' "$C_D" "$__q" "$C_0"; eval "$__var=n"; return 1
}

# ui_input VAR "Вопрос" [DEFAULT] [-s] — a line of text; -s hides what is typed (tokens, passwords)
ui_input() {
  local __var="$1" __q="$2" __def="${3:-}" __secret="${4:-}" __v="" __rc=0 __set="" __pre="" __asked=0
  ui_preset "$__var"
  if [ -n "$__set" ]; then
    __v="${__pre:-$__def}"
  elif ui_gum; then
    if [ "$__secret" = -s ]; then __v="$(gum_run input --header "$__q" --password --placeholder "ввод не отображается")"
    else __v="$(gum_run input --header "$__q" --value "$__def" --placeholder "${__def:-…}")"; fi
    __rc=$?
    case "$__rc" in 0) __asked=1 ;; 1|130) die "Отменено" ;; *) ui_gum_failed; __v="" ;; esac
  fi
  if [ -z "$__set" ] && [ "$__asked" = 0 ]; then
    if [ -n "$__def" ]; then printf '%s [%s]: ' "$__q" "$__def"; else printf '%s: ' "$__q"; fi
    if [ "$__secret" = -s ]; then IFS= read -rs __v </dev/tty || die "Нужен терминал"; echo
    else IFS= read -r __v </dev/tty || die "Нужен терминал"; fi
  fi
  [ -n "$__v" ] || __v="$__def"
  if [ "$__secret" = -s ]; then printf '%s%s%s %s\n' "$C_D" "$__q" "$C_0" "${__v:+(скрыто)}"
  else printf '%s%s%s %s\n' "$C_D" "$__q" "$C_0" "${__v:-—}"; fi
  eval "$__var=\$__v"
}

# ui_box LINE... — a framed block for summaries
ui_box() {
  if ui_gum && CLICOLOR_FORCE=1 "$GUM" style --border rounded --border-foreground 6 --padding "0 2" --margin "1 0" "$@" 2>/dev/null; then
    return 0
  fi
  printf '\n'; printf '  %s\n' "$@"; printf '\n'
}
