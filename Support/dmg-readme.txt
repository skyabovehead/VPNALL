VPNALL для другого Mac

Приложению нужна macOS 14 или новее, защите macOS 27 или новее.
Процессор Apple или Intel.


1. ПРИЛОЖЕНИЕ

Перетащи VPNALL в «Программы» и открой его двойным щелчком.

В первый раз macOS скажет, что не может проверить приложение: у него нет
платной подписи разработчика Apple. Нажми «Готово», затем открой
Системные настройки > Конфиденциальность и безопасность, внизу найди
VPNALL и нажми «Всё равно открыть». Это нужно один раз.

Значок появится в строке меню вверху экрана, а под ним откроется панель.
Без защиты (часть 2) приложение покажет «Защита не установлена».


2. ЗАЩИТА, если нужна на этом Mac

Она выпускает твой профиль в интернет только через Proton VPN.
Без VPN интернета не будет, в других профилях этого Mac тоже.

Понадобятся:
- профиль администратора;
- отдельный файл WireGuard от Proton для этого Mac. Внутри секретный ключ:
  никому не присылай и не используй файл с другого Mac;
- программы wg и wireguard-go: brew install wireguard-tools wireguard-go
  (Homebrew ставится с сайта brew.sh).
Proton VPN и другие VPN отключи, автозапуск у них тоже.

Команды для Терминала. Открой его в профиле с VPN и впиши имя
своего файла в первую строку:

  CONF=~/Downloads/ФАЙЛ.conf

  cp -R /Volumes/VPNALL/Защита ~/VPNALL-guard
  xattr -cr ~/VPNALL-guard
  cd ~/VPNALL-guard
  BIN=$(brew --prefix)/bin
  set -- --wg-conf "$CONF" --wg $BIN/wg --wireguard-go $BIN/wireguard-go --guard-user "$(id -un)"

Проверка, ничего не меняет:

  bash vpn-guard/install.sh "$@"

Если ошибок нет, установка с пробным сроком 10 минут. Интернет ненадолго
пропадёт:

  sudo bash vpn-guard/install.sh "$@" --trial 600 --yes
  sudo bash "/Library/Application Support/vpn-guard/vpn-guard.sh" status

Если интернет работает и в status нет слова ПЛОХО, оставь защиту насовсем
и поставь мост, через него приложение управляет защитой:

  sudo bash "/Library/Application Support/vpn-guard/vpn-guard.sh" on
  sudo bash bridge/install.sh --binary ~/VPNALL-guard/vpnall-bridge --yes

Открой VPNALL, должно быть «VPN работает».

Если что-то пошло не так, эта команда снимает защиту и возвращает интернет:

  sudo bash "/Library/Application Support/vpn-guard/vpn-guard.sh" off

Увидел «VPN работает»? Тогда удали файл .conf из «Загрузок».

Кому на этом Mac доступен интернет, выбирается в приложении:
«Настройки» > «Профили». Сразу после установки только твоему профилю.


3. УДАЛЕНИЕ

  cd ~/VPNALL-guard
  sudo bash bridge/uninstall.sh --yes
  sudo bash vpn-guard/uninstall.sh --yes

Затем закрой VPNALL и удали его из «Программ».
