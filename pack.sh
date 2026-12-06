#!/bin/bash
# Собирает чистый архив набора, чтобы поделиться им: только скрипты и инструкция.
# Ваши настройки, ключи, копии сервера, журналы и папка private/ в архив НЕ попадают.
#   ./pack.sh            архив рядом с этой папкой
#   ./pack.sh <папка>    архив в указанную папку
set -eu
K="$(cd "$(dirname "$0")" && pwd -P)"
OUT_DIR="${1:-$(dirname "$K")}"
NAME="vps-reality-kit"
[ -d "$OUT_DIR" ] || { echo "Нет папки $OUT_DIR" >&2; exit 1; }
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

ST="$(mktemp -d "${TMPDIR:-/tmp}/vr-pack.XXXXXX")"; trap 'rm -rf "$ST"' EXIT
mkdir "$ST/$NAME"
# allowlist: exactly these files and folders, nothing else from the working folder
for f in README.md LICENSE install.sh clients.sh proxy.sh backup.sh restore.sh pack.sh config.env.example .gitignore .gitattributes lib; do
  [ -e "$K/$f" ] || { echo "Нет $f — набор неполный" >&2; exit 1; }
  cp -R "$K/$f" "$ST/$NAME/"
done
find "$ST" \( -name '._*' -o -name '.DS_Store' -o -name '*.pyc' -o -name '__pycache__' \) -exec rm -rf {} + 2>/dev/null || true
# a last guard: anything that looks private stops the packing
if find "$ST" \( -name config.env -o -name 'known_hosts*' -o -name '*.db' -o -name '*duckdns.env' -o -name 'dns.env' -o -name 'install.env' \
     -o -type d \( -name backups -o -name artifacts -o -name logs -o -name private \) \) | grep -q .; then
  echo "В архив попало бы что-то личное — остановлено" >&2; exit 1
fi
chmod 755 "$ST/$NAME" "$ST/$NAME/lib" "$ST/$NAME"/*.sh "$ST/$NAME"/lib/*.sh
STAMP="$(date +%Y%m%d)"
if command -v zip >/dev/null 2>&1; then
  OUT="$OUT_DIR/$NAME-$STAMP.zip"; rm -f "$OUT"
  ( cd "$ST" && zip -qr -X "$OUT" "$NAME" )
else
  OUT="$OUT_DIR/$NAME-$STAMP.tar.gz"
  ( cd "$ST" && COPYFILE_DISABLE=1 tar -czf "$OUT" "$NAME" )
fi
echo "Готово: $OUT ($(du -h "$OUT" | cut -f1 | tr -d ' '))"
echo "Получателю: распаковать, открыть Терминал в папке $NAME и запустить ./install.sh"
