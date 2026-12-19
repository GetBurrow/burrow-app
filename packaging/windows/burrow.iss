; Burrow Windows installer (Inno Setup 6.3+).
;
; Build (from the repo root, on Windows; CI does this in
; .github/workflows/windows.yml):
;   flutter build windows --release --dart-define=BURROW_VERSION=1.0.0
;   powershell -File packaging\windows\stage-openvpn.ps1 -Msi <OpenVPN-2.6.x-amd64.msi> -TapZip <tap-windows6 dist.win10.zip>
;   powershell -File packaging\windows\stage-wireguard.ps1 -WireGuardNtZip <wireguard-nt-x.y.zip> -Sha256 <hash>
;   "C:\Program Files (x86)\Inno Setup 6\ISCC.exe" /DAppVersion=1.0.0 /DAppBuild=1 packaging\windows\burrow.iss
;
; Signing: pass /DSIGN and register a sign tool named "burrowsign", e.g.
;   ISCC /DSIGN "/Sburrowsign=pwsh -NoProfile -File C:\path\sign.ps1 $f" ...
; Inno then signs the uninstaller and the installer with it.
;
; Output: packaging\windows\Output\Burrow-Setup-<version>-<build>.exe
;;
; What it installs:
;   {app}\burrow.exe + Flutter runtime         (Flutter release build)
;   {app}\openvpn\bin\                             openvpn.exe, openvpnserv.exe,
;                                                  tapctl.exe, OpenSSL/pkcs11 DLLs
;   {app}\openvpn\drivers\ovpn-dco\win10|win11\    ovpn-dco driver packages
;                                                  (NetAdapterCx 2.0 for Windows 10,
;                                                  2.1 for build 20348+)
;   {app}\openvpn\drivers\tap-windows6\          TAP-Windows6 driver (Microsoft-signed), used
;                                                  for profiles ovpn-dco cannot run
;   Adapters "Burrow" (ovpn-dco) and "Burrow TAP" (tap0901)
;   .ovpn file association ("Open with Burrow"; Burrow becomes the default
;   only when no other program has claimed .ovpn)
;   Service  OpenVPNServiceInteractive$Burrow  (openvpnserv.exe -instance
;            interactive $Burrow) — pipe \\.\pipe\openvpn$Burrow\service
;   HKLM\SOFTWARE\OpenVPN$Burrow               service settings
;   {commonappdata}\Burrow\profiles            config_dir; users may create
;                                                  private per-session subfolders
;   {app}\wireguard\burrow-helper.exe          Burrow helper + WireGuard tunnel service
;   {app}\wireguard\wireguard.dll                  official WireGuardNT (signed by WireGuard LLC)
;   Service  BurrowHelper                      (burrow-helper.exe /service, LocalSystem,
;            auto start) — pipe \\.\pipe\burrow-helper; runs WireGuard tunnels as
;            WireGuardTunnel$Burrow-WireGuard (created/deleted on demand)
;   {commonappdata}\Burrow\wireguard           SYSTEM/Administrators only (helper)
;
; It is a separate instance from any official OpenVPN / OpenVPN Connect
; install, so the two do not interfere.

#define AppName "Burrow"
#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef AppBuild
  #define AppBuild "1"
#endif
#define AppPublisher "Bowyer Digital"
#define AppExe "burrow.exe"
#define Instance "$Burrow"
#define ServiceName "OpenVPNServiceInteractive$Burrow"
#define RegKey "SOFTWARE\OpenVPN$Burrow"
#define FlutterBuild "..\..\build\windows\x64\runner\Release"
#define OpenVpnStage "openvpn"
#define WireGuardStage "wireguard"
#define HelperService "BurrowHelper"
#define HelperExe "{app}\wireguard\burrow-helper.exe"

[Setup]
AppId={{89E68908-24A8-4AF3-8459-7A603CCC9EE9}
AppName={#AppName}
AppVersion={#AppVersion}+{#AppBuild}
AppVerName={#AppName} {#AppVersion}
VersionInfoVersion={#AppVersion}.{#AppBuild}
VersionInfoProductVersion={#AppVersion}.{#AppBuild}
VersionInfoCompany={#AppPublisher}
VersionInfoDescription={#AppName} Setup
AppPublisher={#AppPublisher}
AppPublisherURL=https://bowyer.digital
AppSupportURL=https://github.com/Bowyer-Digital/burrow-app/issues
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequired=admin
; x64 only: the ovpn-dco kernel driver is amd64 and cannot load on ARM64
; Windows (where x64 apps would otherwise install under emulation).
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
; ovpn-dco needs Windows 10 2004 (build 19041) or later, like OpenVPN 2.6.
MinVersion=10.0.19041
OutputDir=Output
OutputBaseFilename=Burrow-Setup-{#AppVersion}-{#AppBuild}
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
#ifdef SIGN
; Azure Trusted Signing through sign.ps1 (see the header). Signs Setup and
; the uninstaller; SmartScreen warns on unsigned installers.
SignTool=burrowsign
SignedUninstaller=yes
#endif

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
; Flutter release build (burrow.exe, flutter_windows.dll, data\ ...)
Source: "{#FlutterBuild}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; OpenVPN 2.6 components staged by stage-openvpn.ps1
Source: "{#OpenVpnStage}\bin\*"; DestDir: "{app}\openvpn\bin"; Flags: ignoreversion recursesubdirs
Source: "{#OpenVpnStage}\drivers\ovpn-dco\*"; DestDir: "{app}\openvpn\drivers\ovpn-dco"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#OpenVpnStage}\drivers\tap-windows6\*"; DestDir: "{app}\openvpn\drivers\tap-windows6"; Flags: ignoreversion
Source: "{#OpenVpnStage}\LICENSE-openvpn.txt"; DestDir: "{app}\openvpn"; Flags: ignoreversion skipifsourcedoesntexist
; WireGuard: helper service (ours, signed) + wireguard.dll (WireGuard LLC)
; staged by stage-wireguard.ps1
Source: "{#WireGuardStage}\*"; DestDir: "{app}\wireguard"; Flags: ignoreversion

[Dirs]
Name: "{commonappdata}\Burrow"
Name: "{commonappdata}\Burrow\profiles"
Name: "{commonappdata}\Burrow\log"

[Registry]
; Settings read by openvpnserv.exe for the $Burrow instance.
Root: HKLM64; Subkey: "{#RegKey}"; Flags: uninsdeletekey
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: ""; ValueData: "{app}\openvpn"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "exe_path"; ValueData: "{app}\openvpn\bin\openvpn.exe"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "config_dir"; ValueData: "{commonappdata}\Burrow\profiles"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "config_ext"; ValueData: "ovpn"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "log_dir"; ValueData: "{commonappdata}\Burrow\log"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "log_append"; ValueData: "0"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "priority"; ValueData: "NORMAL_PRIORITY_CLASS"
Root: HKLM64; Subkey: "{#RegKey}"; ValueType: string; ValueName: "ovpn_admin_group"; ValueData: "OpenVPN Administrators"
; .ovpn files: Burrow is offered in "Open with" and becomes the default
; handler only if nothing else owns the extension.
Root: HKLM64; Subkey: "SOFTWARE\Classes\Burrow.Profile"; ValueType: string; ValueName: ""; ValueData: "VPN profile"; Flags: uninsdeletekey
Root: HKLM64; Subkey: "SOFTWARE\Classes\Burrow.Profile\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\{#AppExe},0"
Root: HKLM64; Subkey: "SOFTWARE\Classes\Burrow.Profile\shell\open"; ValueType: string; ValueName: "FriendlyAppName"; ValueData: "Burrow"
Root: HKLM64; Subkey: "SOFTWARE\Classes\Burrow.Profile\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExe}"" ""%1"""
Root: HKLM64; Subkey: "SOFTWARE\Classes\.ovpn"; ValueType: string; ValueName: ""; ValueData: "Burrow.Profile"; Flags: createvalueifdoesntexist
Root: HKLM64; Subkey: "SOFTWARE\Classes\.ovpn\OpenWithProgids"; ValueType: none; ValueName: "Burrow.Profile"; Flags: uninsdeletevalue
Root: HKLM64; Subkey: "SOFTWARE\Classes\Applications\{#AppExe}"; ValueType: string; ValueName: "FriendlyAppName"; ValueData: "Burrow"; Flags: uninsdeletekey
Root: HKLM64; Subkey: "SOFTWARE\Classes\Applications\{#AppExe}\SupportedTypes"; ValueType: string; ValueName: ".ovpn"; ValueData: ""
Root: HKLM64; Subkey: "SOFTWARE\Classes\Applications\{#AppExe}\SupportedTypes"; ValueType: string; ValueName: ".conf"; ValueData: ""
Root: HKLM64; Subkey: "SOFTWARE\Classes\Applications\{#AppExe}\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExe}"" ""%1"""

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Run]
; Burrow\ itself: SYSTEM + Administrators full, Users may only traverse /
; list it (not inherited). Users cannot create folders here, e.g. a
; "wireguard" folder ahead of the helper; profiles\ and log\ get their own
; ACLs below.
Filename: "{sys}\icacls.exe"; Parameters: """{commonappdata}\Burrow"" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F *S-1-5-32-545:(RX)"; Flags: runhidden waituntilterminated; StatusMsg: "Securing data folder..."
; profiles\ ACL: SYSTEM + Administrators full; Users may only list it and
; create subfolders; each creator gets full control of their own subfolder
; only (CREATOR OWNER). The app writes every session config into a fresh,
; randomly named subfolder, so users cannot read or swap each other's configs.
Filename: "{sys}\icacls.exe"; Parameters: """{commonappdata}\Burrow\profiles"" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F *S-1-3-0:(OI)(CI)(IO)F *S-1-5-32-545:(RX,AD)"; Flags: runhidden waituntilterminated; StatusMsg: "Securing profile folder..."
Filename: "{sys}\icacls.exe"; Parameters: """{commonappdata}\Burrow\log"" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F"; Flags: runhidden waituntilterminated
; ovpn-dco kernel driver (signed by OpenVPN Inc. / Microsoft) + one adapter.
; Same choice as OpenVPN's MSI: the NetAdapterCx 2.1 build on Windows 11 /
; Server 2022 (build 20348+), the 2.0 build on Windows 10. /install also
; moves an existing adapter to the bundled driver version on upgrades.
Filename: "{sys}\pnputil.exe"; Parameters: "/add-driver ""{app}\openvpn\drivers\ovpn-dco\win11\ovpn-dco.inf"" /install"; Flags: runhidden waituntilterminated; StatusMsg: "Installing network driver..."; Check: UseDcoWin11
Filename: "{sys}\pnputil.exe"; Parameters: "/add-driver ""{app}\openvpn\drivers\ovpn-dco\win10\ovpn-dco.inf"" /install"; Flags: runhidden waituntilterminated; StatusMsg: "Installing network driver..."; Check: not UseDcoWin11
; Create the adapter only when there is none yet (upgrades keep theirs).
Filename: "{app}\openvpn\bin\tapctl.exe"; Parameters: "create --hwid ovpn-dco --name ""Burrow"""; Flags: runhidden waituntilterminated; StatusMsg: "Creating network adapter..."; Check: not AdapterExists('Burrow')
; TAP-Windows6 driver + "Burrow TAP" adapter for legacy profiles.
Filename: "{sys}\pnputil.exe"; Parameters: "/add-driver ""{app}\openvpn\drivers\tap-windows6\OemVista.inf"" /install"; Flags: runhidden waituntilterminated; StatusMsg: "Installing TAP driver..."
Filename: "{app}\openvpn\bin\tapctl.exe"; Parameters: "create --hwid root\tap0901 --name ""Burrow TAP"""; Flags: runhidden waituntilterminated; StatusMsg: "Creating network adapter..."; Check: not AdapterExists('Burrow TAP')
; Interactive service instance. `create` fails harmlessly on upgrade; `config`
; then refreshes the binary path.
Filename: "{sys}\sc.exe"; Parameters: "create ""{#ServiceName}"" start= auto binPath= ""\""{app}\openvpn\bin\openvpnserv.exe\"" -instance interactive {#Instance}"" DisplayName= ""Burrow Interactive Service"""; Flags: runhidden waituntilterminated; StatusMsg: "Registering service..."
Filename: "{sys}\sc.exe"; Parameters: "config ""{#ServiceName}"" start= auto binPath= ""\""{app}\openvpn\bin\openvpnserv.exe\"" -instance interactive {#Instance}"""; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "description ""{#ServiceName}"" ""Lets Burrow configure the VPN tunnel without administrator rights."""; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "failure ""{#ServiceName}"" reset= 86400 actions= restart/5000/restart/5000/restart/30000"; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "start ""{#ServiceName}"""; Flags: runhidden waituntilterminated; StatusMsg: "Starting service..."
; Burrow helper service (WireGuard). Same create-or-reconfigure pattern.
Filename: "{sys}\sc.exe"; Parameters: "create ""{#HelperService}"" start= auto binPath= ""\""{#HelperExe}\"" /service"" DisplayName= ""Burrow Helper"""; Flags: runhidden waituntilterminated; StatusMsg: "Registering service..."
Filename: "{sys}\sc.exe"; Parameters: "config ""{#HelperService}"" start= auto binPath= ""\""{#HelperExe}\"" /service"""; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "description ""{#HelperService}"" ""Lets Burrow run WireGuard tunnels without administrator rights."""; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "failure ""{#HelperService}"" reset= 86400 actions= restart/5000/restart/5000/restart/30000"; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "start ""{#HelperService}"""; Flags: runhidden waituntilterminated; StatusMsg: "Starting service..."
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent runasoriginaluser
; In-app update: the app ran us with /SILENT /RELAUNCH=1 and quit, so start
; it again for the user who ran the update (not as administrator).
Filename: "{app}\{#AppExe}"; Flags: nowait runasoriginaluser; Check: ShouldRelaunch

[UninstallRun]
; The app first (it holds files open), then OpenVPN: while the service still
; runs it sees OpenVPN end and undoes routes, DNS and the block-outside-dns
; filters. Then stop and delete the service and the adapter.
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -NonInteractive -Command ""Get-Process burrow,openvpn -ErrorAction SilentlyContinue | Where-Object {{ $_.Path -like '{app}\*' } | Stop-Process -Force; Start-Sleep -Seconds 2"""; Flags: runhidden waituntilterminated; RunOnceId: "StopOpenVPN"
; WireGuard: stop and delete the tunnel service (removes its adapter and
; firewall rules), then the helper service; the WireGuardNT driver is
; removed when no other WireGuard adapters use it.
Filename: "{#HelperExe}"; Parameters: "/uninstall"; Flags: runhidden waituntilterminated skipifdoesntexist; RunOnceId: "WireGuardCleanup"
Filename: "{sys}\sc.exe"; Parameters: "stop ""{#HelperService}"""; Flags: runhidden waituntilterminated; RunOnceId: "StopHelper"
Filename: "{sys}\sc.exe"; Parameters: "delete ""{#HelperService}"""; Flags: runhidden waituntilterminated; RunOnceId: "DeleteHelper"
Filename: "{sys}\sc.exe"; Parameters: "stop ""{#ServiceName}"""; Flags: runhidden waituntilterminated; RunOnceId: "StopService"
Filename: "{sys}\sc.exe"; Parameters: "delete ""{#ServiceName}"""; Flags: runhidden waituntilterminated; RunOnceId: "DeleteService"
Filename: "{app}\openvpn\bin\tapctl.exe"; Parameters: "delete ""Burrow"""; Flags: runhidden waituntilterminated; RunOnceId: "DeleteAdapter"
Filename: "{app}\openvpn\bin\tapctl.exe"; Parameters: "delete ""Burrow TAP"""; Flags: runhidden waituntilterminated; RunOnceId: "DeleteTapAdapter"
; The ovpn-dco and TAP driver packages are left in the driver store on purpose: other
; OpenVPN installs may share it. Remove manually with `pnputil /delete-driver`.

[UninstallDelete]
Type: filesandordirs; Name: "{commonappdata}\Burrow"

[Code]
procedure StopBurrow();
var
  ResultCode: Integer;
begin
  // Close the app (closing its window only hides it in the tray, so Restart
  // Manager can't close it) and any OpenVPN started from our folder, so the
  // files can be replaced. OpenVPN first: while the service is still running
  // it sees the process end and undoes routes, DNS and WFP filters. Then stop
  // the service; [Run] reconfigures and starts it again.
  if DirExists(ExpandConstant('{app}')) then
  begin
    Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -NonInteractive -Command "Get-Process burrow,openvpn -ErrorAction SilentlyContinue | ' +
      'Where-Object { $_.Path -like ''' + ExpandConstant('{app}') + '\*'' } | Stop-Process -Force"',
      '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Sleep(2000);
  end;
  Exec(ExpandConstant('{sys}\sc.exe'), 'stop "{#ServiceName}"', '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
  // WireGuard: the tunnel service runs our helper exe, so take the tunnel
  // down (adapter, firewall rules) and stop the helper before replacing it.
  if FileExists(ExpandConstant('{#HelperExe}')) then
    Exec(ExpandConstant('{#HelperExe}'), '/cleanup', '', SW_HIDE,
      ewWaitUntilTerminated, ResultCode);
  Exec(ExpandConstant('{sys}\sc.exe'), 'stop "{#HelperService}"', '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
  Sleep(1000);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  StopBurrow();
  Result := '';
end;

// Windows 11 / Server 2022 and later (NetAdapterCx 2.1) get the matching
// ovpn-dco build; OpenVPN's MSI makes the same choice.
function UseDcoWin11(): Boolean;
var
  Version: TWindowsVersion;
begin
  GetWindowsVersionEx(Version);
  Result := Version.Build >= 20348;
end;

// True when a network adapter with this name already exists.
function AdapterExists(Name: String): Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoProfile -NonInteractive -Command "if (Get-NetAdapter -Name ''' + Name + ''' -IncludeHidden -ErrorAction SilentlyContinue) { exit 0 } else { exit 1 }"',
    '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

// /RELAUNCH=1 (passed by the in-app updater) starts the app after a silent
// install.
function ShouldRelaunch(): Boolean;
begin
  Result := ExpandConstant('{param:RELAUNCH|0}') = '1';
end;
