#!/bin/bash
# Все локальные проверки приложения, моста и vpn-guard: без sudo, сети, VPN, pf и установки.
# vpn-guard.sh работает только с подставными системными командами.
#   bash scripts/check.sh [ПУТЬ_К_vpn-guard.sh]
set -u
cd "$(dirname "$0")/.." || exit 1
GUARD="${1:-vpn-guard/vpn-guard.sh}"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpnall-check.XXXXXX") || exit 1
RC=0; CHILD=
# Долгий шаг работает в своей группе процессов, а check.sh ждёт его через wait: так сигнал обрабатывается сразу, а не после
# конца шага. Прерванный шаг получает SIGTERM и до 15 с на свою уборку, остатки группы завершаются. Работа не остаётся в фоне.
long() { set -m; "$@" </dev/null & CHILD=$!; set +m; local rc; wait "$CHILD"; rc=$?; CHILD=; return "$rc"; }
stop() {
  trap '' INT TERM HUP
  echo "ПРЕРВАНО сигналом $1"
  if [ -n "$CHILD" ]; then
    kill -TERM -- "-$CHILD" 2>/dev/null
    for _ in $(seq 150); do [ -n "$(pgrep -g "$CHILD")" ] || break; sleep 0.1; done
    kill -KILL -- "-$CHILD" 2>/dev/null
  fi
  exit "$2"
}
trap 'rm -rf "$TMP"' EXIT; trap 'stop INT 130' INT; trap 'stop TERM 143' TERM; trap 'stop HUP 129' HUP
# На батарее Mac засыпает уже через минуту простоя, и проверка замирает вместе с ним. Закрытую крышку это не отменяет.
/usr/bin/caffeinate -i -w $$ </dev/null >/dev/null 2>&1 &
t() { local name=$1; shift; if "$@" > "$TMP/out" 2>&1; then echo "ok   $name"; else echo "FAIL $name"; cat "$TMP/out"; RC=1; fi; }
# Нет совпадений - хорошо. Ошибка самого grep (код 2) - плохо.
absent() { grep -rnE "$1" "${@:2}"; [ $? = 1 ]; }
only_in() { [ "$(grep -rlE "$1" Sources)" = "$2" ]; }

for f in scripts/*.sh bridge/*.sh bridge/tests/*.sh; do t "bash -n $f" /bin/bash -n "$f"; done
for f in Support/*.plist; do t "plist $f" plutil -lint -s "$f"; done

# Границы безопасности, которые легко нарушить случайной правкой.
t "нет AppleScript и старого запуска от root" absent 'osascript|NSAppleScript|AuthorizationExecuteWithPrivileges|do shell script' Sources
t "нет запуска через строку shell" absent '"-c"|/bin/sh|(^|[^.A-Za-z])system\(|popen\(' Sources
t "процессы запускает только ProcessGroup.swift" only_in '(^|[^A-Za-z])Process\(\)|posix_spawn|execv' Sources/BridgeCore/ProcessGroup.swift
t "мост не зависит от AppKit и SwiftUI" absent 'import (AppKit|SwiftUI|GuardUI)' Sources/BridgeCore Sources/vpnall-bridge Sources/GuardCore
# Пауза через off открывала бы сеть всем профилям. Вернётся, когда её научится делать сам vpn-guard.sh.
t "паузы нет в протоколе и мосте" absent '[Pp]ause' Sources/GuardCore Sources/BridgeCore Sources/vpnall-bridge
t "порт посредника один и тот же" [ "$(sed -n 's/^PROXY_PORT=\([0-9]*\).*/\1/p' "$GUARD")" = "$(sed -n 's/.*static let port: UInt16 = \([0-9]*\)$/\1/p' Sources/ProxyRelay/ProxyRelay.swift)" ]
t "нет ключей WireGuard" absent '(^|[^A-Za-z0-9+/])[A-Za-z0-9+/]{43}=' README.md README.en.md docs/architecture.md Sources Tests Support scripts bridge vpn-guard

if [ -r "$GUARD" ]; then
  mkdir "$TMP/fixtures"
  t "снять status с vpn-guard.sh" /bin/bash scripts/make-fixtures.sh "$GUARD" "$TMP/fixtures"
  t "формат status не изменился" diff -r Tests/GuardCoreTests/Fixtures "$TMP/fixtures"
else
  echo "FAIL нет $GUARD, формат status не сверен"; RC=1
fi
# Вывод не прячется: части печатаются по мере готовности, и видно, что проверка идёт.
echo "...  тесты vpn-guard, около минуты"
if long env VPN_GUARD_TEST_NO_PF=1 /bin/bash vpn-guard/tests/run-tests.sh; then echo "ok   тесты vpn-guard"; else echo "FAIL тесты vpn-guard"; RC=1; fi

echo "...  сборка"
t "сборка" long swift build --build-tests
if [ "$RC" = 0 ]; then
  echo "...  тесты установщика моста"
  if long /bin/bash bridge/tests/run-tests.sh; then echo "ok   тесты установщика моста"; else echo "FAIL тесты установщика моста"; RC=1; fi
  echo "...  тесты Swift"
  long swift test --skip-build > "$TMP/tests" 2>&1 || RC=1
  grep -E '✘|Test run with' "$TMP/tests"
fi
if [ "$RC" = 0 ]; then echo "ИТОГ: всё прошло"; else echo "ИТОГ: есть ошибки"; fi
exit "$RC"
