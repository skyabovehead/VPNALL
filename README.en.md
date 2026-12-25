<p align="center"><img src="docs/icon.png" width="128" alt="VPNALL icon"></p>

# VPNALL

[Русский](README.md) · **English**

**A macOS menu bar app that keeps your internet from working outside the VPN.** If the VPN drops, hangs or has not started yet, the internet is blocked instead of going out directly.

[**Download for macOS**](https://github.com/skyabovehead/VPNALL/releases/latest) · [Installation](#installation) · [Usage](#usage) · [Limits](#what-it-cannot-do) · [Uninstalling](#uninstalling)

| VPN is on | Switching country | Server not responding | Turning protection off |
|---|---|---|---|
| ![VPN is on](docs/vpn.png) | ![Switching country](docs/confirm-use.png) | ![Server not responding](docs/silent.png) | ![Turning protection off](docs/confirm-off.png) |

> [!NOTE]
> The app itself, its messages and the files inside the disk image are in Russian only. This page gives the Russian labels next to their translation.

> [!WARNING]
> This is a personal project at an early stage. It has had no independent security review, and some scenarios have not been tried on a real Mac yet (see [the list](#what-has-been-tested)). The protection changes the firewall and can leave your Mac without internet. The command that brings it back is in [If the internet is gone](#if-the-internet-is-gone). Do not rely on VPNALL where a leak would put you at risk.

## What it does

- **Blocks internet outside the VPN.** The macOS firewall (pf) forbids direct access. If the firewall fails, Wi-Fi and Ethernet are switched off.
- **Tests the block for real.** Every 30 seconds a service sends a probe packet and makes sure it does not get through.
- **Splits the Mac into two user accounts.** One reaches the internet only through the VPN, the other has normal internet.
- **Switches country in two clicks,** without lifting the protection.
- **Adds a proxy on top of the VPN.** Mac → VPN → proxy → website. HTTP and SOCKS5, with a username and password.
- **Works without the app.** Two system services hold the protection: one watches the VPN, the other watches the first. The app only shows the state and passes on commands.
- **Asks for a password to lift the protection.** Turning it on or switching country needs no password.
- **Shows a log** of what the services did and when.

VPNALL does not sell or provide a VPN. You need your own Proton VPN account. The project is not affiliated with or endorsed by Proton AG.

## How it works

| Who is using the Mac | Internet |
|---|---|
| the VPN account | only through the VPN; blocked until the VPN is ready |
| the second account, and the first is fully logged out | normal, no VPN |
| the second account, but the first still has programs running | blocked |
| login window, any other account, or an error | blocked |

You have to **log out** of the VPN account, not just switch users.

IPv6, the local network, network printers and AirDrop do not work in the VPN account: all of that would bypass the VPN.

## Requirements

- A Mac with Apple Silicon or Intel, macOS 14 or later.
- **Two user accounts.** You can create the second one in System Settings > Users & Groups. The VPN account must be an administrator, otherwise the app cannot control the protection.
- A [Proton VPN](https://protonvpn.com) account.
- The `wg` and `wireguard-go` programs, installed with [Homebrew](https://brew.sh).

The app also starts without the protection, but only as a **demo**: you can look at every screen and nothing on the Mac changes.

## Installation

### 1. The app

1. Download `VPNALL-0.2.0.dmg` from the [latest release](https://github.com/skyabovehead/VPNALL/releases/latest) and open it.
2. Drag VPNALL to «Программы» (Applications) and open it.
3. macOS will say it cannot verify the app, because it has no paid Apple developer signature. Click Done, open **System Settings > Privacy & Security**, find VPNALL at the bottom and click **Open Anyway**. You only do this once.

A panel marked «Демо» (Demo) opens under the menu bar. If you do not need the VPN on this Mac, you are done.

### 2. Before you install the protection

1. Download a WireGuard file: [account.protonvpn.com](https://account.protonvpn.com) > **Downloads** > **WireGuard configuration**. Choose macOS as the platform and leave the rest as is. Each file is tied to one server, so every country needs its own.

   **The file contains a secret key.** Never send it to anyone, and do not use one file on two Macs.
2. Install the programs:
   ```sh
   brew install wireguard-tools wireguard-go
   ```
3. Turn off Proton VPN and any other VPN, including launch at login.
4. Turn off fast user switching, otherwise the second account will have no internet. The second command should print `0`:
   ```sh
   sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool false
   defaults read /Library/Preferences/.GlobalPreferences MultipleSessionEnabled
   ```

### 3. The protection

Do this sitting at the Mac, not over remote access. `VPNALL-0.2.0.dmg` must be open. Open Terminal in the account that will use the VPN and put your own values in the first two lines:

```sh
CONF=~/Downloads/FILE.conf
OPENUSER=second_account_name

cp -R /Volumes/VPNALL/Защита ~/VPNALL-guard
xattr -cr ~/VPNALL-guard
cd ~/VPNALL-guard
BIN=$(brew --prefix)/bin
set -- --wg-conf "$CONF" --wg $BIN/wg --wireguard-go $BIN/wireguard-go --guard-user "$(id -un)" --open-user "$OPENUSER"
```

`ls /Users` shows the short account names. The `Защита` folder (Protection) keeps its Russian name.

First a **dry run**, which changes nothing:

```sh
bash vpn-guard/install.sh "$@"
```

If it ends with «Пробный прогон завершён» (dry run finished), install with a **10-minute trial**. The internet will drop for a moment:

```sh
sudo bash vpn-guard/install.sh "$@" --trial 600 --yes
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' status
```

If the internet works and the word «ПЛОХО» (bad) is not in the output, keep the protection for good and install the bridge, which lets the app control it:

```sh
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' on
sudo bash bridge/install.sh --binary ~/VPNALL-guard/vpnall-bridge --yes
```

The end of the trial does not lift the protection. When it runs out, the VPN account loses internet until you run `on` (keep) or `off` (remove).

Open VPNALL. It should say «VPN работает» (VPN is on). Delete the `.conf` file from Downloads: a copy is already stored where only the system can read it.

## Usage

Click the shield in the menu bar to open the panel.

| On the panel | Meaning |
|---|---|
| 🟢 **VPN работает** (VPN is on) | all internet goes through the VPN, direct access is blocked |
| 🔵 **Интернет закрыт** (internet blocked) | the VPN is not ready or not responding; the reason is shown below |
| 🟠 **Обычный интернет** (normal internet) | the second account is in use and connects directly |
| 🟠 **Защита выключена** (protection off) | every account connects directly, without the VPN |
| 🔴 **Сбой защиты** (protection failure) | something did not work, details are on the panel |
| ⚪ **Состояние неизвестно** (state unknown) | the service did not answer; this does not mean the protection works |

### Other countries

Add your Proton files once, several at a time if you like:

```sh
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' add-server ~/Downloads/NAME1.conf ~/Downloads/NAME2.conf
```

Then click the card with the flag and choose a country. The internet drops, usually for less than a minute. If the new server does not respond, the internet stays blocked, so choose another one.

### Turning protection off and on

Use the buttons at the bottom of the panel. Turning it off («Выключить защиту…») asks for an administrator password and opens the internet to **every account, outside the VPN**. The protection does not come back by itself after that, not even after a restart.

Quitting the app does not change the protection.

### Proxy

The proxy works **on top of the VPN**: the website sees the proxy's address, the proxy sees the VPN's address, and the protection stays the same. You need your own HTTP or SOCKS5 proxy.

1. In the «Прокси» (Proxy) row on the panel, click «Добавить…» (Add).
2. Enter the address, port, username and password. If your provider gave you a single line (`address:port:username:password`), paste all of it into the address field, «Адрес».
3. Click «Включить» (Turn on). The app checks the proxy by connecting through it to `www.apple.com`.

After that, just use the switch on the panel. Clicking the «Прокси» row opens the settings, where you can also delete the proxy.

![Proxy settings](docs/proxy-form.png)

Good to know:

- **Not every program uses the proxy.** Safari, Chrome and most programs follow the macOS system setting. Telegram, Terminal commands, games and anything else that ignores it go through the VPN only. Video calls in a browser (WebRTC) may also reveal the VPN's address instead of the proxy's.
- **If the proxy stops responding, websites do not open.** Programs will not go around it until you turn it off.
- **The proxy works while the app is open.** The app turns it off when you quit and back on when you open it. If the app crashed and websites do not open, open it again.
- **The password is stored in the macOS Keychain.** It is sent to the proxy unencrypted, because that is how HTTP and SOCKS5 proxies work. The VPN covers it on the way to the VPN server.
- **The proxy provider can see which websites you open,** and on sites without `https` their content too.

### Log

«Подробности» (Details) opens a window with the state, log and diagnostics. There are no keys in it, but there are account and program names, so read the text before you share it.

![Log](docs/journal.png)

## If the internet is gone

Open Terminal:

```sh
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' off
```

This lifts the protection and brings the internet back. If Wi-Fi is still off:

```sh
sudo networksetup -setnetworkserviceenabled Wi-Fi on
```

| Problem | What to do |
|---|---|
| «Интернет закрыт» for more than a minute | choose another country; if that does not help, download a new Proton file, since the old one may have expired |
| «Нет доступа к мосту» (no access to the bridge) | the account must be an administrator |
| «Состояние неизвестно» | reinstall the bridge: `bridge/uninstall.sh`, then `bridge/install.sh` |
| websites do not open but the VPN is on | turn the proxy off on the panel; if the app does not start: `sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' proxy-off` |
| the second account has no internet | log out of the first one completely and turn off fast user switching; if that does not help, restart the Mac |

## Updating

Download the new `VPNALL-0.2.0.dmg`, open it, quit VPNALL and replace the app in Applications. If the protection is installed, update it too. The keys, countries and settings stay, and the internet drops, usually for less than a minute:

```sh
rm -rf ~/VPNALL-guard
cp -R /Volumes/VPNALL/Защита ~/VPNALL-guard
xattr -cr ~/VPNALL-guard
cd ~/VPNALL-guard
sudo bash vpn-guard/update.sh --yes
sudo bash bridge/uninstall.sh --yes
sudo bash bridge/install.sh --binary ~/VPNALL-guard/vpnall-bridge --yes
```

## What it cannot do

A program inside macOS cannot guarantee that not a single packet bypasses the VPN. These gaps remain:

- **Starting up after a power failure:** the internet may be open until the service starts.
- **The firewall stops working:** the service notices within about 30 seconds.
- **The second account is in use and a program starts in the first:** system requests such as DNS may go out directly for 1–3 seconds.
- **An administrator** can lift the protection at any time.
- **Virtual machines** in bridged mode are invisible to the firewall.

If you need stronger protection, use a separate router with a VPN that blocks direct access, and keep VPNALL as a second layer. The full list is in the [protection notes](vpn-guard/SKILL.md#оставшиеся-окна) (in Russian).

## What has been tested

**On one Mac** (Apple Silicon, macOS 27): installing with a trial, turning on, `off`, updating the protection, switching country from Terminal, and a SOCKS5 proxy on top of the VPN (the website saw the proxy's address). The VPN came up in about 12 seconds.

**Not tested:** another Mac, macOS 14–26 and a real Intel Mac, installing from the `.dmg`, an HTTP proxy with the real protection, switching country and turning protection off from the app itself, a restart, the second account, and capturing traffic from outside. More than 750 automated tests cover the logic, but they use stand-ins for system commands.

## Security

The most dangerous part is what runs as root, so that part accepts as little as possible:

- the bridge knows eight commands, and the only parameter is a server name made of `A-Z`, `0-9` and hyphens;
- WireGuard keys never pass through the app, only an administrator adds files, in Terminal;
- the root part does not know the proxy's address or password: the app itself logs in to the proxy, with no special rights;
- macOS asks for a password every time the protection is turned off, and the app never sees it;
- the script runs only if nobody but root can change it or the folders above it;
- `PostUp` and other commands in a WireGuard file are not allowed.

**Review on 25 December 2026** (done by the author with the help of AI, not an independent audit, and before the proxy was added): reading all the code that runs as root, more than 500,000 malformed requests to a copy of the bridge, 60 hostile WireGuard files, and test runs that look for memory errors and data races. It found two weaknesses, fixed in 0.1.1:

- a program with control characters in its name could forge a status line and confuse the indicator or the Terminal output. It could not open the internet or show a false «VPN работает»;
- the installer accepted an account name containing a line break.

Found a vulnerability? Please do not describe it in a public issue. Open an issue without details and ask for a way to get in touch.

## Uninstalling

```sh
cd ~/VPNALL-guard
sudo bash bridge/uninstall.sh --yes
sudo bash vpn-guard/uninstall.sh --yes
```

The first command removes the bridge. The second lifts the protection, brings back normal internet and deletes the keys. Then quit VPNALL and delete it from Applications.

## Building from source

You need macOS 14+ and the Command Line Tools with Swift 6. Xcode and third-party packages are not needed.

```sh
git clone https://github.com/skyabovehead/VPNALL.git && cd VPNALL
bash scripts/build-app.sh             # build build/VPNALL.app
open build/VPNALL.app --args --demo   # run the demo
bash scripts/add-icon.sh              # put it in Applications and on the desktop
bash scripts/make-dmg.sh              # .dmg image for Apple Silicon and Intel
bash scripts/check.sh                 # all checks: no sudo, network, VPN or installation
```

| Folder | Contents |
|---|---|
| `Sources/` | the app and the bridge, in Swift |
| `vpn-guard/` | the protection itself: scripts and system services |
| `bridge/` | installing and removing the bridge |
| `Tests/`, `*/tests/` | tests |

How it is built and why: [docs/architecture.md](docs/architecture.md). All protection commands: [vpn-guard/SKILL.md](vpn-guard/SKILL.md). Both are in Russian.

## Reporting a problem

Open an [issue](https://github.com/skyabovehead/VPNALL/issues), in English or Russian, with your macOS version, what you did and what you saw. **Never attach `.conf` files:** they contain your key.

## License

[MIT](LICENSE): you may use, change and share the code as long as you keep the license text. There is no warranty.
