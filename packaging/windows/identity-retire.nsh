; Transition T2, registered as 正式版身份：安装器退役旧安装 in
; docs/transition-compatibility.md: the release-identity installer retires the
; installation that installers of the retired identity left (every NSIS
; release before <V> installed as com.metask.metawork.dev), so it replaces
; that installation where it is instead of installing a second MetaWork
; beside it. The Native SDK recognizes only its own app_id's installation and
; refuses a folder that holds another one's image (gap G1), so the retirement
; runs before its folder check: when the welcome page is left in an
; interactive install, and in PREINSTALL for a silent install whose /D= names
; another folder. A package that still is the retired identity compiles none
; of it.
; Remove when: 90 days have passed since <V>, the release that switches
; to the release identity, and at least two public releases have shipped
; after it.
; Upgrading from 0.3.x after removal: install the last release before the
; removal and open it once first.
; Remove together: this file and identity-retire.ps1; the !include and the
; Call MetaWorkRetire* lines in migration.nsh (GUIINIT, PREINSTALL,
; POSTINSTALL) and close-running.nsh (welcome page); migration.nsh passes
; MW_LEGACY_ID to the Inno migration as the identity Inno-era payloads ran
; as, so spell it there if that migration is still present;
; scripts/ci/windows-identity-retire.ps1, its workflow step and its line in
; scripts/classify-ci-inputs.mjs; scripts/packaging-identity-retire.test.mjs;
; the T2 guard entries in scripts/architecture-boundaries.test.mjs; the entry
; in docs/transition-compatibility.md and the 0.3.x section of
; docs/windows-distribution.md.
; Left on users' machines after removal: %LOCALAPPDATA%\com.metask.metawork.dev
; (the old WebView2 profile and window state, which are copied and never
; moved, and the Native SDK's old logs), and
; HKCU\Software\Metask\MetaWork\IdentityMigration where an installer stopped
; before restoring the shortcuts.

!ifndef MW_SDK
  !error "identity-retire.nsh belongs to migration.nsh"
!endif
!ifndef MW_PUBLISHER
  !error "identity-retire.nsh belongs to migration.nsh"
!endif
!define MW_LEGACY_ID "com.metask.metawork.dev"
!define MW_LEGACY_SDK "Software\Microsoft\Windows\CurrentVersion\Uninstall\${MW_LEGACY_ID}"
!define MW_RETIRE_RECOVERY "Software\Metask\MetaWork\IdentityMigration"

!if "${MW_APP_ID}" == "${MW_LEGACY_ID}"
; This package is the identity it would retire: the Native SDK upgrades that
; installation as its own.
Function MetaWorkRetireSelectDirectory
FunctionEnd
Function MetaWorkRetireWelcomeLeave
FunctionEnd
Function MetaWorkRetirePreinstall
FunctionEnd
Function MetaWorkRetirePostinstall
FunctionEnd
!else

LangString MWRetireNotice 1033 "Setup will first remove the earlier MetaWork program. Your data and settings are kept. If setup stops before it finishes, run it again to install MetaWork."
LangString MWRetireNotice 2052 "安装程序将先移除旧版 MetaWork 程序，数据和设置都会保留。如果安装中途停止，重新运行安装程序即可装上新版。"
LangString MWRetiring 1033 "Removing the earlier MetaWork program. Please wait…"
LangString MWRetiring 2052 "正在移除旧版 MetaWork 程序，请稍候…"

Var MWRetirePending ; 1 while an old installation, or a retirement that stopped partway, is there
Var MWRetireRoot    ; its folder, or where the last retirement found it
Var MWRetireMutex

Function MetaWorkRetireFind
  StrCpy $MWRetirePending 0
  EnumRegValue $0 HKCU "${MW_LEGACY_SDK}" 0
  ReadRegStr $1 HKCU "${MW_RETIRE_RECOVERY}" "Phase"
  ${If} $0 != ""
    StrCpy $MWRetirePending 1
    ReadRegStr $MWRetireRoot HKCU "${MW_LEGACY_SDK}" "InstallLocation"
  ${Else}
    ${If} $1 == "cleaning"
      StrCpy $MWRetirePending 1
    ${EndIf}
    ReadRegStr $MWRetireRoot HKCU "${MW_RETIRE_RECOVERY}" "LegacyRoot"
  ${EndIf}
  StrCpy $0 $MWRetireRoot 1 -1
  ${If} $0 == "\"
    StrCpy $MWRetireRoot $MWRetireRoot -1
  ${EndIf}
FunctionEnd

; GUIINIT: the directory page starts at the old installation's folder, so one
; the user placed elsewhere (D:\MetaWork) stays there: a registered folder
; only while its image is the retired identity's, as the Native SDK judges it,
; or the folder an earlier retirement emptied. Nothing changes yet.
Function MetaWorkRetireSelectDirectory
  Call MetaWorkRetireFind
  ${If} $MWRetireRoot == ""
    Return
  ${EndIf}
  EnumRegValue $0 HKCU "${MW_LEGACY_SDK}" 0
  ${If} $0 != ""
    ${IfNot} ${FileExists} "$MWRetireRoot\app\native-install.json"
      Return
    ${EndIf}
    ; The helper's third argument is the list of this package's files that
    ; the Native SDK extracts in .onInit; it reads it only for an app\ that
    ; has no native-install.json, and a call without it is refused (exit 3).
    ClearErrors
    ExecWait '"$PLUGINSDIR\native-setup-helper.exe" --installer-helper owner "$MWRetireRoot" "${MW_LEGACY_ID}" "$PLUGINSDIR\native-image.files"' $0
    ${If} ${Errors}
    ${OrIf} $0 != 0
      Return
    ${EndIf}
  ${EndIf}
  StrCpy $INSTDIR $MWRetireRoot
FunctionEnd

; Leaving the welcome page (the installer's copy only): before the directory
; page's folder check would refuse the old installation's folder.
Function MetaWorkRetireWelcomeLeave
  Call MetaWorkRetireFind
  ${If} $MWRetirePending != 1
    Return
  ${EndIf}
  MessageBox MB_OKCANCEL|MB_ICONINFORMATION "$(MWRetireNotice)" IDOK mw_retire_confirmed
  Abort
  mw_retire_confirmed:
  Call MetaWorkRetireRun
FunctionEnd

; A silent install reaches here only when /D= names a folder other than the
; old installation's; an interactive one has retired it already.
Function MetaWorkRetirePreinstall
  Call MetaWorkRetireFind
  ${If} $MWRetirePending == 1
    Call MetaWorkRetireRun
  ${EndIf}
FunctionEnd

; Runs identity-retire.ps1 until it has retired the old installation, or
; quits: with 2 while that installation runs and cannot be closed, with 1 on
; any other failure. An installer never continues while it is still there.
; The worker answers 2 only for a folder it has shown to be the old
; installation's, so only such a folder's processes are closed here.
Function MetaWorkRetireRun
  ${If} $MWRetireMutex == ""
    System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\MetaWork-IdentityRetire") p.r0 ?e'
    Pop $1
    ${If} $0 == 0
    ${OrIf} $1 == 183
      Call MetaWorkMigrationFailed
    ${EndIf}
    StrCpy $MWRetireMutex $0
  ${EndIf}
  InitPluginsDir
  File "/oname=$PLUGINSDIR\identity-retire.ps1" "${__FILEDIR__}\identity-retire.ps1"
  mw_retire_retry:
  Delete "$PLUGINSDIR\identity-retire.started"
  Delete "$PLUGINSDIR\identity-retire.ready"
  ${IfNot} ${Silent}
    Banner::show /set 76 "MetaWork" "$(MWRetiring)"
  ${EndIf}
  !insertmacro MW_EXEC_WINDOWS_POWERSHELL '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$PLUGINSDIR\identity-retire.ps1" -AppId "${MW_APP_ID}" -LegacyId "${MW_LEGACY_ID}" -Publisher "${MW_PUBLISHER}"'
  Pop $0
  ${IfNot} ${Silent}
    Banner::destroy
  ${EndIf}
  Push "Retiring the ${MW_LEGACY_ID} installation exited $0."
  Call MetaWorkLog
  ${If} $0 == "error"
  ${OrIfNot} ${FileExists} "$PLUGINSDIR\identity-retire.started"
    Push "$(MWPowerShell)"
    Call MetaWorkLog
    MessageBox MB_ICONSTOP|MB_OK "$(MWPowerShell)" /SD IDOK
    SetErrorLevel 1
    Quit
  ${EndIf}
  ${If} $0 == 2
    IfSilent mw_retire_in_use
    ${If} $MWRetireRoot != ""
      StrCpy $MWProcessPrefix "$MWRetireRoot\"
      Call MetaWorkCheckRunning
      ${If} $MWFound != 0
        Call MetaWorkCloseRunning
        Goto mw_retire_retry
      ${EndIf}
    ${EndIf}
    MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MWRunning)" IDRETRY mw_retire_retry
    Push "User cancelled the retirement."
    Call MetaWorkLog
    mw_retire_in_use:
    SetErrorLevel 2
    Quit
  ${EndIf}
  ${If} $0 != 0
  ${OrIfNot} ${FileExists} "$PLUGINSDIR\identity-retire.ready"
    Call MetaWorkMigrationFailed
  ${EndIf}
FunctionEnd

; $R0: the shortcut to write to this installation, with its AppUserModelID.
Function MetaWorkRetireShortcut
  ClearErrors
  ExecWait '"$PLUGINSDIR\native-setup-helper.exe" --installer-helper shortcut "$INSTDIR" "$R0"' $0
  ${If} ${Errors}
  ${OrIf} $0 != 0
    Call MetaWorkMigrationFailed
  ${EndIf}
FunctionEnd

; POSTINSTALL: the desktop shortcut the old uninstaller deleted comes back,
; and the taskbar pins it left behind start this installation under its own
; AppUserModelID. A retirement that finished in an earlier run, which then
; stopped, is completed here too.
Function MetaWorkRetirePostinstall
  ReadRegStr $0 HKCU "${MW_RETIRE_RECOVERY}" "Phase"
  ${If} $0 != "shortcuts"
    Return
  ${EndIf}
  ReadRegStr $1 HKCU "${MW_RETIRE_RECOVERY}" "DesktopLink"
  ${GetFileName} "$1" $2
  ${GetFileExt} "$1" $3
  ${If} $1 != ""
  ${AndIf} $1 == $2
  ${AndIf} $3 == "lnk"
    StrCpy $R0 "$DESKTOP\$1"
    Call MetaWorkRetireShortcut
    WriteRegStr SHCTX "${MW_SDK}" "NativeSdkDesktopShortcut" "$R0"
  ${EndIf}
  StrCpy $2 0
  mw_retire_pin:
  EnumRegValue $3 HKCU "${MW_RETIRE_RECOVERY}\Pins" $2
  ${If} $3 != ""
    ${GetFileName} "$3" $4
    ${GetFileExt} "$3" $5
    ${If} $3 == $4
    ${AndIf} $5 == "lnk"
      StrCpy $R0 "$APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\$3"
      ${If} ${FileExists} "$R0"
        Call MetaWorkRetireShortcut
      ${EndIf}
    ${EndIf}
    IntOp $2 $2 + 1
    Goto mw_retire_pin
  ${EndIf}
  DeleteRegKey HKCU "${MW_RETIRE_RECOVERY}"
FunctionEnd
!endif
