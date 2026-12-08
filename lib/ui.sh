# shellcheck shell=bash
# How the scripts look in the terminal: a title screen, questions (menus with arrows and Enter, yes/no, text fields)
# and framed summaries. Plain bash 3.2+ in an UTF-8 terminal: nothing is downloaded. Sourced after common.sh.
#
#   ui_splash THEME            title screen: a big pixel title in a gradient (install | clients | proxy | restore);
#                              one header line instead when UI_COMPACT is set (a script started by another one)
#                              or the terminal is too narrow. ui_banner THEME — always the one line.
#   ui_choose VAR "Вопрос" DEFAULT "value|Подпись[|пояснение]"...   one of the values into VAR
#   ui_confirm VAR "Вопрос" y|n                 0 = да; VAR gets y or n
#   ui_input VAR "Вопрос" [DEFAULT] [-s]        a line of text; -s: a token or password — dots, the last 4 visible
#   ui_note "почему не подошло"                 shown inside the next question
#   ui_box "Заголовок" LINE...                  a framed block (printed on stdout, so it stays in the log)
#   ui_type_yes "Вопрос"                        0 when «да» was typed (dangerous steps)
#   ui_pause "Что сделать"                      waits for Enter
#
# Any answer can be given in advance as INSTALL_<VAR>=value (tests, automation). Without a terminal, with TERM=dumb,
# without an UTF-8 locale or with VR_PLAIN_UI=1 the same questions are plain prompts. Esc or Ctrl+C stops the script
# and gives the terminal back as it was. The answers also go to the file $UI_LOG when it is set (install.sh's log).

UI_E=$'\033'; UI_R="$UI_E[0m"; UI_B="$UI_E[1m"; UI_D="$UI_E[2m"; UI_OK="$UI_E[32m"; UI_Y="$UI_E[33m"
UI_ON=0; UI_256=0; UI_H=0; UI_CUR=0; UI_NOTE=""; UI_STTY=""; UI_KEY=""; UI_CH=""; UI_ROWS=24; UI_COLS=80
UI_PICK=""; UI_PICK_LABEL=""; UI_TEXT=""; UI_FIT=""; UI_BL=""; UI_LN=0; UI_ALINES=0; UI_GR=""; UI_ST=""; UI_FRAME=""; UI_GL=""; UI_SUBL=""
UI_THEME=""; UI_TOP=""; UI_BOT=""; UI_TITLE=""; UI_SUB=""; UI_PN=1; UI_DN=1; UI_SW=0; UI_FL=0; UI_A=""; UI_HL=""
UI_LOG="${UI_LOG:-}"
UI_PE=(""); UI_DE=(""); UI_WR=(); UI_T=(); UI_BW=(); UI_ML=(); UI_MR=()
UI_STAR=("·" "˙" "⋆" "✧" "∘" "·")
UI_PLANET=("  ▄▄▄  " " █████ " "▀▀▀▀▀▀▀" " █████ " "  ▀▀▀  ")
UI_LOCK=(" ▄▀▀▀▄ " " █   █ " "███████" "███ ███" "▀▀▀▀▀▀▀")
if [ "${BASH_VERSINFO[0]:-3}" -ge 4 ]; then UI_TO=0.05; UI_BYTES=0; else UI_TO=1; UI_BYTES=1; fi
# UI_TO: how long the rest of an Esc sequence may take. UI_BYTES: bash 3.2 (macOS) `read -n1` returns one byte, so a
# letter outside ASCII (Cyrillic: 2 bytes) has to be put together from its bytes; bash 4+ reads whole characters.

ui_tty()  { (: </dev/tty) 2>/dev/null; }
ui_utf8() { local s='ё'; [ "${#s}" = 1 ]; }
if ! ui_utf8; then   # string widths are counted in characters only under an UTF-8 locale
  for __l in C.UTF-8 en_US.UTF-8 UTF-8; do { LC_CTYPE="$__l"; } 2>/dev/null; if ui_utf8; then break; fi; done
fi
if [ "${VR_PLAIN_UI:-0}" != 1 ] && [ "${TERM:-dumb}" != dumb ] && ui_tty && ui_utf8; then UI_ON=1; fi
case "${TERM:-}:${COLORTERM:-}" in *256color*|*truecolor*|*24bit*|*kitty*|*alacritty*|*wezterm*|*ghostty*) UI_256=1 ;; esac

# ------------------------------------------------------------------ themes
ui_theme() { # THEME — words, captions and colours of a script
  local pal dim bas hl c i=0
  UI_THEME="$1"
  case "$1" in
    clients) UI_TOP=VPN; UI_BOT=USERS; UI_TITLE="Люди на VPN-сервере"; UI_SUB="люди и их ссылки на подписку"
             pal="226 220 214 208 209 210 211 212 213 177"; dim="94 130 136 95 101"; bas="33 33 31 35"; hl=16 ;;
    proxy)   UI_TOP=VPN; UI_BOT=PROXY; UI_TITLE="Прокси на VPN-сервере"; UI_SUB="GOST для компьютера · MTProto для Telegram"
             pal="190 154 118 82 46 47 48 49 50 51"; dim="22 28 29 65 72"; bas="32 32 36 36"; hl=16 ;;
    restore) UI_TOP=VPN; UI_BOT=SOS; UI_TITLE="Восстановление VPN-сервера"; UI_SUB="новый сервер · новый IP · новый домен"
             pal="196 202 208 214 220 226 220 214 208 202"; dim="52 88 94 130 95"; bas="31 31 33 33"; hl=231 ;;
    *)       UI_TOP=VPN; UI_BOT=SETUP; UI_TITLE="Установка VPN-сервера"; UI_SUB="свой VPN-сервер: установка · копии · восстановление"
             pal="87 81 75 69 63 99 135 171 207 213"; dim="60 61 67 96 102"; bas="36 36 34 35"; hl=16 ;;
  esac
  UI_PE=(); UI_DE=()
  if [ "$UI_256" = 1 ]; then
    for c in $pal; do UI_PE[i]="$UI_E[38;5;${c}m"; i=$((i + 1)); done
    i=0; for c in $dim; do UI_DE[i]="$UI_E[38;5;${c}m"; i=$((i + 1)); done
    c="${pal%% *}"; UI_A="$UI_E[38;5;${c}m"; UI_HL="$UI_E[48;5;${c}m$UI_E[38;5;${hl}m"
  else
    for c in $bas; do UI_PE[i]="$UI_E[${c}m"; i=$((i + 1)); done
    UI_DE=("$UI_D"); c="${bas%% *}"; UI_A="$UI_E[${c}m"; UI_HL="$UI_E[7m"
  fi
  UI_PN=${#UI_PE[@]}; UI_DN=${#UI_DE[@]}
  if [ -n "${C_0:-}" ]; then C_A="$UI_A"; fi   # section headers (hdr) and server lines in the same colour
}
ui_theme install

# ------------------------------------------------------------------ drawing
ui_size() { # UI_ROWS, UI_COLS of the terminal
  local s; s="$(stty size </dev/tty 2>/dev/null || true)"
  UI_ROWS="${s% *}"; UI_COLS="${s#* }"
  case "$UI_ROWS" in ''|*[!0-9]*|0) UI_ROWS=24 ;; esac
  case "$UI_COLS" in ''|*[!0-9]*|0) UI_COLS=80 ;; esac
}
ui_sync() { # output that went through a pipe (install.sh's log) reaches the screen before a question is drawn
  if [ ! -t 1 ] || [ ! -t 2 ]; then sleep 0.05; fi
}
ui_fit() { # TEXT MAX -> UI_FIT, cut with … when longer
  if [ "${#1}" -le "$2" ]; then UI_FIT="$1"; elif [ "$2" -le 1 ]; then UI_FIT="…"; else UI_FIT="${1:0:$(( $2 - 1 ))}…"; fi
}
ui_rep() { # CHAR N -> UI_FIT: CHAR repeated N times
  local s=""; if [ "$2" -gt 0 ]; then printf -v s '%*s' "$2" ''; fi; UI_FIT="${s// /$1}"
}
ui_paint() { # BLOCK LINES — draw a question over its previous frame; the cursor ends below it
  # (the caller counts the lines: in bash 3.2 counting them in a long UTF-8 string takes a quarter of a second)
  local up=""
  if [ "$UI_CUR" -gt 0 ]; then up="$UI_E[${UI_CUR}A"; fi
  printf '%s\r%s[J%s\n' "$up" "$UI_E" "$1" >/dev/tty
  UI_H=$2; UI_CUR=$2
}
ui_line() { UI_BL="$UI_BL"$'\n'"$1"; UI_LN=$((UI_LN + 1)); }   # one more line of the question being built
ui_erase() { # the question's lines go away; the cursor goes where they began
  local up=""
  if [ "$UI_CUR" -gt 0 ]; then up="$UI_E[${UI_CUR}A"; fi
  printf '%s\r%s[J' "$up" "$UI_E" >/dev/tty
  UI_H=0; UI_CUR=0
}
ui_begin() { # [cursor] — before a question: terminal size and state; Ctrl+C puts the terminal back
  ui_sync; ui_size
  UI_STTY="$(stty -g </dev/tty 2>/dev/null || true)"
  stty -echo -icanon min 1 time 0 </dev/tty 2>/dev/null || true   # keys typed between two reads are not echoed
  UI_H=0; UI_CUR=0
  if [ "${1:-}" != cursor ]; then printf '%s[?25l' "$UI_E" >/dev/tty; fi
  trap 'ui_abort' INT TERM HUP
}
ui_end() {
  ui_erase; printf '%s[?25h' "$UI_E" >/dev/tty
  if [ -n "$UI_STTY" ]; then stty "$UI_STTY" </dev/tty 2>/dev/null || true; fi
  trap - INT TERM HUP; UI_NOTE=""
}
ui_abort() { ui_end; die "Отменено"; }
ui_drain() { # keys pressed during the title animation must not answer the first question
  local s; s="$(stty -g </dev/tty 2>/dev/null)" || return 0
  stty -icanon -echo min 0 time 0 </dev/tty 2>/dev/null && dd bs=256 count=1 </dev/tty >/dev/null 2>&1
  stty "$s" </dev/tty 2>/dev/null || true
}
ui_key() { # one key -> UI_KEY: up down left right home end delete enter esc tab backspace kill word char (UI_CH) other
  local k="" s="" v=0 n=0
  UI_CH=""
  IFS= read -rsn1 k </dev/tty || { UI_KEY=esc; return 0; }
  if [ "$UI_BYTES" = 1 ] && [ -n "$k" ]; then
    printf -v v '%d' "'$k" 2>/dev/null || v=0
    if [ "$v" -lt 0 ]; then v=$(( v + 256 )); fi   # bash 3.2 gives the byte as a signed number
    if [ "$v" -ge 194 ] && [ "$v" -le 223 ]; then n=1; elif [ "$v" -ge 224 ] && [ "$v" -le 239 ]; then n=2
    elif [ "$v" -ge 240 ] && [ "$v" -le 244 ]; then n=3; fi   # the first byte of a 2-, 3- or 4-byte UTF-8 letter
    while [ "$n" -gt 0 ] && IFS= read -rsn1 -t 1 s </dev/tty; do k="$k$s"; n=$((n - 1)); done
  fi
  case "$k" in
    "$UI_E")
      if ! IFS= read -rsn1 -t "$UI_TO" s </dev/tty; then UI_KEY=esc; return 0; fi
      case "$s" in
        '['|O)
          IFS= read -rsn1 -t "$UI_TO" k </dev/tty || k=""
          case "$k" in
            A) UI_KEY=up ;; B) UI_KEY=down ;; C) UI_KEY=right ;; D) UI_KEY=left ;; H) UI_KEY=home ;; F) UI_KEY=end ;;
            Z) UI_KEY=up ;;
            [0-9])
              s="$k"
              while IFS= read -rsn1 -t "$UI_TO" k </dev/tty; do s="$s$k"; case "$k" in [0-9]|';') ;; *) break ;; esac; done
              case "$s" in '3~') UI_KEY=delete ;; '1~'|'7~') UI_KEY=home ;; '4~'|'8~') UI_KEY=end ;; *) UI_KEY=other ;; esac ;;
            *) UI_KEY=other ;;
          esac ;;
        *) UI_KEY=esc ;;
      esac ;;
    ''|$'\r'|$'\n') UI_KEY=enter ;;
    $'\t') UI_KEY=tab ;;
    $'\177'|$'\010') UI_KEY=backspace ;;
    $'\001') UI_KEY=home ;;
    $'\005') UI_KEY=end ;;
    $'\025') UI_KEY=kill ;;
    $'\027') UI_KEY=word ;;
    $'\004') UI_KEY=delete ;;
    [[:cntrl:]]) UI_KEY=other ;;
    *) UI_KEY=char; UI_CH="$k" ;;
  esac
}
ui_head() { # "Вопрос" -> UI_BL: the question line and the note for it
  ui_fit "$1" $(( UI_COLS - 5 ))
  UI_BL="  ${UI_A}◆$UI_R $UI_B$UI_FIT$UI_R"; UI_LN=1
  if [ -n "$UI_NOTE" ]; then
    ui_fit "$UI_NOTE" $(( UI_COLS - 7 ))
    ui_line "    ${UI_Y}▲ $UI_FIT$UI_R"
  fi
}
ui_hint() { ui_fit "$1" $(( UI_COLS - 5 )); ui_line "    $UI_D$UI_FIT$UI_R"; }
ui_answer() { # "Вопрос" "Ответ" — what stays on screen after a question (and in $UI_LOG)
  if [ "$UI_ON" = 1 ]; then
    printf '  %s✔%s %s%s%s  %s%s%s\n' "$UI_OK" "$UI_R" "$UI_D" "$1" "$UI_R" "$UI_B" "$2" "$UI_R" >/dev/tty
    UI_ALINES=$(( (6 + ${#1} + ${#2} + UI_COLS - 1) / UI_COLS ))   # screen lines it took, for ui_retry
    if [ -n "$UI_LOG" ]; then printf '%s: %s\n' "$1" "$2" >> "$UI_LOG" 2>/dev/null || true; fi
  else
    printf '%s%s%s %s\n' "$C_D" "$1" "$C_0" "$2"
  fi
}
ui_note() { # "текст" — a remark shown inside the next question
  if [ "$UI_ON" = 1 ]; then UI_NOTE="$*"; else warn "$*"; fi
}
ui_retry() { # "почему" — the last answer did not fit: its line goes away, the reason shows in the question asked again
  if [ "$UI_ON" = 1 ]; then
    if [ "$UI_ALINES" -gt 0 ]; then printf '%s[%dA\r%s[J' "$UI_E" "$UI_ALINES" "$UI_E" >/dev/tty; UI_ALINES=0; fi
    if [ -n "$UI_LOG" ]; then printf '  не подошло: %s\n' "$*" >> "$UI_LOG" 2>/dev/null || true; fi
  fi
  ui_note "$@"
}

# ------------------------------------------------------------------ title screen
ui_glyph() { # LETTER -> UI_GL: five rows of a 5×5 pixel letter (# — a pixel)
  case "$1" in
    V) UI_GL='#...# #...# #...# .#.#. ..#..' ;;
    P) UI_GL='####. #...# ####. #.... #....' ;;
    N) UI_GL='#...# ##..# #.#.# #..## #...#' ;;
    S) UI_GL='.#### #.... .###. ....# ####.' ;;
    E) UI_GL='##### #.... ####. #.... #####' ;;
    T) UI_GL='##### ..#.. ..#.. ..#.. ..#..' ;;
    U) UI_GL='#...# #...# #...# #...# .###.' ;;
    R) UI_GL='####. #...# ####. #..#. #...#' ;;
    O) UI_GL='.###. #...# #...# #...# .###.' ;;
    X) UI_GL='#...# .#.#. ..#.. .#.#. #...#' ;;
    Y) UI_GL='#...# .#.#. ..#.. ..#.. ..#..' ;;
    *) UI_GL='..... ..... ..... ..... .....' ;;
  esac
}
ui_word() { # WORD -> UI_WR[0..4]: its pixel rows, letters one empty cell apart
  local w="$1" i r IFS=' '
  local -a g
  UI_WR=("" "" "" "" "")
  for ((i = 0; i < ${#w}; i++)); do
    ui_glyph "${w:i:1}"
    # shellcheck disable=SC2206
    g=($UI_GL)
    for r in 0 1 2 3 4; do
      if [ "$i" -gt 0 ]; then UI_WR[r]="${UI_WR[r]}."; fi
      UI_WR[r]="${UI_WR[r]}${g[r]}"
    done
  done
}
ui_grad() { # PATTERN PHASE -> UI_GR: a pixel row, each letter in its own colour of the theme's gradient
  local p="$1" ph="$2" n=${#1} i c last=-1 nl
  nl=$(( (n + 1) / 6 ))   # a letter is 5 cells and one empty cell
  UI_GR=""
  for ((i = 0; i < n; i++)); do
    if [ "${p:i:1}" = "#" ]; then
      c=$(( (i / 6 * UI_PN / nl + ph) % UI_PN ))
      if [ "$c" != "$last" ]; then UI_GR="$UI_GR${UI_PE[c]}"; last=$c; fi
      UI_GR="${UI_GR}██"
    else
      UI_GR="$UI_GR  "
    fi
  done
  UI_GR="$UI_GR$UI_R"
}
ui_stars() { # WIDTH SEED -> UI_ST: a strip of faint stars (the same every time)
  local w="$1" s=$(( ($2 * 7919 + 104729) % 2147483648 )) i
  UI_ST=""
  for ((i = 0; i < w; i++)); do
    s=$(( (s * 1103515245 + 12345) % 2147483648 ))
    if [ $(( (s >> 16) % 100 )) -lt 8 ]; then
      UI_ST="$UI_ST${UI_DE[$(( (s >> 8) % UI_DN ))]}${UI_STAR[$(( (s >> 12) % 6 ))]}$UI_R"
    else
      UI_ST="$UI_ST "
    fi
  done
}
ui_margins() { # LINE CONTENT_WIDTH WIDTH — the starry margins of a title line into UI_ML/UI_MR
  local l=$(( ($3 - $2) / 2 )) r
  r=$(( $3 - $2 - l ))
  UI_ML[$1]=""; UI_MR[$1]=""
  if [ "$l" -gt 1 ]; then ui_stars $(( l - 1 )) $(( $1 * 2 + 1 )); UI_ML[$1]="$UI_ST "; elif [ "$l" -eq 1 ]; then UI_ML[$1]=" "; fi
  if [ "$r" -gt 1 ]; then ui_stars $(( r - 1 )) $(( $1 * 2 + 2 )); UI_MR[$1]=" $UI_ST"; elif [ "$r" -eq 1 ]; then UI_MR[$1]=" "; fi
}
ui_frame() { # PHASE -> UI_FRAME: the title screen with the gradient shifted by PHASE
  local ph="$1" r i c last=-1 hz=""
  UI_FRAME=$'\n'"  ${UI_ML[0]}${UI_MR[0]}"
  for r in 0 1 2 3 4; do
    ui_grad "${UI_T[r]}" "$ph"
    UI_FRAME="$UI_FRAME"$'\n'"  ${UI_ML[r + 1]}${UI_PE[0]}${UI_PLANET[r]}$UI_R  $UI_GR  ${UI_PE[$(( UI_PN - 1 ))]}${UI_LOCK[r]}$UI_R${UI_MR[r + 1]}"
  done
  UI_FRAME="$UI_FRAME"$'\n'"  ${UI_ML[6]}${UI_MR[6]}"
  for r in 0 1 2 3 4; do
    ui_grad "${UI_BW[r]}" "$ph"
    UI_FRAME="$UI_FRAME"$'\n'"  ${UI_ML[r + 7]}$UI_GR${UI_MR[r + 7]}"
  done
  for ((i = 0; i < UI_SW; i++)); do
    c=$(( (i * UI_PN / UI_SW + ph) % UI_PN ))
    if [ "$c" != "$last" ]; then hz="$hz${UI_PE[c]}"; last=$c; fi
    hz="${hz}━"
  done
  UI_FRAME="$UI_FRAME"$'\n'"  $hz$UI_R"$'\n'"  $UI_SUBL"$'\n'
  UI_FL=16   # lines in the frame, counted by hand: blank, 13 drawn, caption, blank
}
ui_banner() { # THEME — one header line: a gradient bar, the name, the caption
  local i bar=""
  ui_theme "$1"
  if [ "$UI_ON" != 1 ]; then hdr "$UI_TITLE"; return 0; fi
  ui_sync; ui_size
  for ((i = 0; i < 8; i++)); do bar="$bar${UI_PE[$(( i * UI_PN / 8 ))]}━"; done
  ui_fit "$UI_SUB" $(( UI_COLS - 14 - ${#UI_TOP} - ${#UI_BOT} ))
  printf '\n  %s%s %s%s %s%s %s%s%s\n\n' "$bar" "$UI_R" "$UI_A$UI_B" "$UI_TOP" "$UI_BOT" "$UI_R" "$UI_D" "$UI_FIT" "$UI_R" >/dev/tty
}
ui_splash() { # THEME — the title screen: drawn once, the gradient runs over it for half a second
  local tw bw r ph pad
  ui_theme "$1"
  if [ "$UI_ON" != 1 ]; then hdr "$UI_TITLE"; return 0; fi
  ui_word "$UI_TOP"; UI_T=("${UI_WR[@]}")
  ui_word "$UI_BOT"; UI_BW=("${UI_WR[@]}")
  tw=$(( ${#UI_T[0]} * 2 + 18 )); bw=$(( ${#UI_BW[0]} * 2 ))
  UI_SW=$tw; if [ "$bw" -gt "$UI_SW" ]; then UI_SW=$bw; fi
  ui_size
  if [ -n "${UI_COMPACT:-}" ] || [ "$UI_COLS" -lt $(( UI_SW + 4 )) ]; then ui_banner "$1"; return 0; fi
  ui_sync
  ui_stars "$UI_SW" 0; UI_ML[0]="$UI_ST"; UI_MR[0]=""
  for r in 1 2 3 4 5; do ui_margins "$r" "$tw" "$UI_SW"; done
  ui_stars "$UI_SW" 6; UI_ML[6]="$UI_ST"; UI_MR[6]=""
  for r in 7 8 9 10 11; do ui_margins "$r" "$bw" "$UI_SW"; done
  ui_fit "$UI_SUB" "$UI_SW"; pad=$(( (UI_SW - ${#UI_FIT}) / 2 ))
  printf -v UI_SUBL '%*s%s' "$pad" '' "$UI_D$UI_FIT$UI_R"
  UI_H=0; UI_CUR=0
  printf '%s[?25l' "$UI_E" >/dev/tty
  trap 'printf "%s[?25h" "$UI_E" >/dev/tty; exit 130' INT TERM HUP
  if [ "$UI_ROWS" -gt 18 ] && [ -z "${VR_NO_ANIM:-}" ]; then
    for ((ph = UI_PN - 1; ph > 0; ph--)); do ui_frame "$ph"; ui_paint "$UI_FRAME" "$UI_FL"; sleep 0.04; done
  fi
  ui_frame 0; ui_paint "$UI_FRAME" "$UI_FL"
  printf '%s[?25h' "$UI_E" >/dev/tty
  trap - INT TERM HUP
  UI_H=0; UI_CUR=0
  ui_drain
}

# ------------------------------------------------------------------ questions
ui_preset() { # VAR -> __set (x if INSTALL_VAR is defined) and __pre (its value)
  eval "__set=\${INSTALL_$1+x}; __pre=\${INSTALL_$1:-}"
}
ui_menu() { # "Вопрос" DEFAULT "value|Подпись[|пояснение]"... -> UI_PICK, UI_PICK_LABEL
  local q="$1" def="$2" n=0 cur=0 esc=-1 i o v lab desc maxl=0 w line pad hint
  local -a vals labs descs
  shift 2
  for o in "$@"; do
    v="${o%%|*}"; o="${o#*|}"; lab="${o%%|*}"; desc=""
    if [ "$lab" != "$o" ]; then desc="${o#*|}"; fi
    vals[n]="$v"; labs[n]="$lab"; descs[n]="$desc"
    if [ "$v" = "$def" ]; then cur=$n; fi
    case "$v" in quit|done) esc=$n ;; esac
    if [ "${#lab}" -gt "$maxl" ]; then maxl=${#lab}; fi
    n=$((n + 1))
  done
  if [ "$esc" -ge 0 ]; then hint="↑↓ — выбор · enter — далее · esc — ${labs[esc]}"
  else hint="↑↓ — выбор · enter — далее · esc — выход"; fi
  ui_begin
  while :; do
    ui_head "$q"
    for ((i = 0; i < n; i++)); do
      printf -v pad '%*s' $(( maxl - ${#labs[i]} )) ''
      line=""; w=$(( UI_COLS - maxl - 12 ))
      if [ -n "${descs[i]}" ] && [ "$w" -gt 6 ]; then ui_fit "${descs[i]}" "$w"; line="  $UI_D$UI_FIT$UI_R"; fi
      if [ "$i" = "$cur" ]; then ui_line "    ${UI_A}▶$UI_R $UI_HL ${labs[i]}$pad $UI_R$line"
      else ui_line "       ${labs[i]}$pad $line"; fi
    done
    ui_hint "$hint"
    ui_paint "$UI_BL" "$UI_LN"
    ui_key
    case "$UI_KEY" in
      up)       cur=$(( (cur + n - 1) % n )) ;;
      down|tab) cur=$(( (cur + 1) % n )) ;;
      enter)    break ;;
      esc)      if [ "$esc" -ge 0 ]; then cur=$esc; break; fi; ui_abort ;;
      char)
        case "$UI_CH" in
          [1-9]) if [ "$UI_CH" -le "$n" ]; then cur=$(( UI_CH - 1 )); break; fi ;;
          k) cur=$(( (cur + n - 1) % n )) ;;
          j|' ') cur=$(( (cur + 1) % n )) ;;
          q) if [ "$esc" -ge 0 ]; then cur=$esc; break; fi; ui_abort ;;
        esac ;;
    esac
  done
  ui_end
  UI_PICK="${vals[cur]}"; UI_PICK_LABEL="${labs[cur]}"
}
ui_yesno() { # "Вопрос" y|n -> UI_PICK y|n
  local q="$1" cur="$2" y n
  ui_begin
  while :; do
    ui_head "$q"
    if [ "$cur" = y ]; then y="$UI_HL  Да  $UI_R"; n="$UI_D  Нет  $UI_R"; else y="$UI_D  Да  $UI_R"; n="$UI_HL  Нет  $UI_R"; fi
    ui_line "    ${UI_A}▶$UI_R $y  $n"
    ui_hint "←→ — выбор · enter — далее · y / n — сразу · esc — выход"
    ui_paint "$UI_BL" "$UI_LN"
    ui_key
    case "$UI_KEY" in
      left|right|up|down|tab) if [ "$cur" = y ]; then cur=n; else cur=y; fi ;;
      enter) break ;;
      esc) ui_abort ;;
      char) case "$UI_CH" in y|Y|д|Д) cur=y; break ;; n|N|н|Н) cur=n; break ;; h) cur=y ;; l) cur=n ;; esac ;;
    esac
  done
  ui_end
  UI_PICK="$cur"
}
ui_edit() { # "Вопрос" DEFAULT SECRET(0|1) -> UI_TEXT
  local q="$1" def="$2" sec="$3" buf="" pos=0 n shown vis start avail il col i
  ui_begin cursor
  while :; do
    ui_head "$q"
    avail=$(( UI_COLS - 8 )); n=${#buf}; col=0
    if [ "$n" -eq 0 ]; then
      if [ "$sec" = 1 ]; then ui_fit "ввод скрыт: на экране точки и последние 4 знака" "$avail"
      elif [ -n "$def" ]; then ui_fit "$def — по умолчанию" "$avail"
      else UI_FIT=""; fi
      vis="$UI_D$UI_FIT$UI_R"
    else
      shown="$buf"
      if [ "$sec" = 1 ]; then
        shown=""; for ((i = 0; i < n; i++)); do if [ "$i" -lt $(( n - 4 )) ]; then shown="${shown}•"; else shown="$shown${buf:i:1}"; fi; done
      fi
      start=0
      if [ "$n" -ge "$avail" ]; then start=$(( pos - avail + 1 )); if [ "$start" -lt 0 ]; then start=0; fi; fi
      vis="$UI_B${shown:start:avail}$UI_R"; col=$(( pos - start ))
    fi
    ui_line "    ${UI_A}▶$UI_R $vis"; il=$(( UI_LN - 1 ))
    ui_hint "enter — далее · esc — выход"
    ui_paint "$UI_BL" "$UI_LN"
    printf '%s[%dA\r%s[%dC' "$UI_E" $(( UI_H - il )) "$UI_E" $(( 6 + col )) >/dev/tty
    UI_CUR=$il
    ui_key
    case "$UI_KEY" in
      enter)     break ;;
      esc)       ui_abort ;;
      backspace) if [ "$pos" -gt 0 ]; then buf="${buf:0:pos-1}${buf:pos}"; pos=$((pos - 1)); fi ;;
      delete)    if [ "$pos" -lt "$n" ]; then buf="${buf:0:pos}${buf:pos+1}"; fi ;;
      left)      if [ "$pos" -gt 0 ]; then pos=$((pos - 1)); fi ;;
      right)     if [ "$pos" -lt "$n" ]; then pos=$((pos + 1)); fi ;;
      home|up)   pos=0 ;;
      end|down)  pos=$n ;;
      kill)      buf="${buf:pos}"; pos=0 ;;
      word)
        i=$pos
        while [ "$i" -gt 0 ] && [ "${buf:i-1:1}" = " " ]; do i=$((i - 1)); done
        while [ "$i" -gt 0 ] && [ "${buf:i-1:1}" != " " ]; do i=$((i - 1)); done
        buf="${buf:0:i}${buf:pos}"; pos=$i ;;
      char)      buf="${buf:0:pos}$UI_CH${buf:pos}"; pos=$((pos + 1)) ;;
    esac
  done
  ui_end
  UI_TEXT="$buf"
}

# ui_choose VAR "Вопрос" DEFAULT "value|Подпись[|пояснение]" ... — one of the values into VAR
ui_choose() {
  local __var="$1" __q="$2" __def="$3" __o __v="" __set="" __pre="" __n __i=1 __lab="" __a
  shift 3
  ui_preset "$__var"
  if [ -n "$__set" ]; then
    __v="${__pre:-$__def}"
  elif [ "$UI_ON" = 1 ]; then
    ui_menu "$__q" "$__def" "$@"; __v="$UI_PICK"
  else
    printf '%s\n' "$__q"
    __n=0
    for __o in "$@"; do
      __n=$((__n + 1)); __o="${__o#*|}"
      if [ "${__o#*|}" != "$__o" ]; then printf '  %d) %s — %s\n' "$__n" "${__o%%|*}" "${__o#*|}"; else printf '  %d) %s\n' "$__n" "$__o"; fi
    done
    __n=0; for __o in "$@"; do __n=$((__n + 1)); if [ "${__o%%|*}" = "$__def" ]; then __i=$__n; fi; done
    while :; do
      printf 'Номер [%s]: ' "$__i"; IFS= read -r __a </dev/tty || die "Нужен терминал"
      __a="${__a:-$__i}"
      case "$__a" in *[!0-9]*) ;; *) if [ "$__a" -ge 1 ] && [ "$__a" -le "$#" ]; then eval "__o=\${$__a}"; __v="${__o%%|*}"; break; fi ;; esac
      warn "Нужен номер от 1 до $#"
    done
  fi
  for __o in "$@"; do
    if [ "${__o%%|*}" = "$__v" ]; then __o="${__o#*|}"; __lab="${__o%%|*}"; fi
  done
  ui_answer "$__q" "${__lab:-$__v}"
  eval "$__var=\$__v"
}

# ui_confirm VAR "Вопрос" DEFAULT(y|n) — 0 = да; VAR gets y or n
ui_confirm() {
  local __var="$1" __q="$2" __def="$3" __a="" __set="" __pre=""
  ui_preset "$__var"
  if [ -n "$__set" ]; then
    __a="${__pre:-$__def}"
  elif [ "$UI_ON" = 1 ]; then
    ui_yesno "$__q" "$__def"; __a="$UI_PICK"
  else
    printf '%s (y/n) [%s]: ' "$__q" "$__def"; IFS= read -r __a </dev/tty || die "Нужен терминал"
    __a="${__a:-$__def}"
  fi
  case "$__a" in
    y|Y|yes|д|Д|да|Да) ui_answer "$__q" "Да"; eval "$__var=y"; return 0 ;;
  esac
  ui_answer "$__q" "Нет"; eval "$__var=n"; return 1
}

# ui_input VAR "Вопрос" [DEFAULT] [-s] — a line of text; -s: tokens and passwords are not shown
ui_input() {
  local __var="$1" __q="$2" __def="${3:-}" __secret="${4:-}" __v="" __set="" __pre="" __s=0
  if [ "$__secret" = -s ]; then __s=1; fi
  ui_preset "$__var"
  if [ -n "$__set" ]; then
    __v="${__pre:-$__def}"
  elif [ "$UI_ON" = 1 ]; then
    ui_edit "$__q" "$__def" "$__s"; __v="$UI_TEXT"
  else
    if [ -n "$__def" ]; then printf '%s [%s]: ' "$__q" "$__def"; else printf '%s: ' "$__q"; fi
    if [ "$__s" = 1 ]; then IFS= read -rs __v </dev/tty || die "Нужен терминал"; echo
    else IFS= read -r __v </dev/tty || die "Нужен терминал"; fi
  fi
  [ -n "$__v" ] || __v="$__def"
  if [ "$__s" = 1 ]; then ui_answer "$__q" "${__v:+(скрыто)}"; else ui_answer "$__q" "${__v:-—}"; fi
  eval "$__var=\$__v"
}

ui_type_yes() { # "Вопрос" — 0 when «да» was typed; anything else is a no
  local a=""
  if [ "$UI_ON" = 1 ]; then
    UI_NOTE="это не отменить одной кнопкой: введите «да», чтобы продолжить"
    ui_edit "$1" "" 0; a="$UI_TEXT"
  else
    printf '%s\nВведите «да»: ' "$1"; IFS= read -r a </dev/tty || die "Нужен терминал для подтверждения"
  fi
  case "$a" in да|Да|ДА) ui_answer "$1" "да"; return 0 ;; esac
  return 1
}

ui_pause() { # "Что сделать" — waits for Enter
  if [ "$UI_ON" != 1 ]; then printf '\n%s (Enter — дальше, Ctrl+C — отмена)… ' "$1"; read -r REPLY </dev/tty || die "Нужен терминал"; return 0; fi
  ui_begin
  ui_head "$1"; ui_hint "enter — дальше · ctrl+c — отмена"; ui_paint "$UI_BL" "$UI_LN"
  while :; do ui_key; case "$UI_KEY" in enter) break ;; esc) ui_abort ;; esac; done
  ui_end
}

ui_box() { # "Заголовок" LINE... — a framed block for summaries
  local t="$1" l w=0 in pad
  shift
  if [ "$UI_ON" != 1 ]; then
    printf '\n'; if [ -n "$t" ]; then printf '%s\n' "$t"; fi
    for l in "$@"; do printf '  %s\n' "$l"; done; return 0
  fi
  ui_sync; ui_size
  for l in "$@"; do if [ "${#l}" -gt "$w" ]; then w=${#l}; fi; done
  if [ $(( ${#t} + 2 )) -gt "$w" ]; then w=$(( ${#t} + 2 )); fi
  in=$(( w + 4 ))
  if [ $(( in + 4 )) -gt "$UI_COLS" ]; then   # wider than the terminal: a bar on the left instead of a frame
    printf '\n  %s%s%s\n' "$UI_A$UI_B" "$t" "$UI_R"
    for l in "$@"; do printf '  %s│%s %s\n' "$UI_A" "$UI_R" "$l"; done
    return 0
  fi
  if [ -n "$t" ]; then ui_rep '─' $(( in - ${#t} - 3 )); printf '\n  %s╭─ %s%s%s%s %s╮%s\n' "$UI_A" "$UI_R$UI_B" "$t" "$UI_R" "$UI_A" "$UI_FIT" "$UI_R"
  else ui_rep '─' "$in"; printf '\n  %s╭%s╮%s\n' "$UI_A" "$UI_FIT" "$UI_R"; fi
  for l in "$@"; do
    printf -v pad '%*s' $(( w - ${#l} )) ''
    printf '  %s│%s  %s%s  %s│%s\n' "$UI_A" "$UI_R" "$l" "$pad" "$UI_A" "$UI_R"
  done
  ui_rep '─' "$in"; printf '  %s╰%s╯%s\n' "$UI_A" "$UI_FIT" "$UI_R"
}
