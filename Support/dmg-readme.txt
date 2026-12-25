VPNALL для другого Mac

Нужна macOS 14 или новее, процессор Apple или Intel.


1. ПРИЛОЖЕНИЕ

Перетащи VPNALL в «Программы» и открой его двойным щелчком.

В первый раз macOS скажет, что не может проверить приложение: у него нет
платной подписи разработчика Apple. Нажми «Готово», затем открой
Системные настройки > Конфиденциальность и безопасность, внизу найди
VPNALL и нажми «Всё равно открыть». Это нужно один раз.

Значок появится в строке меню вверху экрана, а под ним откроется панель.
Без защиты (часть 2) приложение показывает только демо и ничего не меняет.


2. ЗАЩИТА, если нужна на этом Mac

Она выпускает один профиль в интернет только через Proton VPN,
а второму профилю даёт обычный интернет.

Понадобятся:
- два профиля пользователя на этом Mac;
- администратор в том профиле, где будет VPN;
- отдельный файл WireGuard от Proton для этого Mac. Внутри секретный ключ:
  никому не присылай и не используй файл с другого Mac;
- программы wg и wireguard-go: brew install wireguard-tools wireguard-go
  (Homebrew ставится с сайта brew.sh).
Proton VPN и другие VPN отключи, автозапуск у них тоже.
Быстрое переключение пользователей выключи, иначе у второго профиля интернета
не будет:
  sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool false

Команды для Терминала. Открой его в профиле с VPN и впиши свои
данные в первые две строки:

  CONF=~/Downloads/ФАЙЛ.conf
  OPENUSER=имя_второго_профиля

  cp -R /Volumes/VPNALL/Защита ~/VPNALL-guard
  xattr -cr ~/VPNALL-guard
  cd ~/VPNALL-guard
  BIN=$(brew --prefix)/bin
  set -- --wg-conf "$CONF" --wg $BIN/wg --wireguard-go $BIN/wireguard-go --guard-user "$(id -un)" --open-user "$OPENUSER"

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

Файл .conf из «Загрузок» после установки удали.


3. УДАЛЕНИЕ

  cd ~/VPNALL-guard
  sudo bash bridge/uninstall.sh --yes
  sudo bash vpn-guard/uninstall.sh --yes

Затем закрой VPNALL и удали его из «Программ».
