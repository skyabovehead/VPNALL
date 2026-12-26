<p align="center"><img src="docs/icon.png" width="128" alt="VPNALL icon"></p>

# VPNALL

[Русский](README.md) · **English**

**A macOS menu bar app that keeps your internet from working outside the VPN.** If the VPN drops, hangs or has not started yet, the internet is blocked instead of going out directly.

[**Download for macOS**](https://github.com/skyabovehead/VPNALL/releases/latest) · [Installation](#installation) · [Usage](#usage) · [Limits](#what-it-cannot-do) · [Uninstalling](#uninstalling)

| VPN is on | Switching country | Server not responding | Turning protection off |
|---|---|---|---|
| ![VPN is on](docs/en/vpn.png) | ![Switching country](docs/en/confirm-use.png) | ![Server not responding](docs/en/silent.png) | ![Turning protection off](docs/en/confirm-off.png) |

> [!NOTE]
> The app is in English and Russian and follows your Mac's language. To switch, open **Settings** at the bottom of the panel and go to **General**. The Terminal commands and the files inside the disk image are still in Russian, so this page translates the messages you need.

> [!WARNING]
> This is a personal project at an early stage. It has had no independent security review, and some scenarios have not been tried on a real Mac yet (see [the list](#what-has-been-tested)). The protection changes the firewall and can leave your Mac without internet. The command that brings it back is in [If the internet is gone](#if-the-internet-is-gone). Do not rely on VPNALL where a leak would put you at risk.

## What it does

- **Blocks internet outside the VPN.** The macOS firewall (pf) forbids direct access. If the firewall fails, Wi-Fi and Ethernet are switched off.
- **Tests the block for real.** Every 30 seconds a service sends a probe packet and makes sure it does not get through.
- **Switches country in two clicks,** without lifting the protection.
- **Adds a proxy on top of the VPN.** Mac → VPN → proxy → website. HTTP and SOCKS5, with a username and password. You can keep a list and switch between them.
- **Works without the app.** Two system services hold the protection: one watches the VPN, the other watches the first. The app only shows the state and passes on commands.
- **Asks for a password to lift the protection.** Turning it on or switching country needs no password.
- **Shows the speed:** how much goes through the VPN and through the proxy right now. A button tests each of them separately.
- **Shows a log** of what the services did and when.
- **Lets you choose who has internet:** only your account, one more account directly, or every account through the VPN. If you use the Mac on your own, there is nothing to change.

VPNALL does not sell or provide a VPN. You need your own Proton VPN account. The project is not affiliated with or endorsed by Proton AG.

## How it works

| Who is using the Mac | Internet |
|---|---|
| your account | only through the VPN; blocked until the VPN is ready |
| login window, any other account, or an error | blocked |

This is how it works right after installation. For the other options see [Accounts](#accounts-who-has-internet).

IPv6, the local network, network printers and AirDrop do not work under the protection: all of that would bypass the VPN.

## Requirements

- A Mac with Apple Silicon or Intel. The app itself runs on macOS 14 or later, but **the protection needs macOS 27 or later**: earlier versions lack the `/usr/bin/timeout` command it relies on.
- An administrator account: the app cannot control the protection from a standard one.
- A [Proton VPN](https://protonvpn.com) account.
- The `wg` and `wireguard-go` programs, installed with [Homebrew](https://brew.sh).

The app starts without the protection too, but it has nothing to control: it says “Protection is not installed” and shows what to do.

## Installation

### 1. The app

1. Download `VPNALL-0.9.0.dmg` from the [latest release](https://github.com/skyabovehead/VPNALL/releases/latest) and open it.
2. Drag VPNALL to «Программы» (Applications) and open it.
3. macOS will say it cannot verify the app, because it has no paid Apple developer signature. Click Done, open **System Settings > Privacy & Security**, find VPNALL at the bottom and click **Open Anyway**. You only do this once.

A panel saying “Protection is not installed” opens under the menu bar. That is expected, the protection comes next.

### 2. Before you install the protection

1. Download a WireGuard file: [account.protonvpn.com](https://account.protonvpn.com) > **Downloads** > **WireGuard configuration**. Choose macOS as the platform and leave the rest as is. Each file is tied to one server, so every country needs its own.

   **The file contains a secret key.** Never send it to anyone, and do not use one file on two Macs.
2. Install the programs:
   ```sh
   brew install wireguard-tools wireguard-go
   ```
3. Turn off Proton VPN and any other VPN, including launch at login.

### 3. The protection

Do this sitting at the Mac, not over remote access. `VPNALL-0.9.0.dmg` must be open. Open Terminal in the account that will use the VPN and put the name of your file in the first line:

```sh
CONF=~/Downloads/FILE.conf

cp -R /Volumes/VPNALL/Защита ~/VPNALL-guard
xattr -cr ~/VPNALL-guard
cd ~/VPNALL-guard
BIN=$(brew --prefix)/bin
set -- --wg-conf "$CONF" --wg $BIN/wg --wireguard-go $BIN/wireguard-go --guard-user "$(id -un)"
```

The `Защита` folder (Protection) keeps its Russian name.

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

The end of the trial does not lift the protection: when it runs out, the VPN account loses internet. Ran out of time? Run the command above in Terminal: with `on` at the end it keeps the protection, with `off` it turns it off. No internet is needed for that. Once the bridge is installed, the “Keep the protection…” and “Turn protection off…” buttons in the app do the same.

Open VPNALL. It should say **VPN is working**. Once it does, delete the `.conf` file from Downloads: a copy is already stored where only the system can read it.

## Usage

Click the shield in the menu bar to open the panel.

**Settings** at the bottom of the panel has tabs: **VPN** (countries and your own servers), **Proxy**, **Accounts**, **Speed**, **General** (language and opening at login), **Service** (state, log, diagnostics) and **Help**.

**Open at login.** Turn it on in the General tab and the shield appears right after you log in, and the proxy turns on by itself if its password is saved. The protection works without the app too.

**Help** works without internet: what to do when websites do not open, there is no internet or the bridge does not answer. When something is wrong, a “What can I do?” button appears on the panel and opens the right section.

| On the panel | Meaning |
|---|---|
| 🟢 **VPN is working** | all internet goes through the VPN, direct access is blocked |
| 🔵 **Internet is blocked** | the VPN is not ready or not responding; the reason is shown below |
| 🟠 **Normal internet** | the [account with normal internet](#accounts-who-has-internet) is in use and connects directly |
| 🟠 **Protection is off** | every account connects directly, without the VPN |
| 🔴 **Protection failure** | something did not work, details are on the panel |
| ⚪ **State unknown** | the service did not answer; this does not mean the protection works |

### Other countries

1. **Settings** > **VPN** > **Add VPN…** Choose your WireGuard files, several at a time if you like, or drag them into the window.
2. Proton works, and so does any other VPN that gives you a WireGuard file (`.conf`). If the file does not name a country, the app asks you to choose one.
3. Click **Add**. macOS asks for an administrator password.
4. When the servers appear in the list, delete the original files: they contain a secret key.

![VPN tab](docs/en/servers.png)

You can also select or delete a server on this tab. If you add a new file for a server you already have, the previous one stays in the list with `-OLD` in its name (then `-OLD2` and so on), so you can go back if the new one does not work. Delete the ones you no longer need. If that server is in use, an “Apply” button appears next to it. The same in Terminal: `sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' add-server ~/Downloads/NAME.conf`.

OpenVPN, IPv6-only files and files with commands (`PostUp`) do not work. If the file has a server name instead of an IP address, the app saves its current address. If the server moves, add the file again.

You can also change the country by clicking the card with the flag on the panel. The internet drops, usually for less than a minute. If the new server does not respond, the internet stays blocked, so choose another one.

### Turning protection off and on

Use the buttons at the bottom of the panel. Turning it off asks for an administrator password and opens the internet to **every account, outside the VPN**. The protection does not come back by itself after that, not even after a restart.

Quitting the app does not change the protection.

### Proxy

The proxy works **on top of the VPN**: the website sees the proxy's address, the proxy sees the VPN's address, and the protection stays the same. You need your own HTTP or SOCKS5 proxy.

1. In the **Proxy** row on the panel, click **Add…** A window opens on the **Proxy** tab.
2. Enter the address, port, username and password. If your provider gave you a single line (`address:port:username:password`), paste all of it into **Address**.
3. Click **Connect**. The app checks the proxy by connecting through it to `www.apple.com`.

You can add several proxies. On the **Proxy** tab you can connect to any of them, edit it or delete it. Only one works at a time. To turn the chosen one off and on, just use the switch on the panel.

![Proxy list](docs/en/proxy-list.png)

Good to know:

- **Not every program uses the proxy.** Safari, Chrome and most programs follow the macOS system setting. Telegram, Terminal commands, games and anything else that ignores it go through the VPN only. Video calls in a browser (WebRTC) may also reveal the VPN's address instead of the proxy's.
- **If the proxy stops responding, websites do not open.** Programs will not go around it until you turn it off.
- **The proxy works while the app is open.** The app turns it off when you quit and back on when you open it if the password is saved. If the app crashes, the protection removes the proxy setting within seconds while the VPN is working, and websites go through the VPN only.
- **The password is not saved by default.** It stays in memory while the app is open, and you enter it again after a restart. The **Remember the password on this Mac** checkbox writes it as plain text to `~/Library/Application Support/VPNALL/proxies.json`. Other accounts cannot read that file, but programs in your account and an administrator can. VPNALL does not use the Keychain.
- **The password is sent to the proxy unencrypted,** because that is how HTTP and SOCKS5 proxies work. `https://` addresses (logging in to the proxy over TLS) are not supported. The VPN covers it on the way to the VPN server.
- **The proxy provider can see which websites you open,** and on sites without `https` their content too.

### Accounts: who has internet

**Settings** > **Accounts**. Choose an option and click **Apply…** macOS asks for an administrator password. The internet drops, usually for less than a minute.

| Option | Who it is for |
|---|---|
| **Only your account** | one person uses the Mac. Only this account has internet, through the VPN. This is the default |
| **Yours uses the VPN, another connects directly** | for example, the **work** account always uses the VPN and the **home** account has normal internet. Sites in the home account see your real address |
| **All accounts use the VPN** | several people share the Mac and all need the VPN. If the VPN drops, nobody has internet. The app proxy does not work with this option |

![Accounts](docs/en/profiles.png)

**Switch to the home account** (second option):

1. Apple menu > **Log Out**. Not Lock Screen and not switching users: the work account has to close completely.
2. Log in to the home account. The protection closes the macOS background services left over from the work account, makes sure they do not come back and opens normal internet. This usually takes less than a minute.

**Go back:** log out of the home account and log in to the work one. The VPN turns on by itself. If the home account has no internet for more than a minute, restart the Mac and log in to the home account first.

For the second option the app turns off fast user switching: while it is on, the work account does not close and the home account gets no internet. If the app asks, restart the Mac once.

Planning to delete the home account from macOS? Choose another option first.

The same in Terminal, with the account name instead of `home` (`ls /Users` shows the names):

```sh
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' profiles one
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' profiles second home
sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' profiles all
```

### Speed

The panel shows how much internet is in use right now: everything through the VPN and, if the proxy is on, the part that goes through the proxy. If nothing is downloading it is close to zero, and that is normal.

To see **what the VPN and the proxy can do**, open **Settings** > **Speed** and click **Start**. The VPN is tested first, then the proxy if it is on: download, upload and delay. To compare countries, change the country and run the test again: earlier numbers stay on screen until you quit the app.

![Speed](docs/en/speed.png)

- The test downloads from and uploads to an Apple server, the one the macOS `networkQuality` command uses. It never starts by itself.
- One test uses up to about 300 MB, plus up to 60 MB through the proxy. Keep this in mind if you pay for data.
- The proxy runs over the VPN, so it is almost never faster than the VPN.

### Log

**Settings** > **Service** shows the state, log and diagnostics. There are no keys in it, but there are account and program names, so read the text before you share it.

![Log](docs/en/journal.png)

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
| “Internet is blocked” for more than a minute | choose another country; if that does not help, download a new Proton file, since the old one may have expired |
| “No access to the bridge” | the account must be an administrator |
| “State unknown” | reinstall the bridge: `bridge/uninstall.sh`, then `bridge/install.sh` |
| websites do not open but the VPN is on | turn the proxy off on the panel; if the app does not start: `sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' proxy-off` |
| the home account has no internet | log out of the work account and log in again; if that does not help, restart the Mac and log in to the home account first |

## Updating

Download the new `VPNALL-0.9.0.dmg`, open it, quit VPNALL and replace the app in Applications. If the protection is installed, update it too. The keys, countries and account choice stay, and the internet drops, usually for less than a minute:

```sh
rm -rf ~/VPNALL-new && cp -R /Volumes/VPNALL/Защита ~/VPNALL-new && xattr -cr ~/VPNALL-new
sudo bash ~/VPNALL-new/vpn-guard/update.sh --yes
```

Does it say «Обновлено» (updated)? Now the bridge. If there is an error instead, leave the bridge alone and read the last lines: they say (in Russian) what happened. The VPNALL panel shows whether the protection works. The internet may stay blocked until this is fixed.

```sh
sudo bash ~/VPNALL-new/bridge/uninstall.sh --yes
sudo bash ~/VPNALL-new/bridge/install.sh --binary ~/VPNALL-new/vpnall-bridge --yes
```

## What it cannot do

A program inside macOS cannot guarantee that not a single packet bypasses the VPN. These gaps remain:

- **Starting up after a power failure:** the internet may be open until the service starts.
- **The firewall stops working:** the service notices within about 30 seconds.
- **If the account with normal internet is in use and a program starts in the work account:** system requests such as DNS may go out directly for 1–3 seconds.
- **An administrator** can lift the protection at any time.
- **Virtual machines** in bridged mode are invisible to the firewall.

If you need stronger protection, use a separate router with a VPN that blocks direct access, and keep VPNALL as a second layer. The full list is in the [protection notes](vpn-guard/SKILL.md#оставшиеся-окна) (in Russian).

## What has been tested

**On one Mac** (Apple Silicon, macOS 27): installing with a trial, turning on, `off`, updating the protection, switching country from Terminal, and a SOCKS5 proxy on top of the VPN (the website saw the proxy's address). The VPN came up in about 12 seconds.

**Not tested:** adding and deleting servers in the app, opening at login, another Mac, the app on macOS 14–26 and a real Intel Mac, installing from the `.dmg`, an HTTP proxy with the real protection, switching country and turning protection off from the app itself, a restart, all three account options and switching between them, the proxy after the app crashes, the proxy list, the speed test through a proxy, and capturing traffic from outside. More than 800 automated tests cover the logic, but they use stand-ins for system commands.

## Security

The most dangerous part is what runs as root, so that part accepts as little as possible:

- the bridge knows eleven commands; their parameters are a server name made of `A-Z`, `0-9` and hyphens, the account option with an account name, and the WireGuard files when you add a server;
- adding a server or changing the account option takes an administrator password, and the protection checks every file again itself. Keys are kept in a folder only root can open, and the app does not store them;
- the root part does not know the proxy's address or password: the app itself logs in to the proxy, with no special rights;
- macOS asks for a password every time the protection is turned off, and the app never sees it;
- the script runs only if nobody but root can change it or the folders above it;
- `PostUp` and other commands in a WireGuard file are not allowed.

**Review on 25 December 2026** (done by the author with the help of AI, not an independent audit, and before the proxy was added): reading all the code that runs as root, more than 500,000 malformed requests to a copy of the bridge, 60 hostile WireGuard files, and test runs that look for memory errors and data races. It found two weaknesses, fixed in 0.1.1:

- a program with control characters in its name could forge a status line and confuse the indicator or the Terminal output. It could not open the internet or show a false “VPN is working”;
- the installer accepted an account name containing a line break.

Found a vulnerability? Please do not describe it in a public issue. Open an issue without details and ask for a way to get in touch.

## Uninstalling

If you have ever updated the protection, write `VPNALL-new` instead of `VPNALL-guard` in the first line.

```sh
cd ~/VPNALL-guard
sudo bash bridge/uninstall.sh --yes
sudo bash vpn-guard/uninstall.sh --yes
```

The first command removes the bridge. The second lifts the protection, brings back normal internet and deletes the keys. Then quit VPNALL and delete it from Applications.

## Building from source

You need the Command Line Tools with Swift 6. Xcode and third-party packages are not needed. macOS 14 is enough to build, but running all the checks needs macOS 27.

```sh
git clone https://github.com/skyabovehead/VPNALL.git && cd VPNALL
bash scripts/build-app.sh             # build build/VPNALL.app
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
