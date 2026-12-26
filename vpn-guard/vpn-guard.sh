#!/bin/bash
# vpn-guard: сеть Mac закрыта, пока не доказано, что её можно открыть.
#   на экране GUARD_USER (в варианте all любой обычный профиль) -> только через WireGuard
#   на экране OPEN_USER (если он задан), ни одного процесса GUARD_USER нет, быстрое переключение выключено -> обычный интернет
#   всё остальное, включая ошибки -> закрыто
# Барьеров два: правила pf и, если pf не подтвердил запрет делом, выключенные сетевые службы.
# Совместимо с /bin/bash 3.2. Переменные окружения намеренно не читаются.
set -u
set -o pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
export LC_ALL=C
umask 077

LABEL=local.vpn-guard
WATCH_LABEL=local.vpn-guard-watchdog
ANCHOR=com.apple/000.vpn-guard
BASE="/Library/Application Support/vpn-guard"
PLIST=/Library/LaunchDaemons/local.vpn-guard.plist
WATCH_PLIST=/Library/LaunchDaemons/local.vpn-guard-watchdog.plist
RUN=/var/run/vpn-guard
LOG=/var/log/vpn-guard.log
WATCH_LOG=/var/log/vpn-guard-watchdog.log
LOG_MAX=1048576
LOG_KEEP=5
POLL=2            # опрос, с
POLL_OPEN=1       # опрос при открытой сети
TMO=3             # предел для одной системной команды
NET_TMO=10        # то же для networksetup
CHECK_EVERY=30    # как часто проверять запрет пробным пакетом
OPEN_MAX=6        # сторож: сколько служба может молчать при открытой сети
OTHER_MAX=90      # то же в остальных режимах
CLEAN_GAP=20      # как часто закрывать фоновые службы macOS, оставшиеся от вышедшего профиля
CALM_MIN=3        # сколько проверок подряд после этого их не должно быть, прежде чем открыть сеть
CALM_MAX=30       # предел, если службы возвращаются: каждый раз ждём вдвое дольше
CALM_KEEP=600     # через сколько спокойной работы забыть об этом
INCOMING_MAX=32768 # предел для всех файлов одной команды add-server -
KILL_AFTER=5      # сторож: через сколько перезапустить зависшую службу
DOWN_AFTER=60     # сторож: через сколько выключить сетевые службы
START_MAX=90      # on: сколько ждать двух подтверждений, что службы работают
CONFIRM_GAP=6     # промежуток между ними: больше ExitTimeOut сторожа
STOP_TRIES=40     # off: сколько раз проверить, что служба выгружена
WAIT_STEP=1       # пауза между такими проверками, с
HANDSHAKE_WAIT=15
HANDSHAKE_MAX_AGE=180
STATUS_MAX=20       # status должен закончиться раньше моста (25 с)
TEST_MAX=40         # test должен закончиться раньше моста (50 с)
STATUS_TMPDIR=/tmp  # каталог только для краткоживущих диагностических файлов
MTU_DEFAULT=1420
# Адрес внутри 127/8, на котором ничего нет: пробный пакет туда не покидает Mac.
CANARY=127.77.77.77
PROXY_PORT=17895    # здесь приложение VPNALL держит посредника; тот же номер в ProxyRelay.port

set_paths() {
  CONF="$BASE/wg.conf"; SERVERS="$BASE/servers"; SETTINGS="$BASE/settings"; TRIAL="$BASE/trial-until"
  LOCK="$BASE/operation.lock"   # общая метка с мостом VPNALL, см. acquire_lock
  NETFILE="$BASE/net-off"   # какие сетевые службы выключили мы; на диске, чтобы пережить перезагрузку
  PROXYFILE="$BASE/proxy-on"   # есть, пока в настройках сети может стоять наш прокси
  WG="$BASE/bin/wg"; WGGO="$BASE/bin/wireguard-go"
}
set_paths
PFCTL=/sbin/pfctl; IFCONFIG=/sbin/ifconfig; ROUTE=/sbin/route; SCUTIL=/usr/sbin/scutil
LAUNCHCTL=/bin/launchctl; STAT=/usr/bin/stat; WHO=/usr/bin/who; PS=/bin/ps; ID=/usr/bin/id
NETSETUP=/usr/sbin/networksetup; PING=/sbin/ping; DEFAULTS=/usr/bin/defaults; TIMEOUT=/usr/bin/timeout
LOCKF=/usr/bin/lockf; NC=/usr/bin/nc
DNS_KEY=State:/Network/Service/local.vpn-guard/DNS

GUARD_USER=; OPEN_USER=; GUARD_UID=; ALL_USERS=
OPEN_GONE=          # второго профиля нет в macOS или его не проверить: обычный интернет не открывается никому
SETTINGS_AT=0       # когда служба читала настройки
EP_IP=; EP_PORT=; TUN_ADDR=; TUN_DNS=; TUN_MTU=
CMD=    # у команд status, off и других свой файл ошибок pf: общий со службой стирался бы посреди проверки
ROLE=   # пусто у основной службы, .watch у сторожа: у каждого свои рабочие файлы
DEADLINE=           # только status и test задают локальный срок в секундах Bash
TIMEOUT_FILE=       # файл с названиями проверок, прерванных пределом времени
TEST_FILE=          # такой же файл test: пока внутри идёт status, TIMEOUT_FILE занят
STATUS_CHECK=       # название проверки для сообщения fail-closed
MODE=; LOADED=; FLUSH=; PHYS=; GW=; NEXT_TRY=0; FAILS=0; LAST_LOG=; WHY=
WANT=; SESSION=; LEFT=; RECHECK=1; CHECKED_AT=0; ROUTER_OK=; DEAD_SINCE=; MAIN_PID=; CLEAN_AT=0; CLEANED=; CLEAN_SEEN=; CALM=0; CALM_NEED=0; CLEAN_DIR=; NO_RELAY=0

now() { date +%s; }

# ---------- журнал ----------
rotate_log() {
  local size i
  [ -f "$LOG" ] || return 0
  size=$(T "$TMO" "$STAT" -f %z "$LOG") || return 1
  [ "$size" -ge "$LOG_MAX" ] || return 0
  i=$LOG_KEEP
  while [ "$i" -gt 1 ]; do
    if [ -f "$LOG.$((i-1))" ]; then mv -f "$LOG.$((i-1))" "$LOG.$i" || return 1; fi
    i=$((i-1))
  done
  mv -f "$LOG" "$LOG.1" && : > "$LOG" && chmod 600 "$LOG"
}
# Повтор того же сообщения подряд не пишется, чтобы цикл не забивал журнал.
log() {
  [ "$*" = "$LAST_LOG" ] && return 0
  LAST_LOG="$*"
  if [ -n "${LOG_TO_FILE:-}" ]; then
    rotate_log || echo "vpn-guard: ротация журнала не удалась" >&2
    printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" || echo "vpn-guard: $*" >&2
  else printf '%s\n' "$*" >&2; fi
}
# Записать название проверки, которая не ответила. Ошибки времени не считаются успехом.
timeout_note() {
  [ -n "${TIMEOUT_FILE:-}" ] || return 0
  printf 'ПЛОХО: %s: %s (%s)\n' "$1" "${STATUS_CHECK:-команда}" "${2##*/}" >> "$TIMEOUT_FILE"
}
# T СЕК КОМАНДА...: предел времени (код 124), чтобы зависшая команда не оставила сеть открытой.
# При активном общем пределе отдельный предел уменьшается до оставшегося времени.
T() {
  local sec=$1 left rc; shift
  if [ -n "$DEADLINE" ]; then
    left=$((DEADLINE - SECONDS))
    if [ "$left" -le 0 ]; then timeout_note "срок истёк, не проверено" "$1"; return 124; fi
    [ "$sec" -le "$left" ] || sec=$left
  fi
  if [ -x "$TIMEOUT" ]; then
    "$TIMEOUT" -f -s KILL "$sec" "$@"; rc=$?
  else "$@"; rc=$?
  fi
  [ "$rc" -eq 124 ] && timeout_note "проверка не ответила" "$1"
  return "$rc"
}
# Выполнить команду; ошибку показать целиком, успешный служебный шум не писать.
run_for() {
  local sec=$1 out rc; shift
  out=$(T "$sec" "$@" 2>&1 </dev/null); rc=$?
  [ "$rc" -ne 124 ] || out="не ответила за $sec с"
  [ "$rc" -eq 0 ] || log "ОШИБКА ($rc): $* :: $out"
  return "$rc"
}
run() { run_for "$TMO" "$@"; }
die() { echo "ОШИБКА: $*" >&2; exit 1; }
# Для установки и удаления: дальше вывод идёт через посредника, который дочитает всё, даже если «| tee» уже умер от Ctrl-C.
# Иначе SIGPIPE оборвал бы откат. Просто игнорировать SIGPIPE нельзя: в bash 3.2 невыведенный текст остаётся в буфере
# и попадает в результат следующей $(...). Посредник не слушает и Ctrl-C: наследует игнорирование сигналов.
steady_output() {
  trap '' INT TERM HUP PIPE
  exec > >(while IFS= read -r line; do printf '%s\n' "$line"; done 2>/dev/null) 2>&1
  trap - INT TERM HUP PIPE
}

# ---------- настройки ----------
# Не grep: он проверяет каждую строку отдельно и пропустил бы имя с переносом.
valid_user() { [[ $1 =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]]; }

ordinary_uid() { [[ $1 =~ ^[1-9][0-9]{2,9}$ ]] && [ "$1" -ge 500 ] && [ "$1" -lt 4294967294 ]; }

# Отдельно от проверки id: профиль, который уже удалили из macOS, можно убрать из настроек.
read_settings() {
  local line guard= second=
  GUARD_USER=; OPEN_USER=; ALL_USERS=
  [ -r "$1" ] || { log "ОШИБКА: нет файла настроек $1"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      GUARD_USER=*) [ -z "$guard" ] || return 1; guard=1; GUARD_USER=${line#*=} ;;
      OPEN_USER=*) [ -z "$second" ] || return 1; second=1; OPEN_USER=${line#*=} ;;
      ALL_USERS=1) [ -z "$ALL_USERS" ] || return 1; ALL_USERS=1 ;;
      ''|\#*) ;;
      *) log "ОШИБКА: неизвестная настройка ${line%%=*}"; return 1 ;;
    esac
  done < "$1" || return 1
  [ -n "$guard" ] && { [ -z "$ALL_USERS" ] || [ -z "$OPEN_USER" ]; }
}
load_settings() {
  GUARD_UID=; OPEN_GONE=
  read_settings "$1" && check_users installed || { GUARD_UID=; log "ОШИБКА: настройки не прочитаны"; return 1; }
}
profile_mode() {
  if [ -n "$ALL_USERS" ]; then echo all
  elif [ -n "$OPEN_USER" ]; then echo second
  else echo one; fi
}
# При обрыве profiles до mv могла уже измениться настройка macOS, после mv могла остаться старая служба.
# В обоих случаях запрещаем ей открывать сеть по прежним правилам.
same_settings() {
  local saved="$GUARD_USER:$OPEN_USER:$ALL_USERS"
  local GUARD_USER OPEN_USER ALL_USERS
  read_settings "$1" && [ "$saved" = "$GUARD_USER:$OPEN_USER:$ALL_USERS" ]
}
settings_current() {
  [ ! -e "$SETTINGS.new" ] && same_settings "$SETTINGS"
}
# При запуске и у старых версий службы в state ещё нет имён.
settings_applied() {
  awk -v names="profiles=$GUARD_USER:$OPEN_USER:$ALL_USERS" '/^profiles=/ && $0!="profiles=::" && $0!=names {exit 1}' "$RUN/state"
}
# Разовый сбой при запуске не должен оставить Mac без сети навсегда: непрочитанные настройки служба читает снова.
retry_settings() {
  [ -z "$GUARD_UID" ] || [ -n "$OPEN_GONE" ] || return 0
  [ $(( $(now) - SETTINGS_AT )) -ge "$CHECK_EVERY" ] || return 0
  SETTINGS_AT=$(now)
  # Сначала в подоболочке: новая неудача не портит прочитанное и не повторяется в журнале.
  ( LOG_TO_FILE=; load_settings "$SETTINGS" ) >/dev/null 2>&1 && load_settings "$SETTINGS"
}
# Второй профиль необязателен: без него обычного интернета нет ни у кого, пока защита включена.
# С аргументом installed проверяет работающую защиту: второй профиль, удалённый из macOS, не отнимает интернет у первого.
check_users() {
  local other
  valid_user "$GUARD_USER" && { [ -z "$OPEN_USER" ] || valid_user "$OPEN_USER"; } && [ "$GUARD_USER" != "$OPEN_USER" ] ||
    { log "ОШИБКА: неверные имена профилей"; return 1; }
  GUARD_UID=$(T "$TMO" "$ID" -u "$GUARD_USER" 2>&1) || { log "ОШИБКА: нет пользователя $GUARD_USER"; GUARD_UID=; return 1; }
  ordinary_uid "$GUARD_UID" || { log "ОШИБКА: $GUARD_USER - системный пользователь"; return 1; }
  if [ -n "$OPEN_USER" ]; then
    if ! other=$(T "$TMO" "$ID" -u "$OPEN_USER" 2>/dev/null); then
      [ "${1:-}" != installed ] || { OPEN_GONE=1; return 0; }
      log "ОШИБКА: нет пользователя $OPEN_USER"; return 1
    fi
    ordinary_uid "$other" && [ "$other" != "$GUARD_UID" ] || { log "ОШИБКА: неверные имена профилей"; return 1; }
  fi
}

valid_ipv4() {
  printf '%s\n' "$1" | awk -F. 'NF!=4{exit 1}{for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || length($i)>3 || $i>255) exit 1}'
}

# parse_conf ФАЙЛ [setconf]: без второго аргумента печатает KEY=VALUE без секретов,
# с ним - конфиг для `wg setconf`. Содержимое строк в ошибки не попадает.
# PostUp и другие команды из конфига запрещены: они выполнялись бы от root.
parse_conf() {
  awk -v out="${2:-vars}" '
    function bad(m) { print "конфиг WireGuard: " m > "/dev/stderr"; err=1; exit 1 }
    function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
    function isip(s,  p,n,i) { n=split(s,p,"."); if(n!=4) return 0
      for(i=1;i<=4;i++) if(p[i] !~ /^[0-9]+$/ || length(p[i])>3 || p[i]>255) return 0; return 1 }
    # Последний знак 32-байтного ключа бывает не любым. Такой ключ wg отвергает и печатает его целиком.
    function iskey(s) { return length(s)==44 && s ~ /^[A-Za-z0-9+\/]+[AEIMQUYcgkosw048]=$/ }
    { sub(/#.*/, ""); $0=trim($0) }
    $0=="" { next }
    /^\[/ { s=tolower($0)
      if (s=="[interface]") { if (ni++) bad("два раздела Interface"); sec="i" }
      else if (s=="[peer]") { if (np++) bad("нужен ровно один Peer"); sec="p" }
      else bad("неизвестный раздел, строка " NR); next }
    { e=index($0,"="); if(!e || sec=="") bad("ошибка в строке " NR)
      k=sec "." tolower(trim(substr($0,1,e-1))); v=trim(substr($0,e+1))
      if (k !~ /^(i\.(privatekey|address|dns|mtu|listenport)|p\.(publickey|presharedkey|allowedips|endpoint|persistentkeepalive))$/)
        bad("запрещённый параметр, строка " NR)
      if (k in c) { if (k ~ /address|dns|allowedips/) v=c[k] "," v; else bad("повтор параметра, строка " NR) }
      c[k]=v }
    END {
      if (err) exit 1
      if (!iskey(c["i.privatekey"])) bad("нет верного PrivateKey")
      if (!iskey(c["p.publickey"])) bad("нет верного PublicKey")
      if (("p.presharedkey" in c) && !iskey(c["p.presharedkey"])) bad("неверный PresharedKey")
      n=split(c["i.address"],a,","); for(i=1;i<=n;i++) { x=trim(a[i]); sub(/\/32$/,"",x); if(isip(x) && addr=="") addr=x }
      if (addr=="") bad("нужен Address IPv4 с маской /32")
      n=split(c["i.dns"],a,","); for(i=1;i<=n;i++) { x=trim(a[i]); if(isip(x)) dns=dns (dns==""?"":" ") x }
      if (dns=="") bad("нужен DNS IPv4")
      n=split(c["p.allowedips"],a,","); for(i=1;i<=n;i++) if(trim(a[i])=="0.0.0.0/0") full=1
      if (!full) bad("AllowedIPs должен содержать 0.0.0.0/0")
      n=split(c["p.endpoint"],a,":")
      if (n!=2 || !isip(a[1]) || a[2] !~ /^[0-9]+$/ || a[2]<1 || a[2]>65535) bad("Endpoint должен быть вида IPv4:порт, не имя")
      mtu=c["i.mtu"]; if (mtu!="" && (mtu !~ /^[0-9]+$/ || mtu<1280 || mtu>1500)) bad("неверный MTU")
      if (out=="setconf") {
        print "[Interface]\nPrivateKey = " c["i.privatekey"] "\n[Peer]\nPublicKey = " c["p.publickey"]
        if ("p.presharedkey" in c) print "PresharedKey = " c["p.presharedkey"]
        print "AllowedIPs = 0.0.0.0/0\nEndpoint = " a[1] ":" a[2] "\nPersistentKeepalive = 25"
      } else print "EP_IP=" a[1] "\nEP_PORT=" a[2] "\nTUN_ADDR=" addr "\nTUN_DNS=" dns "\nTUN_MTU=" mtu
    }' "$1"
}
load_conf() {
  local out k v
  EP_IP=; EP_PORT=; TUN_ADDR=; TUN_DNS=; TUN_MTU=
  out=$(parse_conf "$1" 2>&1) || { log "ОШИБКА: $out"; return 1; }
  while IFS='=' read -r k v; do
    case "$k" in
      EP_IP) EP_IP=$v ;; EP_PORT) EP_PORT=$v ;; TUN_ADDR) TUN_ADDR=$v ;;
      TUN_DNS) TUN_DNS=$v ;; TUN_MTU) TUN_MTU=${v:-$MTU_DEFAULT} ;;
    esac
  done < <(printf '%s\n' "$out")
}

# Файл и все папки над ним должны принадлежать root и не меняться другими.
# Имя сервера из комментария Proton: «# US-MA#301» -> US-MA-301. Его показывает приложение и присылает мост,
# поэтому допустимы только код страны, заглавные латинские буквы, цифры и дефис.
# Хвост прежней копии в предел не входит: иначе файл сервера с длинным именем было бы не сохранить.
valid_server() {
  local base=${1%-OLD}
  [ "$base" != "$1" ] || base=${1%-OLD[2-9]}
  [ "${#base}" -le 32 ] && [[ $1 =~ ^[A-Z][A-Z](-[A-Z0-9]+)+$ ]]
}
server_title() {
  awk '{ sub(/\r$/, "") } /^[ \t]*#[ \t]*[A-Z][A-Z](-[A-Z0-9]+)*#[0-9]+(-[A-Z0-9]+)*[ \t]*$/ { gsub(/^[ \t]*#[ \t]*|[ \t]+$/, ""); print; exit }' "$1" 2>/dev/null
}
server_name() {
  local name
  name=$(server_title "$1") && name=${name/\#/-} && valid_server "$name" && printf '%s\n' "$name"
}
# Пока оборванное добавление не отменено, новые серверы не показываем: следующая же команда их уберёт.
server_list() {
  local f name
  for f in "$SERVERS"/*.conf; do
    name=${f##*/}; name=${name%.conf}
    if [ -d "$BASE/restore" ] && [ ! -f "$BASE/restore/$name.conf" ] && grep -Fxq -- "$name" "$BASE/restore/names" 2>/dev/null; then continue; fi
    if [ -f "$f" ] && valid_server "$name"; then printf '%s\n' "$name"; fi
  done
}

check_root_path() {
  local p=$1 owner perm
  while :; do
    [ -L "$p" ] && { log "ОШИБКА: $p - ссылка"; return 1; }
    owner=$(T "$TMO" "$STAT" -f %u "$p") && perm=$(T "$TMO" "$STAT" -f %Lp "$p") || { log "ОШИБКА: не прочитать права $p"; return 1; }
    [ "$owner" = 0 ] || { log "ОШИБКА: владелец $p не root"; return 1; }
    [ $((8#$perm & 8#22)) -eq 0 ] || { log "ОШИБКА: $p может менять не только root ($perm)"; return 1; }
    [ "$p" = / ] && return 0
    p=$(dirname "$p")
  done
}
check_secret_mode() {
  local perm
  perm=$(T "$TMO" "$STAT" -f %Lp "$1") || return 1
  [ $((8#$perm & 8#77)) -eq 0 ] || { log "ОШИБКА: $1 доступен не только root ($perm)"; return 1; }
}

# ---------- кто сейчас работает ----------
console_user() { T "$TMO" "$STAT" -f %Su /dev/console; }

# Владелец и его имя из одного stat. Если uid не удалось сопоставить с профилем, stat может вернуть число вместо имени.
ordinary_console() {
  local owner uid name
  owner=$(T "$TMO" "$STAT" -f '%u:%Su' /dev/console) || return 1
  uid=${owner%%:*}; name=${owner#*:}
  ordinary_uid "$uid" && [ -n "$name" ] && [ "$name" != "$uid" ] && [ "$name" != root ] && [ "$name" != loginwindow ] || return 1
  owner=$(T "$TMO" "$ID" -un "$uid" 2>/dev/null) && [ "$owner" = "$name" ]
}

# Ответ годится, только если команда закончилась без ошибки и напечатала то, что ждём: иначе «не знаю», а не «вышел».

# Быстрое переключение запустило бы mac при открытой сети. Нет значения - считаем включённым.
fus_off() {
  local out
  out=$(T "$TMO" "$DEFAULTS" read /Library/Preferences/.GlobalPreferences MultipleSessionEnabled 2>/dev/null) && [ "$out" = 0 ]
}

# Графический сеанс GUARD_USER: 0 - его нет, 1 - есть, 2 - не узнать.
gui_gone() {
  local out rc
  out=$(T "$TMO" "$LAUNCHCTL" print "gui/$GUARD_UID" 2>&1); rc=$?
  case "$rc" in
    0) return 1 ;;
    112|113) case "$out" in *'Could not find domain'*) return 0 ;; esac ;;
  esac
  return 2
}

# Вход GUARD_USER в списке who: 0 - его нет, 1 - есть, 2 - не узнать.
who_gone() {
  local list
  list=$(T "$TMO" "$WHO") || return 2
  printf '%s\n' "$list" | awk -v u="$GUARD_USER" '$1==u{f=1} NF && NF<5{bad=1} END{exit f?1:(bad?2:0)}'
  case $? in 0) ;; 1) LEFT="вход в списке who"; return 1 ;; *) return 2 ;; esac
}

# "ruid uid pid путь" всех процессов. Путь может быть и пустым: имя программа выбирает сама. Код 1, если таблицу не разобрать или в ней нет launchd и самой этой программы.
all_procs() {
  local list
  list=$(T "$TMO" "$PS" -axo ruid=,uid=,pid=,comm=) || return 1
  printf '%s\n' "$list" | awk -v me="$$" '!/^ *-?[0-9]+ +-?[0-9]+ +[0-9]+( |$)/{bad=1} $2==0 && $3==1{first=1} $3==me{self=1} END{exit bad || !first || !self}' || return 1
  printf '%s\n' "$list"
}

# "pid имя" всех процессов, у которых реальный или действующий владелец - GUARD_USER.
# Имя выбирает сама программа: управляющие символы в нём подделали бы строку status или команду терминалу root.
guard_procs() {
  local list
  list=$(all_procs) || return 1
  printf '%s\n' "$list" | awk -v u="$GUARD_UID" '$1==u || $2==u {
    p=$3; sub(/^ *[0-9-]+ +[0-9-]+ +[0-9]+ */,""); n=split($0,a,"/"); gsub(/[^ -~]+/,"?",a[n]); print p, (a[n] ~ /[^ ]/ ? a[n] : "?") }'
}
# Есть ли процессы GUARD_USER: 0 - нет, 1 - есть, их имена в LEFT, 2 - не узнать.
procs_gone() {
  local list
  list=$(guard_procs) || return 2
  [ -n "$list" ] || return 0
  LEFT=$(printf '%s\n' "$list" | awk '{p=$1; sub(/^[0-9]+ /,""); if(NR<=5) s=s (NR>1?", ":"") $0 " (" p ")"} END{print s (NR>5?" и ещё " (NR-5):"")}')
  return 1
}

# SESSION: present | absent | unknown. absent - только когда все проверки это подтвердили.
session_state() {
  local step
  SESSION=unknown; LEFT=
  [ -n "$GUARD_UID" ] || return 0
  # Процессы проверяются дважды: пока шли остальные проверки, что-то могло запуститься.
  for step in procs_gone gui_gone who_gone procs_gone; do
    "$step"
    case $? in
      0) ;;
      1) SESSION=present; LEFT=${LEFT:-графический сеанс}; return 0 ;;
      *) return 0 ;;
    esac
  done
  SESSION=absent
}

# После выхода macOS оставляет работать фоновые службы профиля (cfprefsd, trustd, contactsd и другие) в разделе launchd user/UID,
# и сами они не исчезают. only_leftovers: 0 - профиль вышел и осталось только это. Программа не из папок macOS, приложение, ssh, sftp
# и cron значат, что профилем ещё пользуются: их не трогаем. Сеанс проверяется последним: вход мог только что начаться.
only_leftovers() {
  local list
  [ -n "$GUARD_UID" ] && [ -n "$OPEN_USER" ] && [ -z "$OPEN_GONE" ] && fus_off && ( who_gone ) || return 1
  list=$(all_procs) || return 1
  printf '%s\n' "$list" | awk -v u="$GUARD_UID" '$1==u || $2==u {
    n++; if($1!=u || $2!=u) bad=1
    sub(/^ *[0-9-]+ +[0-9-]+ +[0-9]+ +/,"")
    if($0 !~ /^(\/System\/|\/Library\/Apple\/System\/|\/usr\/libexec\/|\/usr\/sbin\/(BTLEServerAgent|appsleepd|bluetoothaudiod|cfprefsd|distnoted|universalaccessd|usernoted)$)/ || $0 ~ /\/Applications\/|\/Finder\.app\/|\/(sshd[^\/]*|sftp-server|cron|atrun)$/) bad=1 }
    END{exit !(n && !bad)}' || return 1
  gui_gone && list=$(console_user) && [ "$list" = "$OPEN_USER" ]
}
# Закрыть этот раздел. Сеть здесь закрыта и останется закрытой, пока session_state не увидит, что процессов нет совсем.
end_leftovers() {
  local out rc due=
  only_leftovers || { CLEANED=; CALM=0; return 0; }
  # CLEAN_SEEN: в прошлый раз службы закрылись, а теперь вернулись. Это не «не закрываются».
  if [ $(( $(now) - CLEAN_AT )) -ge "$CLEAN_GAP" ]; then due=1; if [ "$CLEAN_AT" != 0 ] && [ -z "$CLEAN_SEEN" ]; then CLEANED=1; else CLEANED=; fi; fi
  CALM=0
  if [ -n "$CLEANED" ]; then WHY="фоновые службы $GUARD_USER не закрываются: $LEFT"; else WHY="закрываю фоновые службы $GUARD_USER"; fi
  [ -n "$due" ] || return 0
  CLEAN_AT=$(now); CLEAN_SEEN=
  CALM_NEED=$((CALM_NEED * 2)); [ "$CALM_NEED" -ge "$CALM_MIN" ] || CALM_NEED=$CALM_MIN; [ "$CALM_NEED" -le "$CALM_MAX" ] || CALM_NEED=$CALM_MAX
  [ -n "$CLEANED" ] || log "$GUARD_USER вышел, закрываю оставшиеся фоновые службы: $LEFT"
  out=$(T "$TMO" "$LAUNCHCTL" bootout "user/$GUARD_UID" 2>&1 </dev/null); rc=$?
  # 36 - launchd ещё закрывает раздел. Успех всё равно решает не код, а следующая проверка процессов.
  case "$rc" in 0|36) ;; *) [ -n "$CLEANED" ] || log "ОШИБКА ($rc): фоновые службы $GUARD_USER не закрыты: $out" ;; esac
  return 0
}

# Номер профиля служба узнала при запуске. Профиль могли удалить и создать заново: процессы нового она бы не заметила.
same_uid() {
  local uid
  uid=$(T "$TMO" "$ID" -u "$GUARD_USER" 2>/dev/null) || { WHY="не найти профиль $GUARD_USER в macOS"; return 1; }
  [ "$uid" != "$GUARD_UID" ] || return 0
  WHY="профиль $GUARD_USER создан заново, перечитываю настройки"
  GUARD_UID=; SETTINGS_AT=0
  return 1
}

# WANT: tunnel | open | closed; для closed причина в WHY.
decide() {
  local c
  WANT=closed; SESSION=
  [ -n "$GUARD_UID" ] || { WHY="настройки не прочитаны"; return 0; }
  settings_current || { WHY="настройка профилей не завершена, повтори profiles"; return 0; }
  if [ -n "$ALL_USERS" ]; then
    if ordinary_console; then WANT=tunnel; else WHY="на экране нет обычного профиля"; fi
    return 0
  fi
  c=$(console_user) || { WHY="не определить, кто на экране"; return 0; }
  if [ "$c" = "$GUARD_USER" ]; then WANT=tunnel; return 0; fi
  [ -n "$OPEN_USER" ] && [ "$c" = "$OPEN_USER" ] || { WHY="на экране не $GUARD_USER${OPEN_USER:+ и не $OPEN_USER}"; return 0; }
  [ -z "$OPEN_GONE" ] || { WHY="профиля $OPEN_USER нет в macOS"; return 0; }
  fus_off || { WHY="включено быстрое переключение пользователей"; return 0; }
  same_uid || return 0
  session_state
  case "$SESSION" in
    absent)
      if settings_current; then WANT=open; else WHY="настройка профилей не завершена, повтори profiles"; fi ;;
    # Повторный выход не закроет программу, которая пережила сеанс: это другая подсказка.
    present) if gui_gone; then WHY="$GUARD_USER вышел, но ещё работают: $LEFT"; else WHY="$GUARD_USER ещё работает: $LEFT"; fi ;;
    *) WHY="не проверить, вышел ли $GUARD_USER" ;;
  esac
}

# ---------- прокси поверх VPN ----------
# На прокси входит посредник внутри приложения VPNALL, а здесь только системная настройка, которая ведёт к нему программы.
# Адреса и пароля прокси vpn-guard не знает. Правила pf прежние: что бы ни стояло в настройке, мимо VPN выхода нет.
# on - программы идут к посреднику, off - прокси нет, other - настройка чужая. Код 1 - не узнать.
proxy_state() {
  local out
  out=$(T "$TMO" "$SCUTIL" --proxy </dev/null 2>/dev/null) || return 1
  printf '%s\n' "$out" | awk -v port="$PROXY_PORT" '
    /^<dictionary>/{ok=1} /^  [A-Za-z]+ : /{v[$1]=$3}
    function ours(k) { return v[k "Enable"]=="1" && v[k "Proxy"]=="127.0.0.1" && v[k "Port"]==port }
    END{ if(!ok) exit 1
      pac=(v["ProxyAutoConfigEnable"]=="1" || v["ProxyAutoDiscoveryEnable"]=="1")
      if(ours("HTTP") && ours("HTTPS") && !pac) print "on"
      else if(pac || v["HTTPEnable"]=="1" || v["HTTPSEnable"]=="1" || v["SOCKSEnable"]=="1") print "other"
      else print "off" }'
}
# proxy_ours ВИД СЛУЖБА: 0 - стоит наш посредник, 1 - прокси выключен, 2 - не узнать, 3 - включён чужой.
proxy_ours() {
  local out
  out=$(T "$NET_TMO" "$NETSETUP" "-get$1" "$2" </dev/null 2>/dev/null) || return 2
  printf '%s\n' "$out" | awk -v port="$PROXY_PORT" '
    $1=="Enabled:"{e=$2} $1=="Server:"{s=$2} $1=="Port:"{p=$2}
    END{ if(e=="No") exit 1; if(e!="Yes") exit 2; exit (s=="127.0.0.1" && p==port)?0:3 }'
}
# Убирает только нашу настройку, чужую не трогает. Первая же неудача прерывает: повторит следующий вызов.
# Без метки убирать нечего. С any смотрим и сами настройки: метка могла пропасть, а они остаться.
proxy_off() {
  local marked=1
  if [ ! -f "$PROXYFILE" ]; then [ "${1:-}" = any ] || return 0; marked=; fi
  drop_proxy
  case $? in 0) ;; 2) [ -z "$marked" ] || return 1 ;; *) return 1 ;; esac
}
# Код 2 - не прочитать настройки, 1 - настройка не убрана.
drop_proxy() {
  local list st name kind
  list=$(net_services) || { [ -z "$marked" ] || log "ОШИБКА: прокси не убран, networksetup не отдал список служб"; return 2; }
  while IFS=$'\t' read -r st name; do
    for kind in webproxy securewebproxy; do
      proxy_ours "$kind" "$name"
      case $? in
        0) run_for "$NET_TMO" "$NETSETUP" "-set${kind}state" "$name" off || return 1
          proxy_ours "$kind" "$name"; case $? in 1|3) true ;; *) false ;; esac || { log "ОШИБКА: прокси не убран у службы '$name'"; return 1; } ;;
        1|3) ;;
        *) [ -z "$marked" ] || log "ОШИБКА: не прочитать прокси службы '$name'"; return 2 ;;
      esac
    done
  done < <(printf '%s\n' "$list")
  rm -f "$PROXYFILE"
}
# Служба убирает прокси под общей меткой команд: иначе уборка стёрла бы метку начатого рядом proxy-on, и настройку уже никто бы не убрал.
# Метка занята - повторит следующий проход. Ждать нельзя: команда сама может ждать службу.
proxy_off_alone() { ( exec 3<>"$LOCK" && "$LOCKF" -s -t 0 3 && proxy_off ); }
proxy_on() {
  local list st name kind n=0
  list=$(net_services) || { WHY="networksetup не отдал список служб"; return 1; }
  # На неглавной службе может стоять прокси владельца, scutil о нём молчит. Чужую настройку не затираем.
  while IFS=$'\t' read -r st name; do
    [ "$st" = on ] || continue
    for kind in webproxy securewebproxy; do
      proxy_ours "$kind" "$name"
      case $? in
        0|1) ;;
        3) WHY="у службы '$name' стоит другой прокси"; return 1 ;;
        *) WHY="не прочитать прокси службы '$name'"; return 1 ;;
      esac
    done
  done < <(printf '%s\n' "$list")
  # Сначала метка, потом настройка: иначе после обрыва некому было бы её убрать.
  : > "$PROXYFILE" || { WHY="не записать $PROXYFILE"; return 1; }
  WHY="настройка сети не принята"
  while IFS=$'\t' read -r st name; do
    [ "$st" = on ] || continue
    for kind in webproxy securewebproxy; do
      run_for "$NET_TMO" "$NETSETUP" "-set$kind" "$name" 127.0.0.1 "$PROXY_PORT" || return 1
    done
  done < <(printf '%s\n' "$list")
  # macOS применяет настройку не мгновенно.
  while [ "$n" -lt 20 ]; do [ "$(proxy_state)" != on ] || return 0; n=$((n+1)); sleep 0.25; done
  WHY="macOS не применила прокси"; return 1
}

# Приложение могло упасть или закрыться, не убрав настройку: программы ждали бы посредника, которого нет.
# Три отказа подряд: перезапуск приложения и занятый посредник - ещё не повод.
drop_orphan_proxy() {
  [ -f "$PROXYFILE" ] || { NO_RELAY=0; return 0; }
  if T "$TMO" "$NC" -z -w 1 127.0.0.1 "$PROXY_PORT" </dev/null >/dev/null 2>&1; then NO_RELAY=0; return 0; fi
  NO_RELAY=$((NO_RELAY+1)); [ "$NO_RELAY" -ge 3 ] || return 0
  proxy_off_alone || return 0
  NO_RELAY=0
  log "прокси приложения удалён: VPNALL не работает"
}

# ---------- запасной барьер без pf ----------
# "on|off<TAB>имя" служб с настоящим устройством. Профили VPN без устройства не трогаем: сами они в сеть не выходят.
net_services() {
  T "$NET_TMO" "$NETSETUP" -listnetworkserviceorder </dev/null | awk '
    /^\([0-9*]+\) /{st=($1=="(*)")?"off":"on"; name=$0; sub(/^\([0-9*]+\) /,"",name); next}
    /^\(Hardware Port: /{ n=1; if(name!="" && $0 !~ /Device: *\)$/) print st "\t" name; name="" }
    END{exit !n}'
}
# Записать в файл $1, что мы выключили $2. На полном диске не выйдет: тогда помним сами и дописываем, как только появится место.
# Без записи выключенное никто бы не включил обратно.
LOST=
note_off() {
  local entry="$1	$2"
  grep -Fxq -- "$2" "$1" 2>/dev/null || { printf '%s\n' "$2" >> "$1"; } 2>/dev/null && return 0
  printf '%s' "$LOST" | grep -Fxq -- "$entry" || LOST="$LOST$entry
"
  return 1
}
save_lost() {
  local file name left=$LOST
  [ -n "$left" ] || return 0
  LOST=
  while IFS=$'\t' read -r file name; do [ -z "$file" ] || note_off "$file" "$name"; done < <(printf '%s' "$left")
  [ -z "$LOST" ]
}
# Выключенная служба остаётся выключенной после перезагрузки: это и есть закрытое состояние на диске.
net_off() {
  local list i st name rc=0
  save_lost || rc=1
  # Интерфейсы первыми: это быстро. macOS может поднять их снова, поэтому выключаем и службы.
  if list=$(T "$TMO" "$IFCONFIG" -lu); then
    for i in $list; do
      case "$i" in lo*|gif*|stf*|utun*|ipsec*|anpi*) continue ;; esac
      note_off "$RUN/if-down" "$i" || rc=1
      run "$IFCONFIG" "$i" down || rc=1
    done
  else log "ОШИБКА: ifconfig не отдал список интерфейсов"; rc=1; fi
  list=$(net_services) || { log "ОШИБКА: networksetup не отдал список служб"; return 1; }
  while IFS=$'\t' read -r st name; do
    [ "$st" = on ] || continue
    # Сначала запись, потом выключение: иначе после сбоя не узнать, что включать обратно.
    note_off "$NETFILE" "$name" || rc=1
    run_for "$NET_TMO" "$NETSETUP" -setnetworkserviceenabled "$name" off || rc=1
  done < <(printf '%s\n' "$list")
  list=$(net_services) && ! printf '%s\n' "$list" | grep '^on' >/dev/null || { log "КРИТИЧНО: сетевые службы не выключились"; rc=1; }
  return "$rc"
}
# Возвращает только то, что выключили мы.
net_on() {
  local list i name rc=0
  save_lost || { log "ОШИБКА: диск полон, не записать, какие сетевые службы выключены"; return 1; }
  if [ -f "$RUN/if-down" ]; then
    while read -r i; do run "$IFCONFIG" "$i" up || rc=1; done < "$RUN/if-down"
    if [ "$rc" = 0 ]; then rm -f "$RUN/if-down" || rc=1; fi
  fi
  [ -f "$NETFILE" ] || return "$rc"
  list=$(net_services) || { log "ОШИБКА: networksetup не отдал список служб"; return 1; }
  while IFS= read -r name; do
    # Адаптер могли вынуть или переименовать: включать нечего.
    printf '%s\n' "$list" | cut -f2- | grep -Fx -- "$name" >/dev/null || { log "Службы '$name' больше нет, пропускаю"; continue; }
    run_for "$NET_TMO" "$NETSETUP" -setnetworkserviceenabled "$name" on || rc=1
  done < "$NETFILE"
  [ "$rc" = 0 ] || return 1
  list=$(net_services) || return 1
  while IFS= read -r name; do
    if printf '%s\n' "$list" | grep -Fx -- "off	$name" >/dev/null; then log "ОШИБКА: служба '$name' не включилась"; rc=1; fi
  done < "$NETFILE"
  if [ "$rc" = 0 ]; then rm -f "$NETFILE" || rc=1; fi
  return "$rc"
}

# ---------- файрвол ----------
# render_rules closed | connect PHYS | tunnel PHYS TUN | open
# Первое правило - мишень для пробного пакета, последнее в закрытых режимах - общий запрет: по их счётчикам судит probe.
render_rules() {
  echo "block return out quick on lo0 inet proto icmp from any to $CANARY"
  if [ "$1" = open ]; then
    # Запасной запрет на случай, если mac появится между проверками. DNS и системные службы он не ловит.
    echo "block return out quick on ! lo0 proto { tcp udp } all user $GUARD_UID"
    return
  fi
  echo 'pass quick on lo0 all no state'
  echo 'pass out quick inet proto udp from any port 68 to any port 67 user root no state'
  echo 'pass in quick inet proto udp from any port 67 to any port 68 no state'
  case "$1" in connect|tunnel)
    echo "pass out quick on $2 inet proto udp from any to $EP_IP port $EP_PORT user root keep state (if-bound)" ;;
  esac
  # Туннель и DNS общие для всего Mac. Ограничение по uid здесь отрезало бы системный DNS.
  [ "$1" = tunnel ] && echo "pass out quick on $3 inet from $TUN_ADDR to any keep state (if-bound)"
  echo 'block drop in quick all'
  echo 'block return out quick all'
}
pf() { T "$TMO" "$PFCTL" "$@"; }
pf_rules() { pf -a "$ANCHOR" -sr 2>"$RUN/pf$ROLE$CMD.err"; }
pf_enabled() { pf -s info 2>"$RUN/pf$ROLE$CMD.err" | grep 'Status: Enabled' >/dev/null; }
# first | later | none. Точка com.apple/* должна быть первым правилом: чужое quick перед ней обошло бы запрет.
# Строка scrub-anchor с тем же именем не считается.
pf_main() {
  pf -sr 2>"$RUN/pf$ROLE$CMD.err" | awk '/^scrub/{next} NF{n++; if(!at && index($0,"anchor \"com.apple/*\"")==1) at=n}
    END{print (at==1?"first":(at?"later":"none"))}'
}

rules_intact() {
  local cur
  [ -s "$RUN/rules$ROLE.snapshot" ] || return 1
  cur=$(pf_rules) || { log "ОШИБКА: pfctl не читает правила: $(cat "$RUN/pf$ROLE$CMD.err")"; return 1; }
  [ "$cur" = "$(cat "$RUN/rules$ROLE.snapshot")" ]
}

ensure_pf() {
  local out token at
  at=$(pf_main) || { WHY="pfctl не отдал основные правила"; return 1; }
  if [ "$at" = none ]; then
    log "В pf нет системной точки com.apple/*: загружаю штатный /etc/pf.conf"
    run "$PFCTL" -f /etc/pf.conf || { WHY="не загрузить /etc/pf.conf"; return 1; }
    at=$(pf_main) || at=none
  fi
  [ "$at" = first ] || { WHY="точка com.apple/* в pf: $at, а должна быть первым правилом"; return 1; }
  pf_enabled && [ -s "$RUN/pf.token" ] && return 0
  out=$(pf -E 2>&1) || { WHY="pf не включается"; log "КРИТИЧНО: $WHY: $out"; return 1; }
  token=$(printf '%s\n' "$out" | awk '/Token/{print $NF}')
  [ -n "$token" ] || { WHY="pfctl -E не вернул токен"; return 1; }
  printf '%s\n' "$token" > "$RUN/pf.token" || { WHY="не записать токен pf"; return 1; }
  pf_enabled || { WHY="pf остался выключен"; return 1; }
}

# Правила идут в pf через канал: закрыть сеть нужно и на полном диске. $1 - ключ pfctl, $2 - правила.
load_rules() {
  local out rc
  out=$(printf '%s\n' "$2" 2>/dev/null | T "$TMO" "$PFCTL" -a "$ANCHOR" "$1" - 2>&1); rc=$?
  [ "$rc" -ne 124 ] || out="не ответила за $TMO с"
  [ "$rc" -eq 0 ] || log "ОШИБКА ($rc): $PFCTL -a $ANCHOR $1 - :: $out"
  return "$rc"
}
# Загружает правила одной транзакцией, если они другие или кем-то изменены.
ensure_rules() {
  local text now_text changed=1 unsaved=
  text=$(render_rules "$@")
  if [ "$text" = "$LOADED" ]; then
    if rules_intact; then changed=0; else log "Правила изменены или сброшены: восстанавливаю"; fi
  fi
  if [ "$changed" = 1 ]; then
    LOADED=; RECHECK=1; ROUTER_OK=; WHY="правила pf не загрузились"
    load_rules -nf "$text" && load_rules -f "$text" || return 1
    FLUSH=1
    now_text=$(pf_rules) && [ -n "$now_text" ] || { WHY="правила не появились в pf"; return 1; }
    # Не записалось - режим не подтвердим, но загруженные правила сначала должны начать действовать.
    { printf '%s\n' "$text" > "$RUN/rules$ROLE.conf" && printf '%s\n' "$now_text" > "$RUN/rules$ROLE.snapshot"; } 2>/dev/null || unsaved=1
    [ -n "$unsaved" ] || LOADED=$text
  fi
  ensure_pf || return 1
  # Старые разрешённые соединения не должны пережить смену режима.
  # FLUSH сбрасывается только после успеха, чтобы неудачу повторил следующий проход.
  if [ -n "$FLUSH" ]; then run "$PFCTL" -F states || { WHY="старые соединения не сброшены"; return 1; }; FLUSH=; fi
  [ -z "$unsaved" ] || { WHY="не записать состояние"; return 1; }
}

# ---------- проверка запрета делом ----------
# Совпадение текста правил не доказывает, что pf их применяет.
sc_get() { printf 'show %s\nquit\n' "$1" | T "$TMO" "$SCUTIL"; }
router() {
  local out gw
  out=$(sc_get State:/Network/Global/IPv4) || return 1
  gw=$(printf '%s\n' "$out" | awk '$1=="Router"{print $3}')
  if valid_ipv4 "$gw"; then echo "$gw"; fi
}
# Счётчик пакетов первого или последнего правила якоря.
rule_packets() {
  pf -a "$ANCHOR" -vsr 2>"$RUN/pf$ROLE$CMD.err" | awk -v w="$1" '
    /Packets:/{for(i=1;i<NF;i++) if($i=="Packets:"){n++; if(n==1) a=$(i+1); z=$(i+1)}}
    END{if(!n) exit 1; print (w=="first"?a:z)}'
}
# probe АДРЕС first|last: 0 - пакет упёрся в запрет, 1 - прошёл, 2 - счётчик молчит, 3 - не проверить.
probe() {
  local b a rc
  b=$(rule_packets "$2") || { WHY="pfctl не отдал счётчики правил"; return 3; }
  T "$TMO" "$PING" -c 1 -t 1 "$1" >/dev/null 2>&1; rc=$?
  [ "$rc" != 0 ] || { WHY="пробный пакет к $1 прошёл сквозь запрет"; return 1; }
  # Прерванный ping мог ничего не послать, а счётчик растёт и от чужих пакетов.
  [ "$rc" != 124 ] || { WHY="ping не ответил, запрет не проверить"; return 3; }
  a=$(rule_packets "$2") || { WHY="pfctl не отдал счётчики правил"; return 3; }
  case "$a$b" in *[!0-9]*) WHY="непонятные счётчики pf"; return 3 ;; esac
  [ "$a" -gt "$b" ] || { WHY="pf не заметил пробный пакет к $1: правила загружены, но не действуют"; return 2; }
}
# То же до трёх раз, если ответ неясный.
probe_sure() {
  local i rc
  for i in 1 2 3; do probe "$1" "$2"; rc=$?; [ "$rc" -ge 2 ] || break; done
  return "$rc"
}
# Пакет внутрь Mac проверяет, что pf жив. Пакет к своему роутеру - что закрыт настоящий выход; дальше роутера он не идёт.
# Если роутер ответил сквозь запрет, pf сломан до перезагрузки: ставим защёлку, чтобы не пробовать снова и снова.
pf_works() {
  local t gw rc now_gw
  t=$(now)
  [ -z "$RECHECK" ] && [ "$t" -ge "$CHECKED_AT" ] && [ $((t - CHECKED_AT)) -lt "$CHECK_EVERY" ] && return 0
  probe_sure "$CANARY" first || return 1
  CHECKED_AT=$t; RECHECK=
  case "$LOADED" in *'block return out quick all')
    ROUTER_OK=
    gw=$(router) || { WHY="scutil не ответил"; RECHECK=1; return 1; }
    if [ -z "$gw" ]; then
      CHECKED_AT=$((t - CHECK_EVERY + 5)); WHY="нет сети"   # появится сеть - проверим через 5 с
    else
      probe_sure "$gw" last; rc=$?
      # Счётчик молчит и тогда, когда Wi-Fi пропал посреди проверки. Это «нет сети», а не сломанный pf.
      if [ "$rc" = 2 ]; then
        now_gw=$(router) || { WHY="scutil не ответил"; RECHECK=1; return 1; }
        if [ "$now_gw" != "$gw" ]; then rc=gone; CHECKED_AT=$((t - CHECK_EVERY + 5)); WHY="нет сети"; fi
      fi
      # Сеть назвала роутером адрес самого Mac: пакет не вышел наружу, и о запрете он ничего не говорит.
      case "$rc" in 1|2) if route_is "$gw" interface lo0; then rc=gone; CHECKED_AT=$((t - CHECK_EVERY + 5)); WHY="нет сети"; fi ;; esac
      case "$rc" in
        0) ROUTER_OK=1 ;;
        gone) ;;
        *) RECHECK=1
          [ "$rc" = 3 ] || printf '%s\n' "$WHY" > "$RUN/latch"
          return 1 ;;
      esac
    fi ;;
  esac
  printf 'time=%s\nrouter=%s\n' "$t" "${ROUTER_OK:-0}" > "$RUN/verified$ROLE"
}
# Перед тем как что-то разрешить: запрет проверен пакетом к роутеру на живой сети.
proven() {
  [ -n "$ROUTER_OK" ] && return 0
  RECHECK=1
  pf_works && [ -n "$ROUTER_OK" ]
}

# ---------- туннель ----------
detect_phys() {
  local out
  PHYS=; GW=
  out=$(sc_get State:/Network/Global/IPv4) || { WHY="scutil не ответил"; return 1; }
  PHYS=$(printf '%s\n' "$out" | awk '$1=="PrimaryInterface"{print $3}')
  GW=$(printf '%s\n' "$out" | awk '$1=="Router"{print $3}')
  case "$PHYS" in
    '') WHY="нет сети"; return 1 ;;
    utun*|ipsec*|ppp*|lo*) WHY="основной канал $PHYS: работает другой VPN, отключи его и его On Demand"; PHYS=; return 1 ;;
  esac
  printf '%s' "$PHYS" | grep -Eq '^[a-z]+[0-9]+$' && valid_ipv4 "$GW" || { WHY="не определён шлюз"; PHYS=; return 1; }
  if route_is "$GW" interface lo0; then WHY="эта сеть выдаёт за роутер сам Mac, подключись к другой"; PHYS=; return 1; fi
}
route_get() { T "$TMO" "$ROUTE" -n get -inet "$1" 2>/dev/null | awk -v k="$2:" '$1==k{print $2}'; }
# Код проверяется отдельно: ответ команды с ошибкой ничего не доказывает.
route_is() { local out; out=$(route_get "$1" "$2") && [ "$out" = "$3" ]; }
tun_name() { local t; [ -f "$RUN/tun.name" ] && t=$(cat "$RUN/tun.name") && printf '%s' "$t" | grep -Eq '^utun[0-9]+$' && echo "$t"; }

# Номера всех наших wireguard-go. По пути программы, а не по файлу с номером: потерянный файл скрыл бы живой туннель.
# Перед kill от root: в списке не должно быть ничего, кроме номеров.
only_numbers() { case "$1" in *[!0-9[:space:]]*) return 1 ;; esac; }
wg_pids() {
  local list
  list=$(T "$TMO" "$PS" -axo pid=,comm=) && [ -n "$list" ] || return 1
  printf '%s\n' "$list" | awk -v c="$WGGO" '{p=$1; sub(/^ *[0-9]+ +/,""); if($0==c) print p}'
}

handshake_ok() {
  local out t age
  out=$(T "$TMO" "$WG" show "$1" latest-handshakes 2>&1) || { WHY="wg show: $out"; return 1; }
  t=$(printf '%s\n' "$out" | awk 'NR==1{print $2}')
  case "$t" in ''|0|*[!0-9]*) WHY="сервер VPN ещё не ответил"; return 1 ;; esac
  age=$(( $(now) - t ))
  [ "$age" -ge -5 ] || { WHY="часы Mac ушли назад"; return 1; }
  [ "$age" -le "$HANDSHAKE_MAX_AGE" ] || { WHY="сервер VPN молчит $age с"; return 1; }
}

# Все условия, без которых трафик в туннель не разрешается. Ничего не меняет.
tunnel_ok() {
  local tun d p dns
  tun=$(tun_name) || { WHY="нет туннеля"; return 1; }
  p=$(wg_pids) && [ -n "$p" ] || { WHY="процесс wireguard-go не работает"; return 1; }
  T "$TMO" "$IFCONFIG" "$tun" 2>&1 | awk -v a="$TUN_ADDR" '$1=="inet" && $2==a{f=1} END{exit !f}' || { WHY="у $tun нет адреса $TUN_ADDR"; return 1; }
  # Только справка из таблицы маршрутов, пакеты на эти адреса не идут.
  for d in 1.1.1.1 198.51.100.1 $TUN_DNS; do
    route_is "$d" interface "$tun" || { WHY="маршрут $d не через $tun"; return 1; }
  done
  route_is "$EP_IP" interface "$PHYS" && route_is "$EP_IP" gateway "$GW" || { WHY="маршрут к серверу VPN не через $PHYS"; return 1; }
  dns=$(sc_get "$DNS_KEY") || { WHY="scutil не ответил"; return 1; }
  for d in $TUN_DNS; do
    printf '%s\n' "$dns" | awk -v d="$d" '$2==":" && $3==d{f=1} END{exit !f}' || { WHY="DNS туннеля не настроен"; return 1; }
  done
  handshake_ok "$tun"
}

# Сообщения wireguard-go копятся в своём файле, а в журнал переходят отсюда: одинаковые - одной строкой.
# «Failed to send data packets» не переходит: их сотни при каждом выключении сети, а причину журнал и так называет.
wg_log() {
  local line
  [ -s "$RUN/wg.log" ] || return 0
  while IFS= read -r line; do [ -z "$line" ] || log "wireguard-go: $line"; done <<X
$(awk '/Failed to send data packets/{next}
    { sub(/^[A-Z]+: \([^)]*\) [0-9\/]+ [0-9:]+ /,""); gsub(/[[:cntrl:]]/,""); if($0=="") next; if(!c[$0]++) l[++n]=$0 }
    END{ for(i=1;i<=n && i<=20;i++) print l[i] (c[l[i]]>1?" (повторов: " c[l[i]] ")":""); if(n>20) print "и ещё разных сообщений: " n-20 }' "$RUN/wg.log")
X
  : > "$RUN/wg.log"
}

tunnel_down() {
  local pids pid i ep gone= rc=0
  pids=$(wg_pids) || { log "ОШИБКА: не проверить, работает ли wireguard-go"; return 1; }
  only_numbers "$pids" || { log "ОШИБКА: непонятный список процессов wireguard-go"; return 1; }
  if [ -n "$pids" ]; then
    for pid in $pids; do run kill -TERM "$pid" || rc=1; done
    # Пустой список годится, только если его и правда удалось прочитать.
    for i in 1 2 3 4 5 6 7 8 9 10; do if pids=$(wg_pids); then [ -n "$pids" ] || { gone=1; break; }; fi; sleep 0.3; done
    only_numbers "$pids" || { log "ОШИБКА: непонятный список процессов wireguard-go"; return 1; }
    if [ -z "$gone" ]; then
      log "wireguard-go не завершился, останавливаю принудительно"
      for pid in $pids; do run kill -KILL "$pid" || rc=1; done
      sleep 0.3
      pids=$(wg_pids) && [ -z "$pids" ] || { log "ОШИБКА: wireguard-go не остановлен"; return 1; }
    fi
    rc=0   # важен итог: процессов не осталось
  fi
  wg_log
  rm -f "$RUN/tun.name" || rc=1
  if [ -f "$RUN/endpoint.route" ]; then
    read -r ep < "$RUN/endpoint.route"
    # Маршрут мог исчезнуть вместе с Wi-Fi, поэтому удаляем, только если он есть.
    if [ "$(route_get "$ep" destination)" = "$ep" ]; then run "$ROUTE" -n delete -inet -host "$ep" || rc=1; fi
    rm -f "$RUN/endpoint.route" || rc=1
  fi
  if ! sc_get "$DNS_KEY" | grep 'No such key' >/dev/null; then
    printf 'remove %s\nquit\n' "$DNS_KEY" | T "$TMO" "$SCUTIL" || rc=1
    sc_get "$DNS_KEY" | grep 'No such key' >/dev/null || { log "ОШИБКА: DNS туннеля не убран"; rc=1; }
  fi
  return "$rc"
}

tunnel_up() {
  local tun i rc why
  WHY="туннель не создан"
  tunnel_down || return 1
  WG_TUN_NAME_FILE="$RUN/tun.name" LOG_LEVEL=error "$WGGO" -f utun >> "$RUN/wg.log" 2>&1 &
  disown
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$RUN/tun.name" ] && break; sleep 0.5; done
  tun=$(tun_name) || { WHY="wireguard-go не создал utun"; return 1; }
  # Ключ идёт через канал: не попадает ни в аргументы, ни во временный файл.
  # Повтор нужен, потому что имя utun появляется чуть раньше управляющего сокета.
  for i in 1 2 3 4; do
    # Что ответил wg, в журнал не пишем: о неверном ключе он сообщает вместе с самим ключом.
    parse_conf "$CONF" setconf | T "$TMO" "$WG" setconf "$tun" /dev/stdin >/dev/null 2>&1; rc=$?
    [ "$rc" != 0 ] || break
    [ "$i" -lt 4 ] || { WHY="wg setconf не принял конфиг"; log "ОШИБКА ($rc): $WHY"; return 1; }
    sleep 0.5
  done
  run "$IFCONFIG" "$tun" inet "$TUN_ADDR" "$TUN_ADDR" netmask 255.255.255.255 mtu "$TUN_MTU" up || return 1
  echo "$EP_IP" > "$RUN/endpoint.route"
  run "$ROUTE" -n add -inet -host "$EP_IP" "$GW" || return 1
  run "$ROUTE" -n add -inet -net 0.0.0.0/1 -interface "$tun" || return 1
  run "$ROUTE" -n add -inet -net 128.0.0.0/1 -interface "$tun" || return 1
  printf 'd.init\nd.add ServerAddresses * %s\nd.add SupplementalMatchDomains * ""\nset %s\nquit\n' "$TUN_DNS" "$DNS_KEY" | T "$TMO" "$SCUTIL" ||
    { WHY="scutil не записал DNS"; return 1; }
  i=0
  while [ "$i" -lt "$HANDSHAKE_WAIT" ]; do
    tunnel_ok && return 0
    why=$WHY; decide
    [ "$WANT" = tunnel ] || { WHY="профиль сменился"; return 1; }
    WHY=$why; sleep 1; i=$((i+1))
  done
  return 1
}

# ---------- режимы ----------
# Файл state читают status и сторож: по времени и номеру процесса сторож судит, жива ли служба.
# Код 1: режим не записан. Разрешать что-либо после этого нельзя: сторож и status судили бы по прежнему режиму.
set_mode() {
  [ "$MODE" = "$1" ] || log "Режим: $1. $2"
  MODE=$1
  printf 'mode=%s\ntime=%s\npid=%s\ndetail=%s\nprofiles=%s\n' "$1" "$(now)" "$$" "$2" "$GUARD_USER:$OPEN_USER:$ALL_USERS" > "$RUN/state.new" && mv -f "$RUN/state.new" "$RUN/state" ||
    { WHY="не записать состояние"; log "ОШИБКА: $WHY"; return 1; }
}
# pf не подтвердил запрет: закрываем сеть без него.
emergency() {
  log "КРИТИЧНО: $1. Выключаю сетевые службы"
  if net_off; then set_mode failed "$1. Сеть закрыта запасным барьером"
  else set_mode failed "$1. Запасной барьер сработал не полностью, защита НЕ гарантирована: выключи Wi-Fi и вынь кабель"; fi
}
go_closed() {
  if [ -f "$RUN/latch" ]; then
    emergency "$(cat "$RUN/latch"). Нужна перезагрузка Mac"; return 1
  fi
  if ensure_rules closed && pf_works; then
    if [ -f "$NETFILE" ] || [ -f "$RUN/if-down" ] || [ -n "$LOST" ]; then
      if net_on; then log "Запрет pf проверен, сетевые службы включены"; else log "ОШИБКА: не все сетевые службы включены, повторю"; fi
      RECHECK=1
    fi
    set_mode closed "$1"
  else emergency "$WHY"; return 1; fi
}
tunnel_failed() {
  local reason=$1 wait
  FAILS=$((FAILS+1)); wait=$((FAILS*10)); [ "$wait" -gt 60 ] && wait=60
  # После каждого запуска Wi-Fi ещё несколько секунд подключается. Это ожидание, а не ошибка.
  if [ "$reason" = "нет сети" ]; then
    FAILS=0; wait=2; reason="жду Wi-Fi"
    log "Жду Wi-Fi. Сеть закрыта"
  else
    log "ОШИБКА VPN: $reason. Сеть закрыта, повтор через $wait с"
    reason="VPN не работает: $reason"
  fi
  NEXT_TRY=$(( $(now) + wait ))
  go_closed "$reason"
  tunnel_down
}

trial_expired() {
  local t
  [ -f "$TRIAL" ] || return 1
  t=$(cat "$TRIAL")
  case "$t" in ''|*[!0-9]*) log "ОШИБКА: повреждён $TRIAL, считаю срок вышедшим"; return 0 ;; esac
  [ "$(now)" -ge "$t" ]
}

# Пока шли проверки туннеля, могло появиться окно входа или закончиться пробное время.
still_allowed() {
  decide
  if [ "$WANT" = tunnel ]; then
    trial_expired || return 0
    WHY="пробный срок вышел: on - оставить защиту, off - снять"
  else WHY="профиль сменился"; fi
  go_closed "$WHY"
  tunnel_down
  return 1
}

tick() {
  local oldp oldg why size
  retry_settings
  decide
  if [ "$WANT" = tunnel ] || { [ "$MODE" = open ] && [ $(( $(now) - CLEAN_AT )) -ge "$CALM_KEEP" ]; }; then CLEAN_AT=0; CLEANED=; CLEAN_SEEN=; CALM_NEED=0; fi
  # Конец пробы не снимает защиту: он закрывает сеть профилю mac, пока владелец не выберет on или off.
  if [ "$WANT" = tunnel ] && trial_expired; then WANT=closed; WHY="пробный срок вышел: on - оставить защиту, off - снять"; fi
  case "$WANT" in
    open)
      if [ "$MODE" != open ]; then
        go_closed "переход к $OPEN_USER" || return 1
        tunnel_down || { log "ОШИБКА: туннель не убран, сеть остаётся закрытой"; return 1; }
        proven || { why=$WHY; go_closed "жду проверки запрета: $why"; return 1; }
        [ "$CLEAN_AT" = 0 ] || CLEAN_SEEN=1
        # macOS могла запустить закрытые службы снова: сеть ждёт, пока их нет несколько проверок подряд.
        if [ "$CALM" -lt "$CALM_NEED" ]; then CALM=$((CALM+1)); go_closed "проверяю, что $GUARD_USER вышел полностью"; return; fi
        # Сеанс мог появиться, пока убирался туннель.
        decide
        [ "$WANT" = open ] || { CALM=0; return 0; }
      fi
      # Режим записан раньше правил: если служба зависнет между ними, сторож закроет сеть быстро.
      if ! set_mode open "обычный интернет для $OPEN_USER" || ! ensure_rules open || ! pf_works; then why=$WHY; go_closed "открытый режим не подтверждён: $why"; return 1; fi
      FAILS=0; NEXT_TRY=0
      # Посредник живёт в профиле с VPN: здесь он только оставил бы программы без сети.
      if [ -f "$PROXYFILE" ]; then proxy_off_alone; fi ;;
    tunnel)
      if [ -n "$ALL_USERS" ] && [ -e "$PROXYFILE" ]; then
        go_closed "убираю прокси приложения" || return 1
        proxy_off || return 1
      fi
      if [ -z "$EP_IP" ]; then go_closed "конфиг WireGuard не годится"; return; fi
      if [ "$MODE" = tunnel ]; then
        oldp=$PHYS; oldg=$GW
        if ! detect_phys; then tunnel_failed "$WHY"; return 1; fi
        if [ "$PHYS/$GW" != "$oldp/$oldg" ]; then FAILS=0; tunnel_failed "сеть сменилась"; NEXT_TRY=0; return 1; fi
        if ! tunnel_ok; then tunnel_failed "$WHY"; return 1; fi
        # Туннель может работать неделями: файл сообщений не должен расти без конца.
        if [ -s "$RUN/wg.log" ] && size=$(T "$TMO" "$STAT" -f %z "$RUN/wg.log") && [ "$size" -ge "$LOG_MAX" ]; then wg_log; fi
        still_allowed || return 1
        ensure_rules tunnel "$PHYS" "$(tun_name)" && pf_works || { tunnel_failed "$WHY"; return 1; }
        set_mode tunnel "VPN через $(tun_name)" || { tunnel_failed "$WHY"; return 1; }
        drop_orphan_proxy
        return 0
      fi
      if [ "$(now)" -lt "$NEXT_TRY" ]; then go_closed "жду повтора VPN"; return; fi
      go_closed "поднимаю VPN" || return 1
      detect_phys || { tunnel_failed "$WHY"; return 1; }
      proven || { tunnel_failed "$WHY"; return 1; }
      ensure_rules connect "$PHYS" || { tunnel_failed "$WHY"; return 1; }
      tunnel_up || { tunnel_failed "$WHY"; return 1; }
      still_allowed || return 1
      ensure_rules tunnel "$PHYS" "$(tun_name)" && pf_works || { tunnel_failed "$WHY"; return 1; }
      set_mode tunnel "VPN через $(tun_name)" || { tunnel_failed "$WHY"; return 1; }
      FAILS=0; NEXT_TRY=0 ;;
    *)
      go_closed "$WHY" || return 1
      tunnel_down
      FAILS=0; NEXT_TRY=0
      # Только когда сеть уже закрыта.
      if [ "$SESSION" = present ]; then end_leftovers; set_mode closed "$WHY"; else CALM=0; fi ;;
  esac
}

# Папка должна быть нашей: /var/run доступна для записи не только root.
prepare_run() { [ ! -L "$RUN" ] && mkdir -p "$RUN" && [ -O "$RUN" ] && chmod 700 "$RUN" || { echo "vpn-guard: нет $RUN или она чужая" >&2; exit 1; }; }

# Остановка службы, в том числе при выключении Mac: сеть закрывается и на диске, до следующего запуска.
stop_daemon() {
  trap '' TERM INT HUP
  log "Остановка: закрываю сеть, сетевые службы выключены до следующего запуска"
  ensure_rules closed || log "ОШИБКА: $WHY"
  net_off || log "ОШИБКА: сетевые службы выключены не полностью"
  tunnel_down
  rm -f "$RUN/state"
  exit 143
}
daemon() {
  LOG_TO_FILE=1
  trap stop_daemon TERM INT HUP
  prepare_run
  log "Запуск"
  # Сначала закрыть, потом читать настройки: ошибка в них не должна открыть сеть.
  ensure_rules closed || log "ОШИБКА: $WHY"
  # Соединения, открытые до запуска, могут идти мимо pf (Skywalk): обрываем их, выключив сеть.
  # Обратно её включит go_closed, когда запрет проверен делом.
  net_off || log "ОШИБКА: сетевые службы выключены не полностью"
  go_closed "запуск"
  tunnel_down
  load_settings "$SETTINGS" || GUARD_UID=
  SETTINGS_AT=$(now)
  [ -z "$OPEN_GONE" ] || log "ВНИМАНИЕ: профиля $OPEN_USER нет в macOS, обычного интернета у него не будет"
  load_conf "$CONF" || EP_IP=
  while :; do
    tick
    if [ "$MODE" = open ]; then sleep "$POLL_OPEN"; else sleep "$POLL"; fi
  done
}

# ---------- сторож ----------
# Отдельный процесс launchd: закрывает сеть, если основная служба не запустилась, упала или зависла.
main_alive() {
  local k v mode= at= pid= age max=$OTHER_MAX
  MAIN_PID=
  [ -f "$RUN/state" ] || return 1
  while IFS='=' read -r k v; do
    case "$k" in mode) mode=$v ;; time) at=$v ;; pid) pid=$v ;; esac
  done < "$RUN/state"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  MAIN_PID=$pid
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  case "$mode" in open) max=$OPEN_MAX ;; closed|tunnel|failed) ;; *) return 1 ;; esac
  age=$(( $(now) - at ))
  [ "$age" -ge -5 ] && [ "$age" -le "$max" ]
}
watch_once() {
  local dead
  save_lost
  if main_alive; then
    [ -z "$DEAD_SINCE" ] || log "Основная служба работает"
    DEAD_SINCE=; return 0
  fi
  [ -n "$DEAD_SINCE" ] || { DEAD_SINCE=$(now); LOADED=; log "Основная служба не отвечает или ещё не запущена: закрываю сеть"; }
  dead=$(( $(now) - DEAD_SINCE ))
  if ! ensure_rules closed || ! pf_works; then log "КРИТИЧНО: $WHY"; net_off
  # Служба не вернулась: закрываем и на диске, чтобы сеть не открыла перезагрузка.
  elif [ "$dead" -ge "$DOWN_AFTER" ]; then net_off; fi
  if [ -n "$MAIN_PID" ] && [ "$dead" -ge "$KILL_AFTER" ]; then
    log "Основная служба зависла: перезапускаю"
    run "$LAUNCHCTL" kill SIGKILL "system/$LABEL"
  fi
  return 1
}
watchdog() {
  LOG=$WATCH_LOG; LOG_TO_FILE=1; ROLE=.watch
  prepare_run
  trap 'exit 143' TERM INT HUP
  while :; do watch_once; sleep 1; done
}

# ---------- команды ----------
need_root() {
  local out rc
  if [ -z "$DEADLINE" ]; then
    [ "$(/usr/bin/id -u)" = 0 ] || die "нужен sudo"
    return 0
  fi
  out=$(T "$TMO" "$ID" -u); rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = 0 ] && return 0
  if [ "$rc" -eq 124 ]; then echo "ПЛОХО: не определить uid root: команда id не ответила за $TMO с"; exit 1; fi
  die "нужен sudo"
}
# 0 - загружена, 1 - нет, 2 - неизвестно: launchctl завис или ответил непонятно. Неизвестность - не «нет».
# Заодно JOB_STATE и JOB_PID по версии launchd.
service_loaded() {
  local out rc
  JOB_STATE=; JOB_PID=
  out=$(T "$TMO" "$LAUNCHCTL" print "system/$1" 2>/dev/null); rc=$?
  case "$rc" in 0) ;; 113) return 1 ;; *) return 2 ;; esac
  JOB_STATE=$(printf '%s\n' "$out" | awk '$1=="state" && $2=="="{print $3; exit}')
  JOB_PID=$(printf '%s\n' "$out" | awk '$1=="pid" && $2=="="{print $3; exit}')
}
# Запустится ли служба после перезагрузки: 0 - да, 1 - нет, 2 - неизвестно.
autostart() {
  local out
  out=$(T "$TMO" "$LAUNCHCTL" print-disabled system 2>/dev/null) || return 2
  printf '%s\n' "$out" | awk -v l="\"$1\"" '/disabled services/{ok=1} $1==l && $2=="=>"{off=($3 ~ /^(disabled|true)/)} END{exit (!ok?2:(off?1:0))}'
}

# Одна команда, которая меняет состояние, на весь Mac: из терминала, установщика или моста VPNALL.
# Метка - flock на дескрипторе 3. Его наследуют все программы команды, ядро снимет метку с последней из них.
# Мост передаёт дескриптор уже занятым. Проверяем, что это тот самый файл, и блокируем его же: повтор безвреден.
# Любая неясность (чужой файл, нет ответа, непонятный код) - отказ: команда не начинается.
lock_is_fd3() {
  local a b
  a=$({ T "$TMO" "$STAT" -f %d:%i <&3; } 2>/dev/null) && b=$(T "$TMO" "$STAT" -f %d:%i "$LOCK" 2>/dev/null) && [ -n "$a" ] && [ "$a" = "$b" ]
}
acquire_lock() {
  local rc
  [ -d "$BASE" ] || die "нет $BASE: vpn-guard не установлен"
  [ ! -L "$LOCK" ] || die "$LOCK - ссылка"
  if [ -e "$LOCK" ]; then [ -f "$LOCK" ] && [ -O "$LOCK" ] || die "$LOCK создан не нами, ничего не изменено"; fi
  lock_is_fd3 || exec 3<>"$LOCK" || die "не открыть $LOCK"
  "$LOCKF" -s -t 2 3; rc=$?
  case "$rc" in
    0) ;;
    75) die "другая команда vpn-guard ещё выполняется, ничего не изменено" ;;
    *) die "не занять $LOCK (код $rc), ничего не изменено" ;;
  esac
  # Пока ждали, uninstall мог удалить файл. Метка на удалённом файле никого не останавливает.
  lock_is_fd3 || die "$LOCK заменён во время ожидания, ничего не изменено. Повтори"
  # По времени изменения файла мост узнаёт, что после запроса пароля была другая команда.
  printf '%s %s\n' "$$" "$(now)" >&3 || die "не записать $LOCK"
}

# Правила нашего якоря. Пустой якорь pfctl может не найти: это тоже «правил нет». Код 1 - не узнать.
anchor_rules() {
  pf_rules && return 0
  grep -Eqi 'does not exist|Invalid argument' "$RUN/pf$ROLE$CMD.err" && return 0
  log "ОШИБКА: не проверить, сняты ли правила: $(cat "$RUN/pf$ROLE$CMD.err")"; return 1
}
# Полный откат сети. Туннель убирается, пока правила ещё закрывают сеть.
# Файлы правил и токен остаются, пока шаг не подтверждён: по ним повторный off продолжает.
cleanup_all() {
  local rc=0 left token info
  tunnel_down || { log "ОШИБКА: туннель не убран, запрет НЕ снят"; return 1; }
  # Файлов rules нет, если с загрузки Mac правила не ставились. Но верим не им, а самому pf.
  if [ -f "$RUN/rules.conf" ] || [ -f "$RUN/rules.watch.conf" ] || ! left=$(anchor_rules) || [ -n "$left" ]; then
    run "$PFCTL" -a "$ANCHOR" -F rules || rc=1
  fi
  left=$(anchor_rules) || rc=1
  [ -z "$left" ] || { log "ОШИБКА: правила остались в pf"; rc=1; }
  [ "$rc" != 0 ] || rm -f "$RUN"/rules*.conf "$RUN"/rules*.snapshot || rc=1
  if [ -s "$RUN/pf.token" ]; then
    token=$(cat "$RUN/pf.token")
    # pf могли выключить без нас, тогда освобождать нечего.
    if ! info=$(pf -s info 2>&1); then log "ОШИБКА: не проверить, включён ли pf: $info"; rc=1
    else
      case "$info" in *'Status: Enabled'*)
        # Токен, которого pf уже не знает, тоже освобождён.
        run "$PFCTL" -X "$token" || { info=$(pf -s References 2>&1) && ! printf '%s\n' "$info" | grep -Fw -- "$token" >/dev/null; } || token= ;;
      esac
      if [ -n "$token" ]; then rm -f "$RUN/pf.token" || rc=1; else rc=1; fi
    fi
  fi
  rm -f "$RUN"/verified* "$RUN/latch" "$RUN/state" "$RUN/wg.log" || rc=1
  net_on || { log "ОШИБКА: включи службы сам: Системные настройки > Сеть, список в $NETFILE"; rc=1; }
  proxy_off any || { log "ОШИБКА: убери прокси сам: Системные настройки > Сеть > Подробнее > Прокси"; rc=1; }
  return "$rc"
}

# T часто вызывается в канале или подстановке. Файл собирает причины из всех дочерних оболочек.
begin_checks() {
  TIMEOUT_FILE=$(T "$TMO" /usr/bin/mktemp "$STATUS_TMPDIR/vpn-guard-$1.XXXXXX" 2>/dev/null) &&
    [ -f "$TIMEOUT_FILE" ] && [ -O "$TIMEOUT_FILE" ] && return 0
  TIMEOUT_FILE=
  echo "ПЛОХО: не создать файл диагностики в $STATUS_TMPDIR"
  return 1
}
end_checks() {
  local rc=$1
  if [ -s "$TIMEOUT_FILE" ]; then cat "$TIMEOUT_FILE"; rc=1; fi
  if [ -n "$TIMEOUT_FILE" ]; then rm -f "$TIMEOUT_FILE" || rc=1; fi
  TIMEOUT_FILE=
  return "$rc"
}

status() {
  local DEADLINE=$((SECONDS + STATUS_MAX))
  need_root
  status_report
}

state_field() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }
# Часть status о режиме. $1 - содержимое state, $2 - номер процесса основной службы по словам launchd.
state_report() {
  local rc=0 age mode
  mode=$(state_field "$1" mode); age=$(state_field "$1" time)
  case "$mode:$age" in open:|closed:|tunnel:|failed:|*:*[!0-9]*) mode= ;; open:*|closed:*|tunnel:*|failed:*) ;; *) mode= ;; esac
  [ -n "$mode" ] || { echo "ПЛОХО: режим неизвестен, основная служба не работает"; return 1; }
  settings_applied || { echo "ПЛОХО: настройка профилей не завершена, повтори profiles"; rc=1; }
  age=$(( $(now) - age ))
  echo "Режим: $mode ($(state_field "$1" detail)), обновлён $age с назад"
  [ "$age" -le "$OTHER_MAX" ] || { echo "ПЛОХО: служба давно не отвечала"; rc=1; }
  [ -z "$2" ] || [ "$2" = "$(state_field "$1" pid)" ] || { echo "ПЛОХО: режим записан прежней службой"; rc=1; }
  STATUS_CHECK="файрвол"
  if pf_enabled && [ "$(pf_main)" = first ] && rules_intact; then echo "Файрвол: включён, правила совпадают"; else echo "ПЛОХО: файрвол выключен или правила другие"; rc=1; fi
  if [ -f "$RUN/verified" ] && age=$(( $(now) - $(awk -F= '$1=="time"{print $2}' "$RUN/verified") )) && [ "$age" -le $((CHECK_EVERY * 2 + 30)) ]; then
    echo "Запрет проверен пробным пакетом $age с назад$(grep -q '^router=1' "$RUN/verified" || echo ', но только внутри Mac')"
  else echo "ПЛОХО: запрет давно не проверялся пробным пакетом"; rc=1; fi
  [ "$mode" != failed ] || rc=1
  if [ "$mode" = tunnel ]; then
    STATUS_CHECK="VPN"
    if detect_phys && tunnel_ok; then echo "VPN: работает через $(tun_name)"; else echo "ПЛОХО: VPN: $WHY"; rc=1; fi
  fi
  return "$rc"
}

# Права уже проверены в status или selftest. Повторный id после истечения срока
# прервал бы test до вывода накопленных причин.
status_report() {
  local rc=0 age mode l i st out main= now_on others single= STATUS_CHECK= limit=$((SECONDS + STATUS_MAX))
  [ "$DEADLINE" -ge "$limit" ] || limit=$DEADLINE
  local DEADLINE=$limit
  [ -x "$TIMEOUT" ] || { echo "ПЛОХО: нет $TIMEOUT, общий срок status не обеспечен"; rc=1; }
  begin_checks status || rc=1
  for l in "$LABEL" "$WATCH_LABEL"; do
    STATUS_CHECK="служба $l"
    service_loaded "$l"; age=$?
    [ "$l" != "$LABEL" ] || main=$JOB_PID
    [ "$age" != 0 ] || { [ "$JOB_STATE" = running ] && [ -n "$JOB_PID" ]; } || { echo "ПЛОХО: служба $l загружена, но не работает"; rc=1; }
    STATUS_CHECK="автозапуск службы $l"
    autostart "$l"; mode=$?
    case "$age" in
      0) echo "Служба $l: загружена"
        case "$mode" in
          1) echo "ПЛОХО: автозапуск службы $l отключён, после перезагрузки её не будет"; rc=1 ;;
          2) echo "ПЛОХО: не проверить автозапуск службы $l"; rc=1 ;;
        esac ;;
      1) echo "ПЛОХО: служба $l НЕ загружена"; rc=1
        [ "$mode" = 1 ] || echo "ВНИМАНИЕ: автозапуск службы $l не отключён, после перезагрузки она вернётся" ;;
      *) echo "ПЛОХО: launchd не отвечает, загружена ли служба $l"; rc=1 ;;
    esac
  done
  STATUS_CHECK="настройки"
  if load_settings "$SETTINGS"; then
    [ -n "$OPEN_USER" ] || single=1
    echo "Профиль с VPN: $GUARD_USER"
    echo "Второй профиль: ${OPEN_USER:-не задан}"
    echo "Вариант профилей: $(profile_mode)"
    if [ -e "$SETTINGS.new" ]; then echo "ПЛОХО: настройка профилей не завершена, повтори profiles"; rc=1; fi
    [ -z "$OPEN_GONE" ] || echo "ВНИМАНИЕ: профиля $OPEN_USER нет в macOS, обычного интернета у него не будет"
    load_conf "$CONF" || rc=1
  else rc=1; fi
  now_on=$(server_name "$CONF") && echo "Сервер VPN: $now_on"
  if [ -n "$now_on" ] && [ -f "$SERVERS/$now_on.conf" ] && [ ! -d "$BASE/restore" ] && ! cmp -s "$SERVERS/$now_on.conf" "$CONF"; then echo "Новый файл этого сервера ещё не действует: use $now_on"; fi
  others=$(server_list | grep -vxF -- "${now_on:--}" | tr '\n' ' ') && echo "Можно выбрать: ${others% }"
  [ ! -d "$BASE/restore" ] || echo "ВНИМАНИЕ: добавление серверов прервалось, список остался прежним. Добавь файлы ещё раз, а до этого их не удаляй"
  STATUS_CHECK="прокси"
  case "$(proxy_state)" in
    on) echo "Прокси: включён" ;;
    off) echo "Прокси: выключен" ;;
    other) echo "Прокси: в macOS стоит другой" ;;
    *) echo "Прокси: не проверить" ;;
  esac
  # Вышел ли защищённый профиль и как настроено переключение, важно только для второго профиля.
  STATUS_CHECK="остатки процессов $GUARD_USER"
  [ -n "$single" ] || session_state
  STATUS_CHECK="текущий пользователь"
  echo "На экране: $(console_user)"
  [ -n "$single" ] || case "$SESSION" in
    absent) echo "${GUARD_USER:-?}: вышел полностью" ;;
    present) echo "${GUARD_USER:-?}: ещё работает - $LEFT" ;;
    *) echo "${GUARD_USER:-?}: не проверить, вышел ли" ;;
  esac
  STATUS_CHECK="быстрое переключение"
  if [ -n "$single" ]; then :
  elif fus_off; then
    echo "Быстрое переключение: выключено"
    [ ! -e "$RUN/fus-restart" ] || echo "ВНИМАНИЕ: перезагрузи Mac, чтобы выключить быстрое переключение во всех сеансах"
  else echo "ВНИМАНИЕ: быстрое переключение включено, у $OPEN_USER сети не будет"; fi
  # Режим и правила читаются по очереди. Если служба за это время сменила режим, ответ собирается заново.
  for i in 1 2 3 4; do
    st=$(cat "$RUN/state" 2>/dev/null) || st=
    [ -n "$st" ] && [ "$i" -lt 4 ] || break
    out=$(state_report "$st" "$main"); mode=$?
    [ "$(state_field "$st" mode)" != "$(state_field "$(cat "$RUN/state" 2>/dev/null)" mode)" ] || break
  done
  if [ -z "$st" ]; then
    echo "ПЛОХО: режим неизвестен, основная служба не работает"; rc=1
    # Откат мог оборваться: службы уже нет, а запрет ещё стоит.
    if [ -z "$main" ]; then
      STATUS_CHECK="файрвол"
      if ! out=$(anchor_rules 2>/dev/null); then echo "ПЛОХО: не проверить, снят ли запрет, повтори off"
      elif [ -n "$out" ]; then echo "ПЛОХО: запрет ещё стоит, повтори off"; fi
    fi
  elif [ "$i" = 4 ]; then echo "ПЛОХО: режим меняется, повтори status"; rc=1
  else printf '%s\n' "$out"; [ "$mode" = 0 ] || rc=1; fi
  if [ -f "$NETFILE" ]; then echo "Запасной барьер: выключены сетевые службы: $(tr '\n' ';' < "$NETFILE")"; fi
  if [ -f "$TRIAL" ]; then
    if trial_expired; then
      if [ -n "$ALL_USERS" ]; then echo "Пробный срок вышел: сеть закрыта во всех профилях. on - оставить защиту, off - снять"
      else echo "Пробный срок вышел: у $GUARD_USER сеть закрыта. on - оставить защиту, off - снять"; fi
    else echo "Пробный режим до: $(date -r "$(cat "$TRIAL")" '+%F %T')"; fi
  fi
  end_checks "$rc"
}

# Проверяет установку, ничего не меняя. Трафик наружу не отправляет.
selftest() {
  local rc=0 f m n STATUS_CHECK= DEADLINE=$((SECONDS + TEST_MAX))
  need_root
  [ -x "$TIMEOUT" ] || { echo "ПЛОХО: нет $TIMEOUT, общий срок test не обеспечен"; rc=1; }
  begin_checks test || rc=1
  TEST_FILE=$TIMEOUT_FILE
  ok() { echo "ок    $1"; }
  bad() { echo "ПЛОХО $1"; rc=1; }
  for f in "$BASE/vpn-guard.sh" "$WG" "$WGGO" "$CONF" "$SETTINGS" "$PLIST" "$WATCH_PLIST"; do
    STATUS_CHECK="права $f"
    if check_root_path "$f"; then ok "только root: $f"; else bad "права: $f"; fi
  done
  STATUS_CHECK="доступ к ключу"
  if check_secret_mode "$CONF"; then ok "ключ закрыт"; else bad "ключ открыт"; fi
  STATUS_CHECK="настройки"
  if load_settings "$SETTINGS"; then ok "профили $GUARD_USER${OPEN_USER:+ / $OPEN_USER}"; else bad "настройки"; fi
  for n in $(server_list); do
    STATUS_CHECK="сервер $n"
    f="$SERVERS/$n.conf"
    if check_root_path "$f" && check_secret_mode "$f" && load_conf "$f"; then ok "сервер $n"; else bad "сервер $n"; fi
  done
  if load_conf "$CONF"; then ok "конфиг WireGuard"; else bad "конфиг WireGuard"; fi
  for f in "$PLIST" "$WATCH_PLIST"; do
    STATUS_CHECK="plist $f"
    if T "$TMO" /usr/bin/plutil -lint "$f" >/dev/null; then ok "plist: $f"; else bad "plist: $f"; fi
  done
  for m in closed 'connect en0' 'tunnel en0 utun9' open; do
    STATUS_CHECK="синтаксис правил $m"
    # shellcheck disable=SC2086
    if render_rules $m | pf -nf - >/dev/null 2>&1; then ok "синтаксис правил: $m"; else bad "синтаксис правил: $m"; fi
  done
  STATUS_CHECK="список сетевых служб"
  if net_services >/dev/null; then ok "список сетевых служб читается"; else bad "networksetup: запасной барьер не сработает"; fi
  [ ! -x "$TIMEOUT" ] || ok "пределы времени команд"
  echo "--- текущее состояние"
  if [ "$SECONDS" -ge "$DEADLINE" ]; then
    echo "ПЛОХО: срок test истёк, текущее состояние не проверено"
    rc=1
  else
    status_report || rc=1
  fi
  TIMEOUT_FILE=$TEST_FILE; TEST_FILE=
  end_checks "$rc"
}

# 0 - служба точно выгружена.
stop_service() {
  local i=0
  service_loaded "$1"; [ $? != 1 ] || return 0
  run_for 40 "$LAUNCHCTL" bootout "system/$1" || log "bootout вернул ошибку, проверяю результат"
  while :; do
    service_loaded "$1"; [ $? != 1 ] || return 0
    [ "$i" -lt "$STOP_TRIES" ] || return 1
    sleep "$WAIT_STEP"; i=$((i+1))
  done
}
# Порядок такой, чтобы обрыв в любом месте не оставил Mac без защиты навсегда: автозапуск отключается последним,
# и до этого перезагрузка возвращает защиту. Сеть открывает cleanup_all, а до него она закрыта.
off() {
  need_root
  LOG_TO_FILE=; CMD=${CMD:-.off.$$}
  local l list failed=
  acquire_lock
  mkdir -p "$RUN" || exit 1
  for l in "$WATCH_LABEL" "$LABEL"; do
    service_loaded "$l"; [ $? != 2 ] || die "launchd не отвечает, загружена ли служба $l. Ничего не изменено"
  done
  if load_settings "$SETTINGS"; then
    if [ -n "$ALL_USERS" ]; then echo "ВНИМАНИЕ: после отката программы всех профилей выйдут в интернет напрямую."
    else
      session_state
      [ "$SESSION" = absent ] || echo "ВНИМАНИЕ: $GUARD_USER ещё работает (${LEFT:-не проверить}). После отката его программы выйдут в интернет напрямую."
    fi
  fi
  # Сторож первым, иначе он снова закроет сеть. Службе launchd даёт до 30 с.
  stop_service "$WATCH_LABEL" || die "не подтверждено, что сторож остановился. Запрет не снят, повтори off"
  if ! stop_service "$LABEL"; then
    # Основная служба могла остаться: ей нужен сторож.
    run "$LAUNCHCTL" bootstrap system "$WATCH_PLIST" || log "ОШИБКА: сторож не возвращён"
    die "не подтверждено, что служба $LABEL остановилась. Запрет не снят. Повтори off или перезагрузи Mac: защита вернётся сама"
  fi
  cleanup_all || die "откат выполнен не полностью, см. сообщения выше. Повтори off. После перезагрузки защита вернётся сама"
  rm -f "$TRIAL" || die "не удалён $TRIAL"
  for l in "$WATCH_LABEL" "$LABEL"; do
    # Один сторож после перезагрузки закрыл бы сеть, а поднять VPN было бы некому. Не отключился он - не трогаем и службу.
    [ -n "$failed" ] || run "$LAUNCHCTL" disable "system/$l"
    autostart "$l"; [ $? = 1 ] || failed="$failed $l"
  done
  [ "$failed" != " $WATCH_LABEL" ] || die "сеть открыта, но автозапуск сторожа не отключён. После перезагрузки он закроет сеть, а VPN не включится. Повтори off"
  [ -z "$failed" ] || die "сеть открыта, но автозапуск не отключён:$failed. После перезагрузки защита вернётся. Повтори off"
  for l in "$WATCH_LABEL" "$LABEL"; do
    service_loaded "$l"; [ $? = 1 ] || die "не подтверждено, что служба $l выгружена. Проверь: status"
  done
  # Диск мог быть полон, и какие службы выключил запасной барьер, записать было некуда.
  if list=$(net_services) && [ -n "$list" ] && ! printf '%s\n' "$list" | grep '^on' >/dev/null; then
    echo "ВНИМАНИЕ: в macOS выключены все сетевые службы. Включи Wi-Fi: Системные настройки > Сеть"
  fi
  if [ -n "$ALL_USERS" ]; then echo "Защита ВЫКЛЮЧЕНА, откат проверен. Все профили теперь выходят в обычный интернет."
  else echo "Защита ВЫКЛЮЧЕНА, откат проверен. Все профили, включая $GUARD_USER, теперь выходят в обычный интернет."; fi
  return 0 # всё уже проверено: закрытый вывод (| tee) не делает off неудачным
}

# Обе службы работают, и state пишет именно тот процесс, который держит launchd. ALIVE - номера процессов, ALIVE_AT - время state.
# Режим failed не годится: служба работает, но запрет не подтвердился.
guard_alive() {
  local k v pid= w mode=
  ALIVE=; ALIVE_AT=
  service_loaded "$WATCH_LABEL" && [ "$JOB_STATE" = running ] && [ -n "$JOB_PID" ] || return 1
  w=$JOB_PID
  service_loaded "$LABEL" && [ "$JOB_STATE" = running ] && [ -n "$JOB_PID" ] || return 1
  [ -f "$RUN/state" ] || return 1
  while IFS='=' read -r k v; do
    case "$k" in time) ALIVE_AT=$v ;; pid) pid=$v ;; mode) mode=$v ;; esac
  done < "$RUN/state"
  [ "$mode" != failed ] && [ "$pid" = "$JOB_PID" ] && [ -n "$ALIVE_AT" ] && kill -0 "$pid" 2>/dev/null || return 1
  ALIVE="$pid $w"
}
# Успех - два подтверждения с промежутком: те же процессы, и служба за это время обновила state.
# Одного мало: служба, которую ещё выгружает прежний off, несколько секунд выглядит живой.
# Аргументы - номера прежних процессов службы и сторожа, если их попросили перезапуститься: они не считаются.
start_services() {
  local l end first= at= since=
  # Основная служба первой: оборвётся здесь - после перезагрузки не останется один сторож, который закрыл бы сеть без VPN.
  for l in "$LABEL" "$WATCH_LABEL"; do
    run "$LAUNCHCTL" enable "system/$l" || die "служба $l не включена"
    autostart "$l"; [ $? != 1 ] || die "служба $l не включена"
  done
  end=$(( $(now) + START_MAX ))
  while [ "$(now)" -lt "$end" ]; do
    # Сторож первым: он закрывает сеть сразу. Неудачу повторит следующий проход: прежняя выгрузка могла не закончиться.
    service_loaded "$WATCH_LABEL"; if [ $? = 1 ]; then run "$LAUNCHCTL" bootstrap system "$WATCH_PLIST"; fi
    service_loaded "$LABEL"
    if [ $? = 1 ]; then
      # Старый state выдал бы прежнюю службу за новую.
      rm -f "$RUN/state" || die "не удалён $RUN/state"
      run "$LAUNCHCTL" bootstrap system "$PLIST"
    fi
    if ! guard_alive || [ "${ALIVE% *}" = "${1:-}" ] || [ "${ALIVE#* }" = "${2:-}" ]; then first=
    elif [ "$ALIVE" != "$first" ]; then first=$ALIVE; at=$ALIVE_AT; since=$(now)
    elif [ "$ALIVE_AT" != "$at" ] && [ $(( $(now) - since )) -ge "$CONFIRM_GAP" ]; then return 0; fi
    sleep "$WAIT_STEP"
  done
  die "за $START_MAX с нет подтверждения, что обе службы работают. Сеть может быть закрыта. Проверь status и $LOG"
}
# Включить без срока. Снимает и защёлку «pf сломан»: дальше запрет проверяется заново.
on() {
  need_root
  acquire_lock
  rm -f "$TRIAL" "$RUN/latch" || die "не удалён $TRIAL"
  start_services
  echo "Обе службы работают. Проверь: status"
}

# ---------- серверы VPN ----------
# Копия файла у root. Проверяется она, а не исходник: его могли подменить между проверкой и копированием.
take_conf() {
  install -o root -g wheel -m 600 "$1" "$2" || return 1
  load_conf "$2" && return 0
  rm -f "$2"; return 1
}
# Положить проверенную копию $1 в список под её именем.
keep_server() {
  local name
  name=$(server_name "$1") || return 1
  [ -d "$SERVERS" ] || mkdir -m 700 "$SERVERS" || return 1
  install -o root -g wheel -m 600 "$1" "$SERVERS/new" && mv -f "$SERVERS/new" "$SERVERS/$name.conf"
}
# Чтобы к нынешнему серверу можно было вернуться. Файл из списка не трогаем: его могли добавить позже.
keep_current() {
  local name
  name=$(server_name "$CONF") || return 1
  [ -f "$SERVERS/$name.conf" ] || keep_server "$CONF"
}
# Файл без имени сервера при смене страны пропал бы. Даём ему имя XX-N, XX значит «страна неизвестна».
# Меняется только комментарий, поэтому службу перезапускать не нужно.
name_current() {
  local n=1 new="$BASE/wg.conf.new"
  server_name "$CONF" >/dev/null && return 0
  while [ -e "$SERVERS/XX-$n.conf" ]; do n=$((n+1)); done
  rm -f "$new" && ( umask 077; { printf '# XX#%s\n' "$n" && cat "$CONF"; } > "$new" ) && load_conf "$new" && [ "$(server_name "$new")" = "XX-$n" ] &&
    mv -f "$new" "$CONF" && return 0
  rm -f "$new"; return 1
}
# Новый файл $1 может не заработать, а прежний $2 того же сервера больше нигде не лежит. Пишет в $3 его копию с именем ИМЯ-OLD.
# Прежняя копия могла быть единственным рабочим файлом, поэтому она остаётся, а новая получает имя ИМЯ-OLD2 и дальше.
# $4 - имена, которые заняты и без того. 0 - записана, 2 - не нужна, 1 - не вышло.
old_copy() {
  local name used i old=
  [ -f "$2" ] && name=$(server_name "$2") && [ "$(server_name "$1")" = "$name" ] && ! cmp -s "$1" "$2" || return 2
  case "$name" in *-OLD|*-OLD[2-9]) return 2 ;; esac
  # Испорченный файл беречь незачем, а отказ не дал бы заменить его исправным.
  ( LOG_TO_FILE=; load_conf "$2" ) >/dev/null 2>&1 || return 2
  used=" ${4:-} $(server_name "$CONF") "
  for i in '' 2 3 4 5 6 7 8 9; do
    case "$used" in *" $name-OLD$i "*) ;; *)
      if [ ! -f "$SERVERS/$name-OLD$i.conf" ]; then old=${old:-OLD$i}
      elif tail -n +2 "$SERVERS/$name-OLD$i.conf" | cmp -s - "$2"; then return 2; fi ;;
    esac
  done
  [ -n "$old" ] || { log "ОШИБКА: у сервера $name слишком много прежних файлов, удали лишние"; return 1; }
  rm -f "$3" && ( umask 077; { printf '# %s-%s\n' "$(server_title "$2")" "$old" && cat "$2"; } > "$3" ) &&
    load_conf "$3" && [ "$(server_name "$3")" = "$name-$old" ] && return 0
  rm -f "$3"; return 1
}
# Оставить файл, который заменяет $1, в списке. Без $2 это конфиг, с которым VPN работает сейчас.
keep_old() {
  local new="$BASE/server.old" rc
  old_copy "$1" "${2:-$CONF}" "$new"; rc=$?
  [ "$rc" != 2 ] || return 0
  [ "$rc" = 0 ] && keep_server "$new" && echo "Прежний файл остался в списке: $(server_name "$new")" && rm -f "$new" && return 0
  rm -f "$new"; return 1
}
# То же для файла из списка, который сейчас заменит $1. У нынешнего сервера прежний файл - сам конфиг, его сохранит use.
keep_listed() {
  local name
  name=$(server_name "$1") || return 1
  [ "$name" = "$(server_name "$CONF")" ] || keep_old "$1" "$SERVERS/$name.conf"
}
# Замена нескольких файлов списка переживает обрыв. До первой замены в папке restore лежат прежние файлы и перечень имён,
# и любая следующая команда со списком сначала возвращает его. Готовность отмечает переименование папки: оно не бывает половинным.
restore_servers() {
  local dir="$BASE/restore" n
  rm -rf "$dir.new" "$dir.done" || return 1
  [ -d "$dir" ] || return 0
  [ -s "$dir/names" ] || return 1
  while IFS= read -r n; do
    valid_server "$n" || return 1
    if [ -f "$dir/$n.conf" ]; then cp -p "$dir/$n.conf" "$SERVERS/new" && mv -f "$SERVERS/new" "$SERVERS/$n.conf" || return 1
    else rm -f "$SERVERS/$n.conf" || return 1; fi
  done < "$dir/names"
  forget_servers
}
forget_servers() { mv "$BASE/restore" "$BASE/restore.done" && { rm -rf "$BASE/restore.done" || log "ОШИБКА: не удалён $BASE/restore.done"; }; }
ready_servers() {
  # После аварии в incoming могли остаться ключи.
  rm -rf "$BASE/incoming" || die "не удалён $BASE/incoming"
  restore_servers || die "прежний список серверов не восстановлен, его копия в $BASE/restore"
}
# Заменить конфиг проверенной копией $1. Запрет не снимается: служба сама закрывает сеть перед выходом,
# а новая открывает её только после своих проверок.
apply_conf() {
  local loaded old
  service_loaded "$LABEL"; loaded=$?; old=$JOB_PID
  [ "$loaded" != 2 ] || { rm -f "$1"; die "launchd не отвечает, загружена ли служба. Ничего не изменено"; }
  # Прежний файл нужен, пока служба не приняла запрос на перезапуск.
  cp -p "$CONF" "$CONF.prev" && mv -f "$1" "$CONF" || { rm -f "$1" "$CONF.prev"; die "конфиг не заменён"; }
  [ "$loaded" = 0 ] || { rm -f "$CONF.prev"; echo "Защита выключена: новый сервер заработает после on."; return 0; }
  if ! run "$LAUNCHCTL" kill SIGTERM "system/$LABEL"; then
    mv -f "$CONF.prev" "$CONF" || die "конфиг заменён, но служба не перезапущена. Перезагрузи Mac"
    die "служба не перезапущена, прежний конфиг оставлен"
  fi
  rm -f "$CONF.prev"
  start_services "$old"
}
set_conf() {
  need_root
  [ -f "${1:-}" ] || die "укажи файл: set-conf ПУТЬ"
  acquire_lock
  local name new="$BASE/wg.conf.new"
  ready_servers
  take_conf "$1" "$new" || die "конфиг не подошёл, старый оставлен"
  # Конфиг без имени сервера тоже годится, просто в список он не попадёт.
  # Прежний конфиг больше нигде не лежит и тогда, когда для его сервера уже добавлен новый файл.
  if name=$(server_name "$CONF"); then keep_current && keep_old "$new" && keep_old "$SERVERS/$name.conf" || die "прежний конфиг не сохранён, ничего не изменено"; fi
  if server_name "$new" >/dev/null; then keep_listed "$new" && keep_server "$new" || die "сервер не добавлен в список, конфиг не заменён"; fi
  apply_conf "$new"
  echo "Конфиг заменён. Исходный файл $1 содержит ключ: удали его сам."
}
# add-server -: файлы подряд из stdin, так их присылает мост. Каждый начинается со строки [Interface].
# Сначала проверяются все: если хоть один не подошёл, не добавляется ни один.
add_incoming() {
  local dir="$BASE/incoming" back="$BASE/restore" f name names=" " added current rc
  refuse() { rm -rf "$dir"; die "$1"; }
  undo() {
    restore_servers && refuse "не записать $SERVERS, ничего не добавлено"
    refuse "список серверов не записан полностью, прежний вернёт следующая команда со списком"
  }
  CLEAN_DIR=$dir   # уберёт и сигнал: в папке лежат ключи
  rm -rf "$dir" && mkdir -m 700 "$dir" || die "не записать $dir"
  ( umask 077; head -c "$((INCOMING_MAX + 1))" > "$dir/all" ) || refuse "не записать $dir"
  [ -s "$dir/all" ] && [ "$(wc -c < "$dir/all")" -le "$INCOMING_MAX" ] || refuse "файлов нет или они слишком большие, ничего не добавлено"
  ( umask 077; awk -v d="$dir" 'tolower($0) ~ /^[ \t]*\[interface\]/ { if(f) close(f); f=d "/" ++n ".conf" } !n{exit 1} {print > f}' "$dir/all" ) ||
    refuse "это не файлы WireGuard, ничего не добавлено"
  for f in "$dir"/*.conf; do
    take_conf "$f" "$dir/checked" || refuse "файл WireGuard не подошёл, ничего не добавлено"
    name=$(server_name "$dir/checked") || refuse "в файле WireGuard нет имени сервера, ничего не добавлено"
    case "$names" in *" $name "*) refuse "сервер $name прислан дважды, ничего не добавлено" ;; esac
    names="$names$name "
    mkdir -p -m 700 "$dir/new" && mv -f "$dir/checked" "$dir/new/$name.conf" || refuse "не записать $dir"
  done
  name_current || refuse "нынешнему серверу не дать имя, ничего не изменено"
  added=$names; current=$(server_name "$CONF")
  for name in $added; do
    # У нынешнего сервера прежний файл - сам конфиг, его сохранит use.
    [ "$name" != "$current" ] || continue
    old_copy "$dir/new/$name.conf" "$SERVERS/$name.conf" "$dir/checked" "$names"; rc=$?
    [ "$rc" != 2 ] || continue
    [ "$rc" = 0 ] && name=$(server_name "$dir/checked") && mv -f "$dir/checked" "$dir/new/$name.conf" || refuse "прежний файл сервера не сохранён, ничего не добавлено"
    names="$names$name "
  done
  # Всё проверено и записано на диск, осталось переименовать.
  [ -d "$SERVERS" ] || mkdir -m 700 "$SERVERS" || refuse "не записать $SERVERS"
  mkdir -m 700 "$back.new" || refuse "не записать $back.new"
  for name in $names; do
    [ ! -f "$SERVERS/$name.conf" ] || cp -p "$SERVERS/$name.conf" "$back.new/$name.conf" || refuse "не записать $back.new"
    printf '%s\n' "$name" >> "$back.new/names" || refuse "не записать $back.new"
  done
  mv "$back.new" "$back" || refuse "не записать $back"
  for name in $names; do mv -f "$dir/new/$name.conf" "$SERVERS/$name.conf" || undo; done
  forget_servers || undo
  rm -rf "$dir" || die "не удалён $dir"
  for name in $added; do echo "Добавлен сервер $name"; done
  for name in ${names#"$added"}; do echo "Прежний файл остался в списке: $name"; done
}
add_servers() {
  need_root
  [ $# -gt 0 ] || die "укажи файлы: add-server ФАЙЛ..."
  acquire_lock
  ready_servers
  if [ "$*" = - ]; then add_incoming; return; fi
  local f name new="$BASE/server.new" rc=0
  for f; do
    if ! [ -f "$f" ] || ! take_conf "$f" "$new"; then echo "ОШИБКА: не добавлен $f: нет файла или это не конфиг WireGuard" >&2; rc=1; continue; fi
    if ! name=$(server_name "$new"); then echo "ОШИБКА: не добавлен $f: нет строки с именем сервера вида «# NL#12»" >&2; rc=1; continue; fi
    if ! name_current || ! keep_listed "$new" || ! keep_server "$new"; then echo "ОШИБКА: не добавлен $f: не записать в $SERVERS" >&2; rc=1; continue; fi
    echo "Добавлен сервер $name"
    if [ "$name" = "$(server_name "$CONF")" ] && ! cmp -s "$new" "$CONF"; then echo "Он сейчас и выбран, прежний файл действует до команды: use $name"; fi
  done
  rm -f "$new" || rc=1
  [ "$rc" != 0 ] || echo "Исходные файлы содержат ключи: удали их сам."
  return "$rc"
}
use_server() {
  need_root
  valid_server "${1:-}" || die "укажи сервер из списка в status: use ИМЯ"
  acquire_lock
  local new="$BASE/wg.conf.new"
  ready_servers
  [ -f "$SERVERS/$1.conf" ] || die "сервера $1 нет в списке, ничего не изменено"
  name_current || die "нынешнему серверу не дать имя, ничего не изменено"
  take_conf "$SERVERS/$1.conf" "$new" && [ "$(server_name "$new")" = "$1" ] || { rm -f "$new"; die "файл сервера $1 испорчен, ничего не изменено"; }
  keep_current && keep_old "$SERVERS/$(server_name "$CONF").conf" || { rm -f "$new"; die "прежний конфиг не сохранён, ничего не изменено"; }
  apply_conf "$new"
  echo "Выбран сервер $1"
}
remove_server() {
  need_root
  valid_server "${1:-}" || die "укажи сервер из списка в status: remove-server ИМЯ"
  acquire_lock
  ready_servers
  [ -f "$SERVERS/$1.conf" ] || die "сервера $1 нет в списке"
  [ "$(server_name "$CONF")" != "$1" ] || die "сервер $1 сейчас выбран, сначала выбери другой"
  rm -f "$SERVERS/$1.conf" || die "сервер $1 не удалён"
  echo "Удалён сервер $1"
}

# ---------- выбор профилей ----------
write_settings() {
  printf 'GUARD_USER=%s\nOPEN_USER=%s\n' "$GUARD_USER" "$OPEN_USER" || return 1
  [ -z "$ALL_USERS" ] || printf 'ALL_USERS=1\n'
}

# Прежняя команда только предупреждает о быстром переключении.
second_user() {
  case "${1:-}" in
    '') die "укажи профиль: second-user ИМЯ. Убрать второй профиль: second-user --none" ;;
    --none) apply_profiles one ;;
    *) apply_profiles second "$1" legacy ;;
  esac
}

profiles() {
  case "$#:${1:-}" in
    1:one|1:all) apply_profiles "$1" ;;
    2:second) valid_user "$2" && [ "${#2}" -le 32 ] || die "неверное имя второго профиля, нужно до 32 знаков"
      apply_profiles second "$2" ;;
    *) die "укажи вариант: profiles one, profiles second ИМЯ или profiles all" ;;
  esac
}

apply_profiles() {
  local loaded old legacy=${3:-}
  need_root
  acquire_lock
  read_settings "$SETTINGS" || die "настройки не прочитаны"
  OPEN_USER=${2:-}; ALL_USERS=
  [ "$1" != all ] || ALL_USERS=1
  check_users || die "профиль не подошёл, ничего не изменено"
  service_loaded "$LABEL"; loaded=$?; old=$JOB_PID
  [ "$loaded" != 2 ] || die "launchd не отвечает, загружена ли служба. Ничего не изменено"
  service_loaded "$WATCH_LABEL"
  [ "$?" = "$loaded" ] || die "не удалось проверить обе службы, сначала выполни on или off"
  if [ -n "$ALL_USERS" ]; then
    # Посредник приложения принадлежит одному профилю. Настройка macOS действовала бы и во всех остальных.
    proxy_off || die "прокси убран не полностью, см. сообщения выше. Повтори proxy-off"
    case "$(proxy_state)" in
      off|other) ;;
      *) die "не подтверждено отключение прокси приложения, проверь настройки сети" ;;
    esac
  fi
  # Пока файл .new на месте, служба не откроет сеть прежнему второму профилю, даже если defaults уже сработал.
  # При обрыве или неоднозначном ответе оставляем его до повтора команды.
  write_settings > "$SETTINGS.new" && same_settings "$SETTINGS.new" || die "настройка профилей не завершена, повтори profiles"
  if [ "$1" = second ] && [ -z "$legacy" ] && ! fus_off; then
    # Действующие сеансы могут помнить прежнее значение вплоть до перезагрузки.
    # Подсказка в /var/run переживёт обрыв команды и повтор при уже записанном нуле.
    prepare_run
    : > "$RUN/fus-restart" || die "настройка профилей не завершена, повтори profiles"
    run "$DEFAULTS" write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool false && fus_off ||
      die "не подтверждено отключение быстрого переключения. Повтори profiles и перезагрузи Mac"
  fi
  mv -f "$SETTINGS.new" "$SETTINGS" || die "настройка профилей не завершена, повтори profiles"
  if [ "$loaded" = 0 ]; then
    run "$LAUNCHCTL" kill SIGTERM "system/$LABEL" || die "настройки записаны, но служба не перезапущена. Перезагрузи Mac"
    ( start_services "$old" ) || exit 1
  fi
  if [ -n "$ALL_USERS" ]; then
    echo "Во всех обычных профилях интернет только через VPN. Прокси приложения недоступен."
  elif [ -n "$OPEN_USER" ]; then
    echo "Второй профиль: $OPEN_USER. У него будет обычный интернет, когда $GUARD_USER выйдет полностью."
    if [ -n "$legacy" ]; then
      fus_off || echo "ВНИМАНИЕ: включено быстрое переключение пользователей. Пока оно включено, у $OPEN_USER сети не будет."
    elif [ -e "$RUN/fus-restart" ]; then echo "Быстрое переключение выключено. Перезагрузи Mac, чтобы применить это во всех сеансах."
    else echo "Быстрое переключение уже выключено. Повторная перезагрузка не нужна."; fi
  else echo "Второй профиль убран: интернет есть только у $GUARD_USER, через VPN."; fi
  [ "$loaded" = 0 ] || echo "Защита выключена. Настройка заработает после on."
}

# Работает ли сейчас VPN, по словам службы.
in_tunnel() {
  service_loaded "$LABEL" && [ "$(awk -F= '$1=="mode"{print $2}' "$RUN/state" 2>/dev/null)" = tunnel ] &&
    settings_applied
}
proxy_command() {
  need_root
  acquire_lock
  if [ "$1" = off ]; then
    proxy_off any || die "прокси убран не полностью, см. сообщения выше. Повтори proxy-off"
    echo "Прокси выключен"; return 0
  fi
  load_settings "$SETTINGS" && settings_current || die "настройка профилей не завершена, повтори profiles"
  [ -z "$ALL_USERS" ] || die "прокси приложения недоступен, когда все профили используют VPN"
  in_tunnel || die "прокси включается только поверх работающего VPN. Ничего не изменено"
  case "$(proxy_state)" in
    on|off) ;;
    other) die "в настройках сети уже стоит другой прокси, сначала выключи его. Ничего не изменено" ;;
    *) die "не прочитать нынешние настройки прокси, ничего не изменено" ;;
  esac
  if ! proxy_on; then
    local why=$WHY
    proxy_off || die "прокси не включён: $why. Настройка убрана не полностью, повтори proxy-off"
    die "прокси не включён: $why. Настройка возвращена"
  fi
  # Профиль мог смениться, пока менялась настройка. Служба тоже уберёт её, но не сразу скажет об этом.
  in_tunnel || { proxy_off; die "VPN отключился, прокси убран"; }
  echo "Прокси включён"
}

usage() {
  cat <<'U'
vpn-guard.sh status          состояние, остатки процессов mac (sudo)
vpn-guard.sh test            проверка без изменений (sudo)
vpn-guard.sh off | on        снять защиту с откатом сети | включить без срока (sudo)
vpn-guard.sh add-server ФАЙЛ...  добавить файлы WireGuard в список серверов (sudo)
vpn-guard.sh use ИМЯ         выбрать сервер из списка, защита не снимается (sudo)
vpn-guard.sh remove-server ИМЯ   убрать сервер из списка (sudo)
vpn-guard.sh set-conf ФАЙЛ   заменить конфиг WireGuard (sudo)
vpn-guard.sh profiles one | second ИМЯ | all  выбрать профили для VPN и обычного интернета (sudo)
vpn-guard.sh second-user ИМЯ | --none  дать второму профилю обычный интернет | убрать второй профиль (sudo)
vpn-guard.sh proxy-on | proxy-off  направить программы в прокси приложения VPNALL | вернуть как было (sudo)
U
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in status|test|off|on|set-conf|add-server|use|remove-server|second-user|profiles|proxy-on|proxy-off) CMD=".$1.$$"; trap 'rm -f "$RUN/pf$CMD.err" "$TIMEOUT_FILE" "$TEST_FILE"; [ -z "$CLEAN_DIR" ] || rm -rf "$CLEAN_DIR"' EXIT ;; esac
  case "${1:-}" in
    daemon) need_root; daemon ;;
    watchdog) need_root; watchdog ;;
    status) status ;;
    test) selftest ;;
    off) off ;;
    on) on ;;
    set-conf) set_conf "${2:-}" ;;
    add-server) shift; add_servers "$@" ;;
    use) use_server "${2:-}" ;;
    remove-server) remove_server "${2:-}" ;;
    profiles) shift; profiles "$@" ;;
    second-user) second_user "${2:-}" ;;
    proxy-on|proxy-off) proxy_command "${1#proxy-}" ;;
    *) usage; exit 2 ;;
  esac
fi
