#!/bin/bash
# vpn-guard: сеть Mac закрыта, пока не доказано, что её можно открыть.
#   на экране GUARD_USER -> только через WireGuard
#   на экране OPEN_USER, ни одного процесса GUARD_USER нет, быстрое переключение выключено -> обычный интернет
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
LOCKF=/usr/bin/lockf
DNS_KEY=State:/Network/Service/local.vpn-guard/DNS

GUARD_USER=; OPEN_USER=; GUARD_UID=
EP_IP=; EP_PORT=; TUN_ADDR=; TUN_DNS=; TUN_MTU=
CMD=    # у команд status, off и других свой файл ошибок pf: общий со службой стирался бы посреди проверки
ROLE=   # пусто у основной службы, .watch у сторожа: у каждого свои рабочие файлы
DEADLINE=           # только status и test задают локальный срок в секундах Bash
TIMEOUT_FILE=       # файл с названиями проверок, прерванных пределом времени
TEST_FILE=          # такой же файл test: пока внутри идёт status, TIMEOUT_FILE занят
STATUS_CHECK=       # название проверки для сообщения fail-closed
MODE=; LOADED=; FLUSH=; PHYS=; GW=; NEXT_TRY=0; FAILS=0; LAST_LOG=; WHY=
WANT=; SESSION=; LEFT=; RECHECK=1; CHECKED_AT=0; ROUTER_OK=; DEAD_SINCE=; MAIN_PID=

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

load_settings() {
  local k v
  GUARD_USER=; OPEN_USER=
  [ -r "$1" ] || { log "ОШИБКА: нет файла настроек $1"; return 1; }
  while IFS='=' read -r k v; do
    case "$k" in
      GUARD_USER) GUARD_USER=$v ;;
      OPEN_USER) OPEN_USER=$v ;;
      ''|\#*) ;;
      *) log "ОШИБКА: неизвестная настройка $k"; return 1 ;;
    esac
  done < "$1"
  check_users
}
check_users() {
  valid_user "$GUARD_USER" && valid_user "$OPEN_USER" && [ "$GUARD_USER" != "$OPEN_USER" ] ||
    { log "ОШИБКА: неверные имена профилей"; return 1; }
  GUARD_UID=$(T "$TMO" "$ID" -u "$GUARD_USER" 2>&1) || { log "ОШИБКА: нет пользователя $GUARD_USER"; GUARD_UID=; return 1; }
  T "$TMO" "$ID" -u "$OPEN_USER" >/dev/null 2>&1 || { log "ОШИБКА: нет пользователя $OPEN_USER"; return 1; }
  [ "$GUARD_UID" -ge 500 ] || { log "ОШИБКА: $GUARD_USER - системный пользователь"; return 1; }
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
    function iskey(s) { return length(s)==44 && s ~ /^[A-Za-z0-9+\/]+=$/ }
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
  done <<X
$out
X
}

# Файл и все папки над ним должны принадлежать root и не меняться другими.
# Имя сервера из комментария Proton: «# US-MA#301» -> US-MA-301. Его показывает приложение и присылает мост,
# поэтому допустимы только код страны, заглавные латинские буквы, цифры и дефис.
valid_server() { [ "${#1}" -le 32 ] && [[ $1 =~ ^[A-Z][A-Z](-[A-Z0-9]+)+$ ]]; }
server_name() {
  local name
  name=$(awk '{ sub(/\r$/, "") } /^[ \t]*#[ \t]*[A-Z][A-Z](-[A-Z0-9]+)*#[0-9]+(-[A-Z0-9]+)*[ \t]*$/ { gsub(/^[ \t]*#[ \t]*|[ \t]+$/, ""); sub(/#/, "-"); print; exit }' "$1" 2>/dev/null) &&
    valid_server "$name" && printf '%s\n' "$name"
}
server_list() {
  local f name
  for f in "$SERVERS"/*.conf; do
    name=${f##*/}; name=${name%.conf}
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

# Быстрое переключение запустило бы mac при открытой сети. Нет значения - считаем включённым.
fus_off() {
  [ "$(T "$TMO" "$DEFAULTS" read /Library/Preferences/.GlobalPreferences MultipleSessionEnabled 2>/dev/null)" = 0 ]
}

# "pid имя" всех процессов, у которых реальный или действующий владелец - GUARD_USER.
# Имя выбирает сама программа: управляющие символы в нём подделали бы строку status или команду терминалу root.
guard_procs() {
  local list
  list=$(T "$TMO" "$PS" -axo ruid=,uid=,pid=,comm=) && [ -n "$list" ] || return 1
  printf '%s\n' "$list" | awk -v u="$GUARD_UID" '$1==u || $2==u {
    p=$3; sub(/^ *[0-9-]+ +[0-9-]+ +[0-9]+ +/,""); n=split($0,a,"/"); gsub(/[^ -~]+/,"?",a[n]); print p, a[n] }'
}

# SESSION: present | absent | unknown. absent - только когда все проверки это подтвердили.
session_state() {
  local out list
  SESSION=unknown; LEFT=
  [ -n "$GUARD_UID" ] || return 0
  list=$(guard_procs) || return 0
  if [ -n "$list" ]; then
    SESSION=present
    LEFT=$(printf '%s\n' "$list" | awk '{p=$1; sub(/^[0-9]+ /,""); if(NR<=5) s=s (NR>1?", ":"") $0 " (" p ")"} END{print s (NR>5?" и ещё " (NR-5):"")}')
    return 0
  fi
  out=$(T "$TMO" "$LAUNCHCTL" print "gui/$GUARD_UID" 2>&1) && { SESSION=present; LEFT="графический сеанс"; return 0; }
  case "$out" in *'Could not find domain'*) ;; *) return 0 ;; esac
  list=$(T "$TMO" "$WHO") || return 0
  printf '%s\n' "$list" | awk -v u="$GUARD_USER" '$1==u{f=1} END{exit !f}' && { SESSION=present; LEFT="вход в списке who"; return 0; }
  SESSION=absent
}

# WANT: tunnel | open | closed; для closed причина в WHY.
decide() {
  local c
  WANT=closed
  [ -n "$GUARD_UID" ] || { WHY="настройки не прочитаны"; return 0; }
  c=$(console_user) || { WHY="не определить, кто на экране"; return 0; }
  if [ "$c" = "$GUARD_USER" ]; then WANT=tunnel; return 0; fi
  [ "$c" = "$OPEN_USER" ] || { WHY="на экране не $GUARD_USER и не $OPEN_USER"; return 0; }
  fus_off || { WHY="включено быстрое переключение пользователей"; return 0; }
  session_state
  case "$SESSION" in
    absent) WANT=open ;;
    present) WHY="$GUARD_USER ещё работает: $LEFT" ;;
    *) WHY="не проверить, вышел ли $GUARD_USER" ;;
  esac
}

# ---------- прокси поверх VPN ----------
# На прокси входит посредник внутри приложения VPNALL, а здесь только системная настройка, которая ведёт к нему программы.
# Адреса и пароля прокси vpn-guard не знает. Правила pf прежние: что бы ни стояло в настройке, мимо VPN выхода нет.
# on - программы идут к посреднику, off - прокси нет, other - настройка чужая. Код 1 - не узнать.
proxy_state() {
  T "$TMO" "$SCUTIL" --proxy </dev/null 2>/dev/null | awk -v port="$PROXY_PORT" '
    /^<dictionary>/{ok=1} /^  [A-Za-z]+ : /{v[$1]=$3}
    function ours(k) { return v[k "Enable"]=="1" && v[k "Proxy"]=="127.0.0.1" && v[k "Port"]==port }
    END{ if(!ok) exit 1
      pac=(v["ProxyAutoConfigEnable"]=="1" || v["ProxyAutoDiscoveryEnable"]=="1")
      if(ours("HTTP") && ours("HTTPS") && !pac) print "on"
      else if(pac || v["HTTPEnable"]=="1" || v["HTTPSEnable"]=="1" || v["SOCKSEnable"]=="1") print "other"
      else print "off" }'
}
# proxy_ours ВИД СЛУЖБА: 0 - стоит наш посредник, 1 - нет, 2 - не узнать.
proxy_ours() {
  T "$NET_TMO" "$NETSETUP" "-get$1" "$2" </dev/null 2>/dev/null | awk -v port="$PROXY_PORT" '
    $1=="Enabled:"{e=$2} $1=="Server:"{s=$2} $1=="Port:"{p=$2}
    END{ if(e!="Yes" && e!="No") exit 2; exit !(e=="Yes" && s=="127.0.0.1" && p==port) }'
}
# Убирает только нашу настройку, чужую не трогает. Первая же неудача прерывает: повторит следующий вызов.
proxy_off() {
  local list st name kind
  [ -f "$PROXYFILE" ] || return 0
  list=$(net_services) || { log "ОШИБКА: прокси не убран, networksetup не отдал список служб"; return 1; }
  while IFS=$'\t' read -r st name; do
    for kind in webproxy securewebproxy; do
      proxy_ours "$kind" "$name"
      case $? in
        0) run_for "$NET_TMO" "$NETSETUP" "-set${kind}state" "$name" off || return 1
          proxy_ours "$kind" "$name"; [ $? = 1 ] || { log "ОШИБКА: прокси не убран у службы '$name'"; return 1; } ;;
        1) ;;
        *) log "ОШИБКА: не прочитать прокси службы '$name'"; return 1 ;;
      esac
    done
  done <<X
$list
X
  rm -f "$PROXYFILE"
}
proxy_on() {
  local list st name kind n=0
  list=$(net_services) || { WHY="networksetup не отдал список служб"; return 1; }
  # Сначала метка, потом настройка: иначе после обрыва некому было бы её убрать.
  : > "$PROXYFILE" || { WHY="не записать $PROXYFILE"; return 1; }
  WHY="настройка сети не принята"
  while IFS=$'\t' read -r st name; do
    [ "$st" = on ] || continue
    for kind in webproxy securewebproxy; do
      run_for "$NET_TMO" "$NETSETUP" "-set$kind" "$name" 127.0.0.1 "$PROXY_PORT" || return 1
    done
  done <<X
$list
X
  # macOS применяет настройку не мгновенно.
  while [ "$n" -lt 20 ]; do [ "$(proxy_state)" != on ] || return 0; n=$((n+1)); sleep 0.25; done
  WHY="macOS не применила прокси"; return 1
}

# ---------- запасной барьер без pf ----------
# "on|off<TAB>имя" служб с настоящим устройством. Профили VPN без устройства не трогаем: сами они в сеть не выходят.
net_services() {
  T "$NET_TMO" "$NETSETUP" -listnetworkserviceorder </dev/null | awk '
    /^\([0-9*]+\) /{st=($1=="(*)")?"off":"on"; name=$0; sub(/^\([0-9*]+\) /,"",name); next}
    /^\(Hardware Port: /{ n=1; if(name!="" && $0 !~ /Device: *\)$/) print st "\t" name; name="" }
    END{exit !n}'
}
# Выключенная служба остаётся выключенной после перезагрузки: это и есть закрытое состояние на диске.
net_off() {
  local list i st name rc=0
  # Интерфейсы первыми: это быстро. macOS может поднять их снова, поэтому выключаем и службы.
  if list=$(T "$TMO" "$IFCONFIG" -lu); then
    for i in $list; do
      case "$i" in lo*|gif*|stf*|utun*|ipsec*|anpi*) continue ;; esac
      grep -Fxq "$i" "$RUN/if-down" 2>/dev/null || echo "$i" >> "$RUN/if-down" || rc=1
      run "$IFCONFIG" "$i" down || rc=1
    done
  else log "ОШИБКА: ifconfig не отдал список интерфейсов"; rc=1; fi
  list=$(net_services) || { log "ОШИБКА: networksetup не отдал список служб"; return 1; }
  while IFS=$'\t' read -r st name; do
    [ "$st" = on ] || continue
    # Сначала запись, потом выключение: иначе после сбоя не узнать, что включать обратно.
    grep -Fxq -- "$name" "$NETFILE" 2>/dev/null || printf '%s\n' "$name" >> "$NETFILE" || rc=1
    run_for "$NET_TMO" "$NETSETUP" -setnetworkserviceenabled "$name" off || rc=1
  done <<X
$list
X
  list=$(net_services) && ! printf '%s\n' "$list" | grep '^on' >/dev/null || { log "КРИТИЧНО: сетевые службы не выключились"; rc=1; }
  return "$rc"
}
# Возвращает только то, что выключили мы.
net_on() {
  local list i name rc=0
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

# Загружает правила одной транзакцией, если они другие или кем-то изменены.
ensure_rules() {
  local text changed=1
  text=$(render_rules "$@")
  if [ "$text" = "$LOADED" ]; then
    if rules_intact; then changed=0; else log "Правила изменены или сброшены: восстанавливаю"; fi
  fi
  if [ "$changed" = 1 ]; then
    LOADED=; RECHECK=1; ROUTER_OK=; WHY="правила pf не загрузились"
    printf '%s\n' "$text" > "$RUN/rules$ROLE.conf" || return 1
    run "$PFCTL" -a "$ANCHOR" -nf "$RUN/rules$ROLE.conf" || return 1
    run "$PFCTL" -a "$ANCHOR" -f "$RUN/rules$ROLE.conf" || return 1
    pf_rules > "$RUN/rules$ROLE.snapshot" && [ -s "$RUN/rules$ROLE.snapshot" ] || { WHY="правила не появились в pf"; return 1; }
    LOADED=$text; FLUSH=1
  fi
  ensure_pf || return 1
  # Старые разрешённые соединения не должны пережить смену режима.
  # FLUSH сбрасывается только после успеха, чтобы неудачу повторил следующий проход.
  if [ -n "$FLUSH" ]; then run "$PFCTL" -F states || { WHY="старые соединения не сброшены"; return 1; }; FLUSH=; fi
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
  local b a
  b=$(rule_packets "$2") || { WHY="pfctl не отдал счётчики правил"; return 3; }
  if T "$TMO" "$PING" -c 1 -t 1 "$1" >/dev/null 2>&1; then WHY="пробный пакет к $1 прошёл сквозь запрет"; return 1; fi
  a=$(rule_packets "$2") || { WHY="pfctl не отдал счётчики правил"; return 3; }
  case "$a$b" in *[!0-9]*) WHY="непонятные счётчики pf"; return 3 ;; esac
  [ "$a" -gt "$b" ] || { WHY="pf не заметил пробный пакет к $1: правила загружены, но не действуют"; return 2; }
}
# Пакет внутрь Mac проверяет, что pf жив. Пакет к своему роутеру - что закрыт настоящий выход; дальше роутера он не идёт.
# Если роутер ответил сквозь запрет, pf сломан до перезагрузки: ставим защёлку, чтобы не пробовать снова и снова.
pf_works() {
  local t gw i rc
  t=$(now)
  [ -z "$RECHECK" ] && [ "$t" -ge "$CHECKED_AT" ] && [ $((t - CHECKED_AT)) -lt "$CHECK_EVERY" ] && return 0
  probe "$CANARY" first || return 1
  CHECKED_AT=$t; RECHECK=
  case "$LOADED" in *'block return out quick all')
    ROUTER_OK=
    gw=$(router) || { WHY="scutil не ответил"; RECHECK=1; return 1; }
    if [ -z "$gw" ]; then
      CHECKED_AT=$((t - CHECK_EVERY + 5)); WHY="нет сети"   # появится сеть - проверим через 5 с
    else
      for i in 1 2 3; do probe "$gw" last; rc=$?; [ "$rc" = 2 ] || break; done
      if [ "$rc" != 0 ]; then
        RECHECK=1
        [ "$rc" = 3 ] || printf '%s\n' "$WHY" > "$RUN/latch"
        return 1
      fi
      ROUTER_OK=1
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
}
route_get() { T "$TMO" "$ROUTE" -n get -inet "$1" 2>/dev/null | awk -v k="$2:" '$1==k{print $2}'; }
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
  local tun d p
  tun=$(tun_name) || { WHY="нет туннеля"; return 1; }
  p=$(wg_pids) && [ -n "$p" ] || { WHY="процесс wireguard-go не работает"; return 1; }
  T "$TMO" "$IFCONFIG" "$tun" 2>&1 | awk -v a="$TUN_ADDR" '$1=="inet" && $2==a{f=1} END{exit !f}' || { WHY="у $tun нет адреса $TUN_ADDR"; return 1; }
  # Только справка из таблицы маршрутов, пакеты на эти адреса не идут.
  for d in 1.1.1.1 198.51.100.1 $TUN_DNS; do
    [ "$(route_get "$d" interface)" = "$tun" ] || { WHY="маршрут $d не через $tun"; return 1; }
  done
  [ "$(route_get "$EP_IP" interface)" = "$PHYS" ] && [ "$(route_get "$EP_IP" gateway)" = "$GW" ] || { WHY="маршрут к серверу VPN не через $PHYS"; return 1; }
  for d in $TUN_DNS; do
    sc_get "$DNS_KEY" | grep -F " $d" >/dev/null || { WHY="DNS туннеля не настроен"; return 1; }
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
  local pids pid i ep rc=0
  pids=$(wg_pids) || { log "ОШИБКА: не проверить, работает ли wireguard-go"; return 1; }
  only_numbers "$pids" || { log "ОШИБКА: непонятный список процессов wireguard-go"; return 1; }
  if [ -n "$pids" ]; then
    for pid in $pids; do run kill -TERM "$pid" || rc=1; done
    for i in 1 2 3 4 5 6 7 8 9 10; do pids=$(wg_pids) && [ -z "$pids" ] && break; sleep 0.3; done
    only_numbers "$pids" || { log "ОШИБКА: непонятный список процессов wireguard-go"; return 1; }
    if [ -n "$pids" ]; then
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
  local tun i out why
  WHY="туннель не создан"
  tunnel_down || return 1
  WG_TUN_NAME_FILE="$RUN/tun.name" LOG_LEVEL=error "$WGGO" -f utun >> "$RUN/wg.log" 2>&1 &
  disown
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$RUN/tun.name" ] && break; sleep 0.5; done
  tun=$(tun_name) || { WHY="wireguard-go не создал utun"; return 1; }
  # Ключ идёт через канал: не попадает ни в аргументы, ни во временный файл.
  # Повтор нужен, потому что имя utun появляется чуть раньше управляющего сокета.
  for i in 1 2 3 4; do
    out=$(parse_conf "$CONF" setconf | T "$TMO" "$WG" setconf "$tun" /dev/stdin 2>&1) && break
    [ "$i" -lt 4 ] || { WHY="wg setconf не принял конфиг"; log "ОШИБКА: $WHY: $out"; return 1; }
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
set_mode() {
  [ "$MODE" = "$1" ] || log "Режим: $1. $2"
  MODE=$1
  printf 'mode=%s\ntime=%s\npid=%s\ndetail=%s\n' "$1" "$(now)" "$$" "$2" > "$RUN/state.new" && mv -f "$RUN/state.new" "$RUN/state" ||
    log "ОШИБКА: не записать состояние"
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
    if [ -f "$NETFILE" ] || [ -f "$RUN/if-down" ]; then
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

tick() {
  local oldp oldg why size
  decide
  # Конец пробы не снимает защиту: он закрывает сеть профилю mac, пока владелец не выберет on или off.
  if [ "$WANT" = tunnel ] && trial_expired; then WANT=closed; WHY="пробный срок вышел: on - оставить защиту, off - снять"; fi
  case "$WANT" in
    open)
      if [ "$MODE" != open ]; then
        go_closed "переход к $OPEN_USER" || return 1
        tunnel_down || { log "ОШИБКА: туннель не убран, сеть остаётся закрытой"; return 1; }
        proven || { why=$WHY; go_closed "жду проверки запрета: $why"; return 1; }
        # Сеанс мог появиться, пока убирался туннель.
        decide
        [ "$WANT" = open ] || return 0
      fi
      # Режим записан раньше правил: если служба зависнет между ними, сторож закроет сеть быстро.
      set_mode open "обычный интернет для $OPEN_USER"
      if ! ensure_rules open || ! pf_works; then why=$WHY; go_closed "открытый режим не подтверждён: $why"; return 1; fi
      FAILS=0; NEXT_TRY=0
      # Посредник живёт в профиле с VPN: здесь он только оставил бы программы без сети.
      proxy_off ;;
    tunnel)
      if [ -z "$EP_IP" ]; then go_closed "конфиг WireGuard не годится"; return; fi
      if [ "$MODE" = tunnel ]; then
        oldp=$PHYS; oldg=$GW
        if ! detect_phys; then tunnel_failed "$WHY"; return 1; fi
        if [ "$PHYS/$GW" != "$oldp/$oldg" ]; then FAILS=0; tunnel_failed "сеть сменилась"; NEXT_TRY=0; return 1; fi
        if ! tunnel_ok; then tunnel_failed "$WHY"; return 1; fi
        # Туннель может работать неделями: файл сообщений не должен расти без конца.
        if [ -s "$RUN/wg.log" ] && size=$(T "$TMO" "$STAT" -f %z "$RUN/wg.log") && [ "$size" -ge "$LOG_MAX" ]; then wg_log; fi
        ensure_rules tunnel "$PHYS" "$(tun_name)" && pf_works || { tunnel_failed "$WHY"; return 1; }
        set_mode tunnel "VPN через $(tun_name)"
        return 0
      fi
      if [ "$(now)" -lt "$NEXT_TRY" ]; then go_closed "жду повтора VPN"; return; fi
      go_closed "поднимаю VPN" || return 1
      detect_phys || { tunnel_failed "$WHY"; return 1; }
      proven || { tunnel_failed "$WHY"; return 1; }
      ensure_rules connect "$PHYS" || { tunnel_failed "$WHY"; return 1; }
      tunnel_up || { tunnel_failed "$WHY"; return 1; }
      decide
      [ "$WANT" = tunnel ] || { go_closed "профиль сменился"; return 0; }
      ensure_rules tunnel "$PHYS" "$(tun_name)" && pf_works || { tunnel_failed "$WHY"; return 1; }
      FAILS=0; NEXT_TRY=0
      set_mode tunnel "VPN через $(tun_name)" ;;
    *)
      go_closed "$WHY" || return 1
      tunnel_down
      FAILS=0; NEXT_TRY=0 ;;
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
  [ "$mode" = open ] && max=$OPEN_MAX
  age=$(( $(now) - at ))
  [ "$age" -ge -5 ] && [ "$age" -le "$max" ]
}
watch_once() {
  local dead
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

# Полный откат сети. Туннель убирается, пока правила ещё закрывают сеть.
cleanup_all() {
  local rc=0 left token
  tunnel_down || { log "ОШИБКА: туннель не убран, запрет НЕ снят"; return 1; }
  # Нет файлов rules - значит, с момента загрузки Mac правила не ставились.
  if [ -f "$RUN/rules.conf" ] || [ -f "$RUN/rules.watch.conf" ]; then
    run "$PFCTL" -a "$ANCHOR" -F rules || rc=1
  fi
  # У пустого якоря pfctl может ответить, что его нет: это и нужно.
  if ! left=$(pf_rules) && ! grep -Eqi 'does not exist|Invalid argument' "$RUN/pf$ROLE$CMD.err"; then
    log "ОШИБКА: не проверить, сняты ли правила: $(cat "$RUN/pf$ROLE$CMD.err")"; rc=1
  fi
  [ -z "$left" ] || { log "ОШИБКА: правила остались в pf"; rc=1; }
  if [ -s "$RUN/pf.token" ]; then
    token=$(cat "$RUN/pf.token")
    # pf могли выключить без нас, тогда освобождать нечего.
    if pf_enabled; then run "$PFCTL" -X "$token" || rc=1; fi
    rm -f "$RUN/pf.token" || rc=1
  fi
  rm -f "$RUN"/rules*.conf "$RUN"/rules*.snapshot "$RUN"/verified* "$RUN/latch" "$RUN/state" "$RUN/wg.log" || rc=1
  net_on || { log "ОШИБКА: включи службы сам: Системные настройки > Сеть, список в $NETFILE"; rc=1; }
  proxy_off || { log "ОШИБКА: убери прокси сам: Системные настройки > Сеть > Подробнее > Прокси"; rc=1; }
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

# Права уже проверены в status или selftest. Повторный id после истечения срока
# прервал бы test до вывода накопленных причин.
status_report() {
  local rc=0 age mode l now_on others STATUS_CHECK= limit=$((SECONDS + STATUS_MAX))
  [ "$DEADLINE" -ge "$limit" ] || limit=$DEADLINE
  local DEADLINE=$limit
  [ -x "$TIMEOUT" ] || { echo "ПЛОХО: нет $TIMEOUT, общий срок status не обеспечен"; rc=1; }
  begin_checks status || rc=1
  for l in "$LABEL" "$WATCH_LABEL"; do
    STATUS_CHECK="служба $l"
    service_loaded "$l"; age=$?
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
  load_settings "$SETTINGS" && load_conf "$CONF" || rc=1
  now_on=$(server_name "$CONF") && echo "Сервер VPN: $now_on"
  others=$(server_list | grep -vxF -- "${now_on:--}" | tr '\n' ' ') && echo "Можно выбрать: ${others% }"
  STATUS_CHECK="прокси"
  case "$(proxy_state)" in
    on) echo "Прокси: включён" ;;
    off) echo "Прокси: выключен" ;;
    other) echo "Прокси: в macOS стоит другой" ;;
    *) echo "Прокси: не проверить" ;;
  esac
  STATUS_CHECK="остатки процессов $GUARD_USER"
  session_state
  STATUS_CHECK="текущий пользователь"
  echo "На экране: $(console_user)"
  case "$SESSION" in
    absent) echo "${GUARD_USER:-?}: вышел полностью" ;;
    present) echo "${GUARD_USER:-?}: ещё работает - $LEFT" ;;
    *) echo "${GUARD_USER:-?}: не проверить, вышел ли" ;;
  esac
  STATUS_CHECK="быстрое переключение"
  if fus_off; then echo "Быстрое переключение: выключено"; else echo "ВНИМАНИЕ: быстрое переключение включено, у $OPEN_USER сети не будет"; fi
  if [ -f "$RUN/state" ]; then
    mode=$(awk -F= '$1=="mode"{print $2}' "$RUN/state")
    age=$(( $(now) - $(awk -F= '$1=="time"{print $2}' "$RUN/state") ))
    echo "Режим: $mode ($(sed -n 's/^detail=//p' "$RUN/state")), обновлён $age с назад"
    [ "$age" -le "$OTHER_MAX" ] || { echo "ПЛОХО: служба давно не отвечала"; rc=1; }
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
  else echo "ПЛОХО: режим неизвестен, основная служба не работает"; rc=1; fi
  if [ -f "$NETFILE" ]; then echo "Запасной барьер: выключены сетевые службы: $(tr '\n' ';' < "$NETFILE")"; fi
  if [ -f "$TRIAL" ]; then
    if trial_expired; then echo "Пробный срок вышел: у $GUARD_USER сеть закрыта. on - оставить защиту, off - снять"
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
  if load_settings "$SETTINGS"; then ok "профили $GUARD_USER / $OPEN_USER"; else bad "настройки"; fi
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
  local l failed=
  acquire_lock
  mkdir -p "$RUN" || exit 1
  for l in "$WATCH_LABEL" "$LABEL"; do
    service_loaded "$l"; [ $? != 2 ] || die "launchd не отвечает, загружена ли служба $l. Ничего не изменено"
  done
  if load_settings "$SETTINGS"; then
    session_state
    [ "$SESSION" = absent ] || echo "ВНИМАНИЕ: $GUARD_USER ещё работает (${LEFT:-не проверить}). После отката его программы выйдут в интернет напрямую."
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
    run "$LAUNCHCTL" disable "system/$l"
    autostart "$l"; [ $? = 1 ] || failed="$failed $l"
  done
  [ -z "$failed" ] || die "сеть открыта, но автозапуск не отключён:$failed. После перезагрузки защита вернётся. Повтори off"
  for l in "$WATCH_LABEL" "$LABEL"; do
    service_loaded "$l"; [ $? = 1 ] || die "не подтверждено, что служба $l выгружена. Проверь: status"
  done
  echo "Защита ВЫКЛЮЧЕНА, откат проверен. Все профили, включая $GUARD_USER, теперь выходят в обычный интернет."
  return 0 # всё уже проверено: закрытый вывод (| tee) не делает off неудачным
}

# Обе службы работают, и state пишет именно тот процесс, который держит launchd. ALIVE - номера процессов, ALIVE_AT - время state.
guard_alive() {
  local k v pid= w
  ALIVE=; ALIVE_AT=
  service_loaded "$WATCH_LABEL" && [ "$JOB_STATE" = running ] && [ -n "$JOB_PID" ] || return 1
  w=$JOB_PID
  service_loaded "$LABEL" && [ "$JOB_STATE" = running ] && [ -n "$JOB_PID" ] || return 1
  [ -f "$RUN/state" ] || return 1
  while IFS='=' read -r k v; do
    case "$k" in time) ALIVE_AT=$v ;; pid) pid=$v ;; esac
  done < "$RUN/state"
  [ "$pid" = "$JOB_PID" ] && [ -n "$ALIVE_AT" ] && kill -0 "$pid" 2>/dev/null || return 1
  ALIVE="$pid $w"
}
# Успех - два подтверждения с промежутком: те же процессы, и служба за это время обновила state.
# Одного мало: служба, которую ещё выгружает прежний off, несколько секунд выглядит живой.
# Аргументы - номера прежних процессов службы и сторожа, если их попросили перезапуститься: они не считаются.
start_services() {
  local l end first= at= since=
  for l in "$WATCH_LABEL" "$LABEL"; do run "$LAUNCHCTL" enable "system/$l" || die "служба $l не включена"; done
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
# Заменить конфиг проверенной копией $1. Запрет не снимается: служба сама закрывает сеть перед выходом,
# а новая открывает её только после своих проверок.
apply_conf() {
  local loaded old
  service_loaded "$LABEL"; loaded=$?; old=$JOB_PID
  [ "$loaded" != 2 ] || { rm -f "$1"; die "launchd не отвечает, загружена ли служба. Ничего не изменено"; }
  mv -f "$1" "$CONF" || die "конфиг не заменён"
  [ "$loaded" = 0 ] || { echo "Защита выключена: новый сервер заработает после on."; return 0; }
  run "$LAUNCHCTL" kill SIGTERM "system/$LABEL" || die "конфиг заменён, но служба не перезапущена. Перезагрузи Mac"
  start_services "$old"
}
set_conf() {
  need_root
  [ -f "${1:-}" ] || die "укажи файл: set-conf ПУТЬ"
  acquire_lock
  local new="$BASE/wg.conf.new"
  take_conf "$1" "$new" || die "конфиг не подошёл, старый оставлен"
  # Конфиг без имени сервера тоже годится, просто в список он не попадёт.
  if server_name "$CONF" >/dev/null; then keep_current || die "прежний конфиг не сохранён, ничего не изменено"; fi
  if server_name "$new" >/dev/null; then keep_server "$new" || die "сервер не добавлен в список, конфиг не заменён"; fi
  apply_conf "$new"
  echo "Конфиг заменён. Исходный файл $1 содержит ключ: удали его сам."
}
add_servers() {
  need_root
  [ $# -gt 0 ] || die "укажи файлы: add-server ФАЙЛ..."
  acquire_lock
  local f name new="$BASE/server.new" rc=0
  for f; do
    if ! [ -f "$f" ] || ! take_conf "$f" "$new"; then echo "ОШИБКА: не добавлен $f: нет файла или это не конфиг WireGuard" >&2; rc=1; continue; fi
    if ! name=$(server_name "$new"); then echo "ОШИБКА: не добавлен $f: нет строки с именем сервера вида «# NL#12»" >&2; rc=1; continue; fi
    if ! keep_server "$new"; then echo "ОШИБКА: не добавлен $f: не записать в $SERVERS" >&2; rc=1; continue; fi
    echo "Добавлен сервер $name"
    if [ "$name" = "$(server_name "$CONF")" ] && ! cmp -s "$new" "$CONF"; then echo "Он сейчас и выбран, прежний файл действует до команды: use $name"; fi
  done
  rm -f "$new" || rc=1
  echo "Исходные файлы содержат ключи: удали их сам."
  return "$rc"
}
use_server() {
  need_root
  valid_server "${1:-}" || die "укажи сервер из списка в status: use ИМЯ"
  acquire_lock
  local new="$BASE/wg.conf.new"
  [ -f "$SERVERS/$1.conf" ] || die "сервера $1 нет в списке, ничего не изменено"
  take_conf "$SERVERS/$1.conf" "$new" && [ "$(server_name "$new")" = "$1" ] || { rm -f "$new"; die "файл сервера $1 испорчен, ничего не изменено"; }
  keep_current || { rm -f "$new"; die "нынешний конфиг без имени сервера и пропал бы. Ничего не изменено. Замени его через set-conf"; }
  apply_conf "$new"
  echo "Выбран сервер $1"
}
remove_server() {
  need_root
  valid_server "${1:-}" || die "укажи сервер из списка в status: remove-server ИМЯ"
  acquire_lock
  [ -f "$SERVERS/$1.conf" ] || die "сервера $1 нет в списке"
  [ "$(server_name "$CONF")" != "$1" ] || die "сервер $1 сейчас выбран, сначала выбери другой"
  rm -f "$SERVERS/$1.conf" || die "сервер $1 не удалён"
  echo "Удалён сервер $1"
}

# Работает ли сейчас VPN, по словам службы.
in_tunnel() { service_loaded "$LABEL" && [ "$(awk -F= '$1=="mode"{print $2}' "$RUN/state" 2>/dev/null)" = tunnel ]; }
proxy_command() {
  need_root
  acquire_lock
  if [ "$1" = off ]; then
    proxy_off || die "прокси убран не полностью, см. сообщения выше. Повтори proxy-off"
    echo "Прокси выключен"; return 0
  fi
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
vpn-guard.sh proxy-on | proxy-off  направить программы в прокси приложения VPNALL | вернуть как было (sudo)
U
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in status|test|off|on|set-conf|add-server|use|remove-server|proxy-on|proxy-off) CMD=".$1.$$"; trap 'rm -f "$RUN/pf$CMD.err" "$TIMEOUT_FILE" "$TEST_FILE"' EXIT ;; esac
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
    proxy-on|proxy-off) proxy_command "${1#proxy-}" ;;
    *) usage; exit 2 ;;
  esac
fi
