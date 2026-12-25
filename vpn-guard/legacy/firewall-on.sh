#!/bin/bash
# Запрещает одному пользователю Mac выход в сеть мимо VPN. Запуск: sudo bash firewall-on.sh
# /etc/pf.conf не меняется: правила живут в отдельном якоре.
set -e
[ "$(id -u)" = 0 ] || { echo "Нужен sudo"; exit 1; }
OWNER="${SUDO_USER:-}"
[ -n "$OWNER" ] && [ "$OWNER" != root ] || { echo "Запусти через sudo из своего профиля"; exit 1; }
OWNER_UID=$(id -u "$OWNER")
DIR="/Library/Application Support/vpn-only"
PL=/Library/LaunchDaemons/local.vpn-only.plist
mkdir -p "$DIR"
# Физические сети (Wi-Fi, кабель, USB-модем). Туннели utun не упомянуты, поэтому VPN разрешён.
IFS_LIST="bridge0 $(printf 'en%s ' $(seq 0 30))"
echo "block return out quick on { $IFS_LIST } proto { tcp udp } from any to any user $OWNER_UID" > "$DIR/rules.conf"
cat > "$DIR/apply.sh" <<'A'
#!/bin/bash
# Возвращает правила, если их сбросили, и включает файрвол, если он выключен.
R="/Library/Application Support/vpn-only/rules.conf"
A=com.apple/250.vpn-only
/sbin/pfctl -a "$A" -sr 2>/dev/null | grep -q block || /sbin/pfctl -a "$A" -f "$R" 2>/dev/null
/sbin/pfctl -s info 2>/dev/null | grep -q 'Status: Enabled' || /sbin/pfctl -E 2>/dev/null
exit 0
A
cat > "$PL" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.vpn-only</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>/Library/Application Support/vpn-only/apply.sh</string></array>
<key>RunAtLoad</key><true/>
<key>StartInterval</key><integer>30</integer>
</dict></plist>
P
chown -R root:wheel "$DIR" "$PL"; chmod 755 "$DIR" "$DIR/apply.sh"; chmod 644 "$DIR/rules.conf" "$PL"
/sbin/pfctl -nf "$DIR/rules.conf" 2>/dev/null
launchctl bootout system/local.vpn-only 2>/dev/null || true
/sbin/pfctl -a com.apple/250.vpn-only -F rules 2>/dev/null || true
/bin/bash "$DIR/apply.sh"
launchctl bootstrap system "$PL"
if /sbin/pfctl -a com.apple/250.vpn-only -sr 2>/dev/null | grep -q block && /sbin/pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; then
  echo "Готово: $OWNER выходит в сеть только через VPN."
else echo "ОШИБКА: правила не применились"; exit 1; fi
