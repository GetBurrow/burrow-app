# Burrow

A Windows VPN client for the profiles you already have. Import an OpenVPN `.ovpn`
or WireGuard `.conf` file and connect with one toggle. You don't need an account
and the app runs no commands from your profiles.

## Features

- **Import** by drag and drop, the Import page, *Open with → Burrow* on a `.ovpn`
  file, or `burrow.exe <file>`. If Burrow is already running, a second launch
  hands the file to the open window.
- **OpenVPN 2.6** runs on the ovpn-dco kernel driver. Profiles that need
  compression, `dev tap`, `fragment`, static keys or non-AEAD ciphers switch to
  TAP-Windows6 automatically.
  - Burrow inlines the `ca`, `cert`, `key`, `tls-auth`, `tls-crypt`,
    `tls-crypt-v2`, `pkcs12`, `extra-certs`, `crl-verify` and `secret` files the
    profile references when you import it.
  - It supports username and password sign-in, a saved password, static and
    dynamic (CRV1) challenge / one-time codes, and passphrase-protected keys.
  - It strips and lists unsafe directives such as `up`, `down`,
    `script-security`, `plugin` and `management`.
- **WireGuard** runs on wireguard-nt through the Burrow Helper service. Several
  peers, PresharedKey, MTU and DNS search domains work. `PostUp` and other hooks
  are dropped, with a warning.
- **Kill switch**, a tray icon (connect to your last profile or disconnect) and
  live traffic stats.
- Profiles and saved passwords are encrypted for your Windows account with DPAPI,
  in `%APPDATA%\Burrow`.

## Layout

| Path | What |
| --- | --- |
| `lib/` | Flutter app: profile import (`profiles/`), connection flow (`connection/`), UI (`ui/`), window and tray (`desktop/`) |
| `packages/burrow_engine/` | VPN engine: drives OpenVPN over its management interface through the Interactive Service, and talks to the helper for WireGuard |
| `packaging/windows/helper/` | Go helper service (`BurrowHelper`) that runs the WireGuard tunnel service and the kill switch |
| `packaging/windows/burrow.iss` | Inno Setup installer: services, drivers, adapters, .ovpn association |
| `windows/runner/` | Win32 runner: single instance plus file forwarding |

The app itself runs without admin rights. The installer sets up the privileged parts:

- `OpenVPNServiceInteractive$Burrow` is a separate OpenVPN Interactive Service
  instance, so Burrow doesn't clash with OpenVPN GUI or OpenVPN Connect.
- `BurrowHelper` is the service that runs WireGuard.
- `Burrow` is the ovpn-dco network adapter and `Burrow TAP` the tap0901 adapter.

## Development

Requirements: the Flutter SDK (3.50+), Visual Studio Build Tools with the C++
desktop workload, Go 1.25+ and Windows Developer Mode (for plugin symlinks).

```powershell
flutter pub get
flutter test                                   # app
cd packages\burrow_engine; flutter test        # engine
cd packaging\windows\helper; go test ./...     # helper

# UI without VPN services: a fake engine that pretends to connect
flutter run -d windows --dart-define=BURROW_FAKE_ENGINE=true
```

A real connection needs the services from the installer. Build an installer
locally (Inno Setup 6 and 7-Zip required):

```powershell
flutter build windows --release --dart-define=BURROW_VERSION=1.0.0
packaging\windows\stage-wireguard.ps1 -WireGuardNtZip wireguard-nt-1.1.zip -Sha256 <hash from windows.yml>
packaging\windows\stage-openvpn.ps1 -Msi OpenVPN-2.6.22-I001-amd64.msi -TapZip dist.win10.zip
& "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" /DAppVersion=1.0.0 packaging\windows\burrow.iss
```

CI (`.github/workflows/windows.yml`) runs the tests on every push. A manual run
or a `vX.Y.Z` tag also builds the installer, with pinned and checksummed
downloads of the components it bundles. The installer is unsigned unless you
add the Azure Trusted Signing secrets.

## Releasing and updates

1. Bump `version:` in `pubspec.yaml`. Raise the build number (`1.0.2+3`) for
   every release, because the updater compares version and build.
2. Commit, then tag `v<version>` without the build number and push the tag:
   `git tag v1.0.2 && git push origin v1.0.2`. CI refuses a tag that
   doesn't match `pubspec.yaml`.
3. CI builds the installer and publishes it as the latest GitHub Release,
   together with its `.sha256` file.

Installed copies check the latest release at start-up and every 6 hours.
When there's a newer build, Burrow shows a banner on Profiles, and Settings
has *Check for updates*. **Install** downloads the installer and checks it
against the `.sha256`. Windows then asks for permission (UAC), and the
installer upgrades Burrow in place and starts it again. The VPN disconnects
while it installs. Profiles and saved passwords are kept. Development
builds (no `BURROW_VERSION`) never update.

## Not supported (yet)

- Web or SAML sign-in (`WEB_AUTH`), and HTTP proxy authentication.
- `cryptoapicert`, because certificates from the Windows store need OpenVPN to
  run as you, not as a service.
- WireGuard's kill switch only covers full-tunnel profiles (`0.0.0.0/0`).

## Third-party components

The installer bundles these:

- OpenVPN 2.6 (GPLv2), from the official OpenVPN community MSI.
- ovpn-dco and TAP-Windows6, both signed by Microsoft.
- WireGuardNT `wireguard.dll`, signed by WireGuard LLC.

Their licences ship alongside them.
