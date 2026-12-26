#!/bin/bash
# Тесты install.sh и uninstall.sh моста: без sudo, launchd, базы прав и системных папок.
# Мост настоящий (bridge-test-host, не root, временный сокет), launchctl и security подставные.
#   swift build --build-tests && bash bridge/tests/run-tests.sh [ПАПКА_СБОРКИ]
set -u
HERE="$(cd "$(dirname "$0")/../.." && pwd)" || exit 1
[ "$(id -u)" != 0 ] || { echo "Запускай без sudo"; exit 1; }
if [ "${1:-}" != --part ]; then
  BUILD="$(cd "${1:-$HERE/.build/debug}" 2>/dev/null && pwd)" && [ -x "$BUILD/vpnall-bridge" ] && [ -x "$BUILD/bridge-test-host" ] ||
    { echo "Сначала: swift build --build-tests"; exit 1; }
  # Короткий путь: адрес Unix-сокета не длиннее 103 байт.
  O=$(mktemp -d /private/tmp/vpnall-inst.XXXXXX) || exit 1
  PIDS=
  finish() {
    trap '' INT TERM HUP
    for p in $PIDS; do kill -TERM "$p" 2>/dev/null; done; wait 2>/dev/null
    # Прерванная часть могла оставить мост. В пути есть случайное имя этой папки, чужой процесс не совпадёт.
    pkill -KILL -f "bridge-test-host $O/"
    rm -rf "$O"
  }
  trap finish EXIT; trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
  for p in setup fail kill; do
    mkdir "$O/$p"; /bin/bash "$0" --part "$p" "$O/$p" "$BUILD" > "$O/$p.out" 2>&1 & PIDS="$PIDS $!"
  done
  rc=0
  for p in $PIDS; do wait "$p" || rc=1; done; PIDS=
  cat "$O"/*.out | grep -v '^ok ' ; echo "Прошло: $(cat "$O"/*.out | grep -c '^ok '), не прошло: $(cat "$O"/*.out | grep -c '^FAIL ')"
  exit "$rc"
fi

PART=$2; T=$3; BUILD=$4; S=$T/s; RC=0
mkdir "$S" "$T/m" "$T/h" "$T/base" "$T/daemons"
stop_host() { local p; p=$(cat "$S/pid" 2>/dev/null) && { kill -KILL "$p"; wait "$p"; } 2>/dev/null; rm -f "$S/pid"; }
trap 'stop_host' EXIT; trap 'exit 1' INT TERM HUP
t() { local name=$1; shift; if "$@"; then echo "ok   $name"; else echo "FAIL $PART: $name"; RC=1; fi; }
# Ожидание ограничено: сломанный установщик должен дать ошибку теста, а не зависание.
appears() { local n=200; while [ ! -f "$1" ]; do [ "$n" -gt 0 ] || { echo "FAIL $PART: не дождались $1"; exit 1; }; sleep 0.05; n=$((n-1)); done; }
has() { case "$1" in *"$2"*) ;; *) echo "     нет «$2» в: $1"; return 1 ;; esac; }

# Копия исходников с подставными путями. Настоящие системные пути в ней недостижимы, это проверяется ниже.
mkdir "$T/src"; cp -R "$HERE/bridge" "$HERE/vpn-guard" "$HERE/Support" "$T/src/"
sed -i '' "s|/Library/PrivilegedHelperTools/|$T/tools/|" "$T/src/Support/local.vpnall-bridge.plist"
cp "$T/src/vpn-guard/vpn-guard.sh" "$T/base/vpn-guard.sh"; touch "$T/daemons/guard.plist"
cat >> "$T/src/bridge/bridge.sh" <<M
S='$S'; BASE='$T/base'; set_paths; RUN='$T/run'; PLIST='$T/daemons/guard.plist'
BRIDGE_DIR='$T/tools'; BRIDGE_BIN='$T/tools/local.vpnall-bridge'; BRIDGE_PLIST='$T/daemons/b.plist'
BRIDGE_SOCKET='$T/h/run/s'; BRIDGE_LOG='$T/log'
LAUNCHCTL='$T/m/launchctl'; SECURITY='$T/m/security'
PFCTL=/usr/bin/false; IFCONFIG=/usr/bin/false; ROUTE=/usr/bin/false; SCUTIL=/usr/bin/false; NETSETUP=/usr/bin/false
WAIT_STEP=0.1; CONFIRM_GAP=0.4; STOP_TRIES=5; START_WAIT=4
echo \$\$ > '$S/victim'
M
cat >> "$T/src/bridge/bridge.sh" <<'M'
need_root() { :; }
check_root_path() { [ -e "$1" ] && [ ! -L "$1" ]; }
chown() { "$S/../m/tick"; }
mkdir() { "$S/../m/tick"; /bin/mkdir "$@"; }
install() {
  local a=(); "$S/../m/tick"
  while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done
  [ ! -f "$S/fail.install" ] || return 1
  /usr/bin/install "${a[@]}" || return 1
  [ ! -f "$S/tamper" ] || [ "${a[3]}" != "$BRIDGE_BIN" ] || echo x >> "$BRIDGE_BIN"
}
M
# tick: перед N-м изменяющим шагом убить установщик.
cat > "$T/m/tick" <<M
#!/bin/bash
[ -f '$S/killat' ] || exit 0
n=\$(( \$(cat '$S/step' 2>/dev/null || echo 0) + 1 )); echo "\$n" > '$S/step'
[ "\$n" != "\$(cat '$S/killat')" ] || { kill -KILL "\$(cat '$S/victim')"; exit 1; }
M
cat > "$T/m/launchctl" <<M
#!/bin/bash
S='$S'; HOST='$BUILD/bridge-test-host'; DIR='$T/h'; PLIST='$T/daemons/b.plist'; TICK='$T/m/tick'
M
cat >> "$T/m/launchctl" <<'M'
echo "launchctl $*" >> "$S/calls"
start() { "$HOST" "$DIR" </dev/null >/dev/null 2>&1 3>&- & echo $! > "$S/pid"; }
case "$1 ${2:-}" in
  "print system/local.vpnall-bridge")
    [ ! -f "$S/lc.silent" ] || exit 1
    # Ответ уже определён. Задерживаем только первый print, пока не завершится встречная установка.
    if [ ! -f "$S/pid" ] && [ -f "$S/hold.print" ]; then
      mv "$S/hold.print" "$S/printing" || exit 1
      while [ -f "$S/printing" ]; do sleep 0.02; done
      touch "$S/printed"
      exit 113
    fi
    [ -f "$S/pid" ] || exit 113
    # Мост падает, launchd запускает его снова: каждый раз другой номер.
    if [ -f "$S/crashloop" ]; then kill -KILL "$(cat "$S/pid")"; rm -f "$DIR/run/s"; start; while [ ! -S "$DIR/run/s" ]; do sleep 0.02; done; fi
    printf 'x = {\n\tstate = running\n\tpid = %s\n}\n' "$(cat "$S/pid")" ;;
  "enable system/local.vpnall-bridge") "$TICK" ;;
  "bootstrap system")
    "$TICK" || exit 1
    [ ! -f "$S/fail.bootstrap" ] && [ "$3" = "$PLIST" ] && [ -f "$3" ] && [ ! -f "$S/pid" ] || exit 5
    if [ -f "$S/mute" ]; then sleep 60 </dev/null >/dev/null 2>&1 3>&- & echo $! > "$S/pid"; else start; fi ;;
  "bootout system/local.vpnall-bridge")
    [ ! -f "$S/fail.bootout" ] && [ -f "$S/pid" ] || exit 5
    touch "$S/stopping"; [ ! -f "$S/slow.bootout" ] || sleep 0.7
    p=$(cat "$S/pid"); kill -TERM "$p"
    for _ in $(seq 50); do kill -0 "$p" 2>/dev/null || break; sleep 0.05; done
    rm -f "$S/pid" ;;
  *) echo "неожиданный вызов: $*" >> "$S/unexpected"; exit 1 ;;
esac
M
cat > "$T/m/security" <<M
#!/bin/bash
S='$S'; TICK='$T/m/tick'
M
cat >> "$T/m/security" <<'M'
echo "security $*" >> "$S/calls"
[ "$1 $3" = "authorizationdb local.vpnall.weaken-protection" ] || { echo "неожиданный вызов: $*" >> "$S/unexpected"; exit 1; }
case "$2" in
  read) [ ! -f "$S/sec.silent" ] || { echo "NO (-60008)" >&2; exit 1; }
    [ -f "$S/right" ] || { echo "NO (-60005)" >&2; exit 1; }
    cat "$S/right"; echo "YES (0)" >&2 ;;
  write) "$TICK" || exit 1; [ ! -f "$S/fail.write" ] || { echo "NO (-60005)" >&2; exit 1; }
    cat > "$S/right"; # В weaken: ключ, тип и значение.
    [ ! -f "$S/weaken" ] || { read -r k kind v < "$S/weaken"; /usr/bin/plutil -replace "$k" "-$kind" "$v" "$S/right"; }
    echo "YES (0)" >&2 ;;
  remove) [ ! -f "$S/fail.remove" ] || exit 1; rm "$S/right"; echo "YES (0)" >&2 ;;
esac
M
chmod +x "$T"/m/*
case "$(/bin/bash -c '. "$1"; echo "$BASE|$LOCK|$BRIDGE_DIR|$BRIDGE_BIN|$BRIDGE_PLIST|$BRIDGE_SOCKET|$LAUNCHCTL|$SECURITY|$ROOT"' _ "$T/src/bridge/bridge.sh")" in
  "$T/base|$T/base/operation.lock|$T/tools|$T/tools/local.vpnall-bridge|$T/daemons/b.plist|$T/h/run/s|$T/m/launchctl|$T/m/security|$T/src") ;;
  *) echo "FAIL $PART: подмена путей не сработала, установщик не запускаю"; exit 1 ;;
esac

setup() { /bin/bash "$T/src/bridge/install.sh" --binary "${BIN:-$BUILD/vpnall-bridge}" "$@" 2>&1; }
remove() { /bin/bash "$T/src/bridge/uninstall.sh" "$@" 2>&1; }
# Ни файлов, ни службы, ни права, ни сокета. Папка tools принадлежала бы системе, поэтому проверяется отдельно.
clean() {
  local f
  for f in "$T/tools/local.vpnall-bridge" "$T/daemons/b.plist" "$S/right" "$S/pid" "$T/h/run"; do [ ! -e "$f" ] || { echo "     осталось: $f"; return 1; }; done
}
installed() {
  [ -x "$T/tools/local.vpnall-bridge" ] && [ -f "$T/daemons/b.plist" ] && [ -f "$S/right" ] && kill -0 "$(cat "$S/pid")" && [ -S "$T/h/run/s" ]
}
flag() { rm -f "$S"/fail.* "$S/tamper" "$S/weaken" "$S/mute" "$S/crashloop" "$S/slow.bootout" "$S/stopping" "$S/lc.silent" "$S/sec.silent" "$S/killat" "$S/step"; [ $# = 0 ] || touch "$S/$1"; }
refused() { [ "$rc" != 0 ] && has "$out" "$1"; }

if [ "$PART" = setup ]; then
  before=$(cd "$T" && find base daemons h -print | sort)
  out=$(setup); rc=$?
  t "пробный прогон: план показан" eval '[ "$rc" = 0 ] && has "$out" "ничего не изменено" && has "$out" "SHA-256"'
  out=$(remove); t "пробное удаление" has "$out" "ничего не изменено"
  t "пробные прогоны ничего не изменили" eval 'clean && [ ! -e "$T/tools" ] && [ "$before" = "$(cd "$T" && find base daemons h -print | sort)" ]'
  t "пробные прогоны только читали" eval '! grep -vE "launchctl print|authorizationdb read" "$S/calls"'
  out=$(setup --yes); rc=$?; t "установка прошла" eval '[ "$rc" = 0 ] && has "$out" "мост отвечает" && installed'
  t "метка свободна" /usr/bin/lockf -s -k -t 0 "$T/base/operation.lock" /usr/bin/true
  t "права файлов" eval '[ "$(stat -f %Lp "$T/tools/local.vpnall-bridge") $(stat -f %Lp "$T/daemons/b.plist")" = "755 644" ]'
  out=$(setup --yes); rc=$?; t "повторная установка отказала и ничего не сломала" eval 'refused "уже установлено" && installed'
  ( exec 3<>"$T/base/operation.lock"; /usr/bin/lockf -s -t 5 3 || exit 1; touch "$S/held"; exec sleep 60 ) & H=$!
  appears "$S/held"
  out=$(remove --yes); rc=$?; t "удаление во время on или off отказало" eval 'refused "ещё выполняется" && installed'
  kill -KILL "$H"; wait "$H" 2>/dev/null
  touch "$S/fail.bootout"; out=$(remove --yes); rc=$?
  t "служба не остановилась: файлы оставлены" eval 'refused "Файлы оставлены" && installed'
  flag fail.remove; out=$(remove --yes); rc=$?; t "право не удалилось: сказано" refused "право local.vpnall.weaken-protection не удалено"
  flag; out=$(remove --yes); rc=$?; t "повтор удаления всё убрал" eval '[ "$rc" = 0 ] && clean'
  out=$(remove --yes); rc=$?; t "удалять нечего: успех" eval '[ "$rc" = 0 ] && clean'
  ( exec 3<>"$T/base/operation.lock"; /usr/bin/lockf -s -t 5 3 || exit 1; touch "$S/held2"; exec sleep 60 ) & H=$!
  appears "$S/held2"
  out=$(setup --yes); rc=$?; t "установка во время on или off отказала" eval 'refused "ещё выполняется" && clean'
  kill -KILL "$H"; wait "$H" 2>/dev/null
  # Мост без vpn-guard: удалить можно, поставить нельзя.
  setup --yes >/dev/null; mv "$T/base" "$T/base.off"
  out=$(remove --yes); rc=$?; t "vpn-guard уже удалён: мост удаляется" eval '[ "$rc" = 0 ] && clean'
  out=$(setup); rc=$?; t "без vpn-guard установка отказала" refused "vpn-guard не установлен"

  mv "$T/base.off" "$T/base"

  # Удаление без vpn-guard задержалось на проверке службы. Новая установка в этот миг не должна начаться.
  setup --yes >/dev/null; mv "$T/base" "$T/base.off"; kill -TERM "$(cat "$S/pid")"; rm -f "$S/pid"; touch "$S/hold.print"
  remove --yes > "$T/remove.out" & U=$!
  appears "$S/printing"
  t "на время удаления папка с меткой есть" test -f "$T/base/operation.lock"
  out=$(setup --yes); rc=$?
  rm -f "$S/printing"; wait "$U"; removed=$?
  t "установка посреди удаления отказала, удаление закончено" eval '[ "$rc" != 0 ] && [ "$removed" = 0 ] && clean && [ ! -e "$T/base" ]'
  mv "$T/base.off" "$T/base"
  mkdir "$T/other"; ln -s "$T/other" "$T/h/run"; touch "$T/other/s"
  out=$(remove --yes); t "чужая папка сокета по ссылке не тронута" eval '[ -L "$T/h/run" ] && [ -f "$T/other/s" ] && has "$out" "создана не мостом"'; rm "$T/h/run"
fi

if [ "$PART" = fail ]; then
  mkdir "$T/tools"
  refuse() { local name=$1 text=$2; : > "$S/calls"; out=$(setup --yes); rc=$?; t "$name" eval 'refused "$text" && ! grep -qE "enable|bootstrap|write|remove" "$S/calls" && [ ! -e "$T/tools/local.vpnall-bridge" ]'; }
  BIN=/bin/ls refuse "чужая программа отклонена" "не мост VPNALL"
  BIN=$HERE/README.md; refuse "не программа отклонена" "нет программы"
  cp "$BUILD/vpnall-bridge" "$T/broken"; printf 'x' | dd of="$T/broken" bs=1 seek=20000 conv=notrunc 2>/dev/null
  BIN=$T/broken; refuse "повреждённая программа отклонена" "повреждена"
  BIN=
  flag lc.silent; refuse "launchd молчит -> отказ" "launchd не отвечает"
  flag sec.silent; refuse "база прав молчит -> отказ" "не проверить, есть ли право"
  flag; echo чужое > "$S/right"; refuse "чужое право не перезаписано" "уже есть"
  t "чужое право цело" eval '[ "$(cat "$S/right")" = чужое ]'; rm "$S/right"
  sed -i '' 's/^lock_is_fd3()/old_lock()/' "$T/base/vpn-guard.sh"; refuse "старый vpn-guard -> отказ" "старая версия"
  cp "$T/src/vpn-guard/vpn-guard.sh" "$T/base/vpn-guard.sh"
  broken() { local name=$1 text=$3; flag "$2"; out=$(setup --yes); rc=$?; t "$name -> откат" eval 'refused "$text" && has "$out" "Откат выполнен" && clean'; }
  broken "файл не скопирован" fail.install "ОШИБКА на шаге"
  broken "программа подменена при копировании" tamper "изменилась во время установки"
  broken "право не записалось" fail.write "не записано"
  for w in "class string allow" "group string staff" "authenticate-user bool NO" "allow-root bool YES" "shared bool YES" "timeout integer 300" "session-owner bool YES"; do
    flag; echo "$w" > "$S/weaken"; out=$(setup --yes); rc=$?
    t "право слабее ($w) -> откат" eval 'refused "не так, как нужно" && has "$out" "Откат выполнен" && clean'
  done
  broken "служба не загрузилась" fail.bootstrap "bootstrap"
  broken "мост молчит" mute "не ответил"
  broken "мост падает по кругу" crashloop "неустойчиво"
  t "папка tools, которая была до нас, цела" test -d "$T/tools"
  # Откат не смог остановить службу: файлы остаются, об этом сказано, повтор удаления помогает.
  flag mute; touch "$S/fail.bootout"; out=$(setup --yes); rc=$?
  t "откат не завершён: сказано, файлы на месте" eval 'refused "ОТКАТ НЕ ЗАВЕРШЁН" && [ -f "$T/daemons/b.plist" ]'
  flag; remove --yes >/dev/null; t "потом удаление всё убрало" clean
  # У фоновых задач SIGINT игнорируется, и bash его не перехватит. Возвращаем обычное поведение, как в терминале.
  fresh() { perl -e '$SIG{$_}="DEFAULT" for qw(INT TERM HUP PIPE); exec @ARGV' /bin/bash "$@"; }
  for sig in TERM INT HUP; do
    flag mute; rm -f "$S/pid"; fresh "$T/src/bridge/install.sh" --binary "$BUILD/vpnall-bridge" --yes > "$T/sig.out" 2>&1 & P=$!
    appears "$S/pid"
    kill -"$sig" "$(cat "$S/victim")"; wait "$P"; rc=$?; out=$(cat "$T/sig.out")
    t "$sig посреди установки -> откат сразу, а не по сроку" eval 'refused "Откат выполнен" && clean && ! has "$out" "не ответил" >/dev/null'
  done
  # Вывод закрылся после плана, но раньше отката или удаления, как при Ctrl-C с «| tee».
  flag fail.bootstrap; : > "$S/calls"; fresh "$T/src/bridge/install.sh" --binary "$BUILD/vpnall-bridge" --yes 2>&1 | sed '/^Сама защита/q' >/dev/null
  t "закрытый вывод не обрывает откат" eval 'clean && grep -q "launchctl bootstrap" "$S/calls"'
  # Право не удаляется: сообщение об этом печатается посередине, остальное всё равно должно быть убрано.
  flag; setup --yes >/dev/null; flag fail.remove; fresh "$T/src/bridge/uninstall.sh" --yes 2>&1 | sed '/^Останется/q' >/dev/null
  t "закрытый вывод не обрывает удаление" eval '[ -f "$S/right" ] && rm "$S/right" && clean'
  # Сигнал уже во время отката и во время удаления.
  for c in install uninstall; do
    flag; [ "$c" = install ] || setup --yes >/dev/null
    rm -f "$S/stopping"; touch "$S/slow.bootout"; [ "$c" = uninstall ] || touch "$S/crashloop"
    if [ "$c" = install ]; then set -- --binary "$BUILD/vpnall-bridge" --yes; else set -- --yes; fi
    fresh "$T/src/bridge/$c.sh" "$@" > "$T/sig.out" 2>&1 & P=$!
    appears "$S/stopping"; for sig in INT TERM HUP; do kill -"$sig" "$(cat "$S/victim")"; done
    wait "$P"; t "сигналы не прерывают начатое ($c)" clean
  done
  flag

  # Служба загружена, а файлов нет.
  sleep 60 </dev/null >/dev/null 2>&1 & echo $! > "$S/pid"
  refuse "служба уже загружена -> отказ" "уже загружена"; stop_host
  # Файл появился, пока ждали метку: он чужой, откат не должен его стереть.
  ( exec 3<>"$T/base/operation.lock"; /usr/bin/lockf -s -t 5 3 || exit 1; touch "$S/held"
    n=200; while [ "$n" -gt 0 ] && ! grep -q '^Сама защита' "$T/race.out" 2>/dev/null; do sleep 0.02; n=$((n-1)); done
    echo чужое > "$T/tools/local.vpnall-bridge" ) & H=$!
  appears "$S/held"; out=$(setup --yes | tee "$T/race.out"; exit "${PIPESTATUS[0]}"); rc=$?; wait "$H"
  t "чужая установка во время ожидания метки цела" eval 'refused "уже установлено" && [ "$(cat "$T/tools/local.vpnall-bridge")" = чужое ]'
  rm -f "$T/tools/local.vpnall-bridge"
  # Право не проверить: удаление не считается успешным.
  setup --yes >/dev/null; flag sec.silent; out=$(remove --yes); rc=$?
  t "право не проверить -> удаление не «успешно»" refused "не проверить право"
  flag; remove --yes >/dev/null
  # Папка программ, созданная установщиком, при откате исчезает.
  rm -rf "$T/tools"; flag fail.bootstrap; setup --yes >/dev/null; t "откат убрал созданную папку программ" test ! -e "$T/tools"; mkdir "$T/tools"; flag
  # Программа со сторонней библиотекой, в остальном похожая на мост.
  echo 'int x;' | cc -x c - -dynamiclib -install_name "$T/lib.dylib" -o "$T/lib.dylib" &&
    echo '#include <stdio.h>
extern int x; int main(void) { x = 1; fputs("vpnall-bridge: параметры не поддерживаются\n", stderr); return 1; }' | cc -x c - -x none "$T/lib.dylib" -o "$T/thirdparty" || exit 1
  BIN=$T/thirdparty; refuse "сторонняя библиотека -> отказ" "сторонних библиотек"; BIN=
  # Программа сразу для двух процессоров, как в образе для другого Mac. Библиотека только во второй половине тоже видна.
  mini() { printf '#include <stdio.h>\n%s int main(void) { %s fputs("vpnall-bridge: параметры не поддерживаются\\n", stderr); return 1; }' "$1" "$2"; }
  echo 'int x;' | cc -arch x86_64 -x c - -dynamiclib -install_name "$T/lib2.dylib" -o "$T/lib2.dylib" &&
    mini '' '' | cc -arch arm64 -x c - -o "$T/a" && mini '' '' | cc -arch x86_64 -x c - -o "$T/b" &&
    mini 'extern int x;' 'x = 1;' | cc -arch x86_64 -x c - -x none "$T/lib2.dylib" -o "$T/c" &&
    lipo -create "$T/a" "$T/b" -output "$T/both" && lipo -create "$T/a" "$T/c" -output "$T/half" || exit 1
  codesign -s - -f "$T/both" 2>/dev/null; codesign -s - -f "$T/half" 2>/dev/null
  BIN=$T/both; out=$(setup); rc=$?; BIN=
  t "программа для двух процессоров подходит" eval '[ "$rc" = 0 ] && has "$out" "ничего не изменено"'
  BIN=$T/half; refuse "сторонняя библиотека в одной половине -> отказ" "сторонних библиотек"; BIN=
  # Первый запуск дольше обычного предела команды, как при проверке macOS без интернета. Зависший - отказ, причина названа.
  late() { printf '#include <stdio.h>\n#include <unistd.h>\nint main(void) { sleep(%s); fputs("vpnall-bridge: параметры не поддерживаются\\n", stderr); return 1; }' "$1" | cc -x c - -o "$T/late"; }
  late 4 || exit 1; flag; BIN=$T/late; out=$(setup); rc=$?; BIN=
  t "долгий первый запуск не мешает" eval '[ "$rc" = 0 ] && has "$out" "ничего не изменено"'
  late 60 || exit 1; sed -i '' 's/^FIRST_RUN_TMO=.*/FIRST_RUN_TMO=1/' "$T/src/bridge/bridge.sh"
  BIN=$T/late; refuse "программа зависла -> отказ" "не ответила за 1 с"; BIN=
  sed -i '' 's/^FIRST_RUN_TMO=.*/FIRST_RUN_TMO=15/' "$T/src/bridge/bridge.sh"

  # На месте сокета уже был чужой файл.
  mkdir "$T/h/run" || exit 1
  echo чужое > "$T/h/run/s" || exit 1
  flag; out=$(setup --yes); rc=$?; remove --yes >/dev/null
  t "установка и удаление оставили чужой файл на месте сокета" eval 'refused "уже установлено ($T/h/run)" && [ -f "$T/h/run/s" ] && [ "$(cat "$T/h/run/s")" = чужое ]'
  rm -f "$T/h/run/s"; [ ! -d "$T/h/run" ] || rmdir "$T/h/run"

  flag; right="$T/src/Support/local.vpnall.weaken-protection.plist"
  # В отличие от weaken, ошибка уже в исходном шаблоне, а база записывает его без изменений.
  cp "$right" "$T/right.orig" || exit 1
  /usr/bin/plutil -replace timeout -integer 300 "$right" || exit 1
  out=$(setup --yes); rc=$?
  t "установка отвергает исходное право с кэшированием пароля" eval '[ "$rc" != 0 ] && clean || { echo "     install=$rc"; false; }'
  cp "$T/right.orig" "$right" || exit 1
  remove --yes >/dev/null

  # Program имеет приоритет над ProgramArguments[0]. Проверяем только пробный прогон на копии.
  plist="$T/src/Support/local.vpnall-bridge.plist"; cp "$plist" "$T/plist.orig"
  /usr/bin/plutil -insert ProgramArguments.1 -string x "$plist" || exit 1
  out=$(setup); rc=$?; t "лишний параметр службы -> отказ" refused "неверный"
  cp "$T/plist.orig" "$plist"
  /usr/bin/plutil -insert Program -string "$T/missing" "$plist" || exit 1
  out=$(setup); rc=$?
  t "пробный прогон отвергает другой Program" refused "неверный"
fi

if [ "$PART" = setup ]; then
  # Настоящие пути в подменах не видны, поэтому сверяются с кодом моста и планом службы.
  real=$(/bin/bash -c '. "$1"; echo "$BRIDGE_SOCKET|$RIGHT|$BRIDGE_BIN|$BRIDGE_LOG"' _ "$HERE/bridge/bridge.sh")
  swift="$HERE/Sources/GuardCore/BridgeProtocol.swift"; p="$HERE/Support/local.vpnall-bridge.plist"
  t "пути установщика совпадают с мостом и его службой" test "$real" = "$(sed -n 's/.*socketPath = "\(.*\)".*/\1/p' "$swift")|$(sed -n 's/.*rightName = "\(.*\)".*/\1/p' "$swift")|$(plutil -extract ProgramArguments.0 raw -o - "$p")|$(plutil -extract StandardErrorPath raw -o - "$p")"
  # Удаление без vpn-guard убито: осталась временная папка с меткой. Повтор убирает и её. И забытый вывод команды тоже.
  setup --yes >/dev/null; rm -rf "$T/base.off"; mv "$T/base" "$T/base.off"; mkdir "$T/base"; touch "$T/base/operation.lock" "$T/h/run/.output.abc123"
  out=$(remove --yes); rc=$?; t "временная папка прерванного удаления убрана" eval '[ "$rc" = 0 ] && clean && [ ! -e "$T/base" ]'
  mkdir "$T/base"; rm "$T/daemons/guard.plist"; out=$(setup); rc=$?; t "пустая папка вместо vpn-guard -> отказ" refused "vpn-guard не установлен"
fi

if [ "$PART" = kill ]; then
  # kill -9 перед каждым изменяющим шагом: удаление убирает любую половину, новая установка проходит.
  n=1
  while [ "$n" -lt 30 ]; do
    rm -rf "$T/tools"; flag; echo "$n" > "$S/killat"; setup --yes >/dev/null 2>&1; rc=$?
    [ "$rc" != 0 ] || break
    [ "$rc" = 137 ] || { t "обрыв $n: код $rc вместо 137" false; break; }
    flag; out=$(remove --yes); rc=$?; t "обрыв перед шагом $n: удаление всё убрало" eval '[ "$rc" = 0 ] && clean || { echo "$out"; false; }'
    n=$((n+1))
  done
  t "оборван каждый шаг установки" test "$n" -gt 7
  t "без обрыва установка проходит" installed
  flag; remove --yes >/dev/null
fi
t "неожиданных системных вызовов нет" eval '[ ! -f "$S/unexpected" ] || { cat "$S/unexpected"; false; }'
exit "$RC"
