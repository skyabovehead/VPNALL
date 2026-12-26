#!/bin/bash
# Подставной vpn-guard.sh для тестов моста. Настоящие процессы, но меняются только файлы рядом с самим скриптом:
#   state            on | off | partial - что «сделано с сетью»
#   server           сервер, выбранный командой use
#   how.<команда>    необычное поведение, см. ниже
#   pids, log        кто запускался и что происходило
set -u
D=${0%/*}
A=${1:-}
case "$A" in
  profiles) case "$#:${2:-}" in 2:one|2:all|3:second) ;; *) exit 2 ;; esac ;;
  use|add-server|remove-server) [ $# = 2 ] ;;
  *) [ $# = 1 ] ;;
esac || exit 2
echo $$ >> "$D/pids"
how=normal
[ ! -f "$D/how.$A" ] || read -r how < "$D/how.$A"

# Ребёнок и внук. Сами пишут свои номера; pids.ready появляется, когда все на месте.
tree() {
  /bin/bash -c 'echo $$ >> "$1/pids"; /bin/bash -c '\''echo $$ >> "$1/pids"; : > "$1/pids.ready"; while :; do sleep 1; done'\'' _ "$1"; :' _ "$D" &
  while [ ! -f "$D/pids.ready" ]; do sleep 0.02; done
}
finish() { echo "$1" > "$D/state"; echo "end $A" >> "$D/log"; }

case "$how" in
  hang) tree; wait ;;
  # Не реагирует на SIGTERM, и потомки тоже: действует только SIGKILL.
  stubborn) trap '' TERM; tree; while :; do sleep 1; done ;;
  # Остановлен, как при kill -STOP: SIGTERM до него не дойдёт.
  stopped) tree; kill -STOP $$ ;;
  # Сам закончил, а потомка с открытым выводом оставил.
  leftover) tree; echo "done"; finish "$A"; exit 0 ;;
  # Потомок ушёл в свою группу процессов.
  escaped) set -m; sleep 60 & echo $! > "$D/escaped"; finish "$A"; exit 0 ;;
  # Долгая команда: ждёт файла go, потом пишет вывод и доходит до последнего шага.
  slow) echo "begin $A" >> "$D/log"; echo partial > "$D/state"; : > "$D/pids.ready"
    while [ ! -f "$D/go" ]; do echo "жду"; sleep 0.02; done
    echo "вывод"; /bin/echo "вывод дочерней программы" || exit 9; finish "$A"; exit 0 ;;
  # Код 0, но ничего не сделано или сделано наполовину.
  liar) echo "Готово"; exit 0 ;;
  partial) finish partial; exit 0 ;;
  error) echo "ОШИБКА: не вышло"; exit 1 ;;
  normal) ;;
esac

case "$A" in
  on|off) echo "begin $A" >> "$D/log"; echo partial > "$D/state"; sleep 0.05; finish "$A"; echo "Готово: $A" ;;
  use) echo "begin use" >> "$D/log"; echo "$2" > "$D/server"; echo "end use" >> "$D/log" ;;
  add-server) cat > "$D/added" ;;
  remove-server) echo "$2" > "$D/removed" ;;
  profiles)
    {
      echo "Вариант профилей: $2"
      echo "Профиль с VPN: mac"
      echo "Второй профиль: ${3:-не задан}"
      echo "Прокси: выключен"
      [ "$2" != second ] || echo "Быстрое переключение: выключено"
    } > "$D/profiles" ;;
  proxy-on) echo включён > "$D/proxy" ;;
  proxy-off) echo выключен > "$D/proxy" ;;
  status|test)
    read -r state < "$D/state"
    main="Служба local.vpn-guard: загружена"; watch="Служба local.vpn-guard-watchdog: загружена"; rc=0
    [ "$state" = on ] || { main="ПЛОХО: служба local.vpn-guard НЕ загружена"; rc=1; }
    [ "$state" != off ] || watch="ПЛОХО: служба local.vpn-guard-watchdog НЕ загружена"
    echo "$main"; echo "$watch"
    if [ -f "$D/profiles" ]; then
      cat "$D/profiles"
      [ "$state" != off ] || echo "ПЛОХО: режим неизвестен, основная служба не работает"
    fi
    if [ "$state" = on ]; then
      echo "Режим: closed (запуск), обновлён 0 с назад"
      echo "Файрвол: включён, правила совпадают"; echo "Запрет проверен пробным пакетом 0 с назад"
    fi
    [ ! -f "$D/server" ] || echo "Сервер VPN: $(cat "$D/server")"
    [ ! -f "$D/proxy" ] || echo "Прокси: $(cat "$D/proxy")"
    exit "$rc" ;;
  *) exit 2 ;;
esac
