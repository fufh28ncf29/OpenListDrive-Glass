; OpenList Drive for Windows — Inno Setup 6 Installer Script
; Per-user installation by default (NO paid code-signing certificate or admin UAC required!).
; On uninstall, executes `OpenListDrive.exe --uninstall-cleanup` to cleanly unregister:
;   - Cloud Files API Sync Roots (preserving all local user files!)
;   - Explorer HKCU context menus
;   - Windows Auto-Start registry key
; NEVER deletes user personal data or unuploaded files!

#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef AppArch
  #define AppArch "x64"
#endif
#ifndef PublishDir
  #define PublishDir "..\..\dist\win-x64\app"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist\win-x64"
#endif

[Setup]
AppId={{8F61D09C-3E1B-4C84-A6D9-27C9E1B5C3A1}
AppName=OpenList Drive
AppVersion={#AppVersion}
AppPublisher=OpenList Drive Contributors
AppPublisherURL=https://github.com/fufh28ncf29/OpenListDrive
AppSupportURL=https://github.com/fufh28ncf29/OpenListDrive/issues
DefaultDirName={localappdata}\Programs\OpenListDrive
DefaultGroupName=OpenList Drive
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=OpenListDrive-{#AppVersion}-win-{#AppArch}-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
LicenseFile=..\..\LICENSE
SetupIconFile=..\src\OpenListDrive.App\Assets\OpenListDrive.ico
UninstallDisplayIcon={app}\OpenListDrive.exe
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut for OpenList Drive"; GroupDescription: "Additional shortcuts:"
Name: "autostart"; Description: "Launch OpenList Drive silently to system tray on Windows sign-in"; GroupDescription: "Startup:"

[Files]
Source: "{#PublishDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\THIRD_PARTY_NOTICES.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\OpenList Drive"; Filename: "{app}\OpenListDrive.exe"
Name: "{autodesktop}\OpenList Drive"; Filename: "{app}\OpenListDrive.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "OpenListDrive"; ValueData: """{app}\OpenListDrive.exe"" --background"; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\OpenListDrive.exe"; Description: "Launch OpenList Drive now"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{app}\OpenListDrive.exe"; Parameters: "--uninstall-cleanup"; Flags: runhidden; RunOnceId: "OpenListDriveCleanup"
