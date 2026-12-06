#!/bin/bash
# Runs ON THE SERVER as root: at every start of x-ui (ExecStartPost of its drop-in) and once at install/restore.
# Adds apps that the 3X-UI subscription page does not list (Karing) to its "Apps" tab.
#
# How: 3X-UI serves internal/web/dist/subpage.html from its working directory instead of its built-in page when
# that file exists. This script takes the built-in page from the running panel, cuts out the data of the client it
# was fetched for, adds a small script and saves the result there. It is rebuilt at every x-ui start, so an x-ui
# update (new asset file names) never leaves a stale page behind. On any problem the file is simply absent and
# people see the stock page. Never fails x-ui: always exits 0.
set -u
XUI_DIR="${VR_XUI_DIR:-/usr/local/x-ui}"
OUT="$XUI_DIR/internal/web/dist/subpage.html"
DB="${VR_XDB:-/etc/x-ui/x-ui.db}"
q() { sqlite3 "$DB" "select value from settings where key='$1';" 2>/dev/null | head -1; }

rm -f "$OUT"
for c in sqlite3 curl perl; do command -v "$c" >/dev/null 2>&1 || exit 0; done
[ "$(q subEnable)" != false ] || exit 0
sid="$(sqlite3 "$DB" "select sub_id from clients where enable=1 and ifnull(sub_id,'')<>'' order by id limit 1;" 2>/dev/null)"
[ -n "$sid" ] || exit 0          # no clients yet: nothing to fetch the page for
port="$(q subPort)"; port="${port:-2096}"
path="$(q subPath)"; path="${path:-/sub/}"
listen="$(q subListen)"; case "$listen" in ''|0.0.0.0|::) listen=127.0.0.1 ;; esac
scheme=http; if [ -n "$(q subCertFile)" ]; then scheme=https; fi
hostpart="$listen"; case "$listen" in *:*) hostpart="[$listen]" ;; esac
for i in $(seq 1 20); do (exec 3<>"/dev/tcp/$listen/$port") 2>/dev/null && break; sleep 1; done

domain="$(q subDomain)"
if [ -n "$domain" ]; then
  page="$(curl -fsSk --max-time 15 -H 'Accept: text/html' -H "Host: $domain" "$scheme://$hostpart:$port${path%/}/$sid" 2>/dev/null)" || exit 0
else
  page="$(curl -fsSk --max-time 15 -H 'Accept: text/html' "$scheme://$hostpart:$port${path%/}/$sid" 2>/dev/null)" || exit 0
fi
# the panel puts the client's data into the page as one <script> right before </head>: it must not stay in a file
# that every client gets (the panel injects each client's own data again when it serves the file)
page="$(printf '%s' "$page" | perl -0pe 's{<script>window\.X_UI_BASE_PATH=.*?</script>(?=</head>)}{}s')"
case "$page" in *'</head>'*'</body>'*) ;; *) exit 0 ;; esac
case "$page" in *"$sid"*|*__SUB_PAGE_DATA__=*|*'vless://'*) exit 0 ;; esac
case "$page" in *'assets/'*) ;; *) exit 0 ;; esac

read -r -d '' INJECT <<'JS'
<script>/* vps-reality-kit: apps the 3X-UI page does not list */
(function () {
  var EXTRA = [{
    name: 'Karing', mark: 'K',
    link: function (sub, title) {
      return 'karing://install-config?url=' + encodeURIComponent(sub) + '&name=' + encodeURIComponent(title);
    }
  }];
  function ensure(grid) {
    var d = window.__SUB_PAGE_DATA__ || {}, sub = d.subUrl;
    var title = d.subTitle || (d.emails && d.emails[0]) || d.sId || 'VPN';   // the profile name in the app
    var proto = grid.querySelector('.sub-row:not([data-extra-app]) button');
    if (!sub || !proto) return;
    var rows = EXTRA.map(function (app) {
      var row = grid.querySelector('[data-extra-app="' + app.name + '"]');
      if (row) return row;
      row = document.createElement('div');
      row.className = 'sub-row';
      row.setAttribute('data-extra-app', app.name);
      var mark = document.createElement('span');
      mark.className = 'sub-app-mark';
      mark.setAttribute('aria-hidden', 'true');
      mark.textContent = app.mark;
      var name = document.createElement('span');
      name.className = 'sub-app-name';
      name.textContent = app.name;
      var btn = proto.cloneNode(true);   // the page's own "Add" button: same look, same language
      btn.addEventListener('click', function () { window.open(app.link(sub, title), '_blank'); });
      row.appendChild(mark); row.appendChild(name); row.appendChild(btn);
      return row;
    });
    var tail = Array.prototype.slice.call(grid.children, -rows.length);
    var inPlace = rows.every(function (r, i) { return tail[i] === r; });
    if (!inPlace) rows.forEach(function (r) { grid.appendChild(r); });   // stay last when React redraws the list
  }
  function scan() {
    var grids = document.querySelectorAll('.sub-app-grid');
    for (var i = 0; i < grids.length; i++) ensure(grids[i]);
  }
  new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true });
  scan();
})();
</script>
JS

mkdir -p "$(dirname "$OUT")" || exit 0
tmp="$(mktemp "$OUT.XXXXXX")" || exit 0
printf '%s%s\n</body>%s' "${page%</body>*}" "$INJECT" "${page##*</body>}" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$OUT" || rm -f "$tmp"
exit 0
