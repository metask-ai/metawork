!ifndef MUI_INCLUDED
  !error "MetaWork hooks require MUI2.nsh"
!endif
!ifdef MUI_INSERT
  !error "MetaWork GUIINIT must precede MUI_LANGUAGE"
!endif
!include FileFunc.nsh
; The installer's app_id, which names its uninstall entry and its folder under
; LocalAppData: the Native SDK takes it from app.zon's .id, and so do these
; hooks. A test fixture outside the repository defines it with /D.
; The first line of app.zon with an `.id` must be its top-level field: nothing
; but the four spaces of top-level indentation before it, and a value that
; names this product. Anything else stops the build.
!ifndef MW_APP_ID
  !searchparse /file "${__FILEDIR__}\..\..\app.zon" `` MW_APP_ID_INDENT `.id = "` MW_APP_ID `"`
  !if "${MW_APP_ID_INDENT}" != "    "
    !error "app.zon's first .id is not its top-level field"
  !endif
!endif
!searchparse /noerrors "|${MW_APP_ID}" `|com.metask.metawork` MW_APP_ID_TAIL
!ifndef MW_APP_ID_TAIL
  !error "app.zon .id is not a MetaWork app_id: ${MW_APP_ID}"
!endif
!define MW_SCRIPT "${__FILEDIR__}\migration.ps1"
!define MW_INNO "Software\Microsoft\Windows\CurrentVersion\Uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1"
!define MW_SDK "Software\Microsoft\Windows\CurrentVersion\Uninstall\${MW_APP_ID}"
!define MW_RECOVERY "Software\Metask\MetaWork\InnoMigration"
; The organization the code signing certificate names, as UAC, SmartScreen
; and file properties show it. The Native SDK writes app.zon's .publisher, the
; same text, into the uninstall entry and the executables' CompanyName; the
; identity retirement still checks an old uninstaller's signature against
; this. Change both with the certificate; a packaging test keeps them equal.
; HKCU\Software\Metask is the brand, not this.
!define MW_PUBLISHER "Hangzhou Yuan Renwu Technology Co., Ltd."
!define MUI_CUSTOMFUNCTION_GUIINIT MetaWorkSelectDirectory

Var MWOldRoot
Var MWRecoveryTarget
Var MWMigrating
Var MWMutex

LangString MWDirectory 1033 "Legacy installation found in a different directory. Specify /D=path to migrate."
LangString MWDirectory 2052 "检测到旧版安装在其他目录。请用 /D=路径 指定目标后重试。"
LangString MWPowerShell 1033 "Windows PowerShell could not start the migration script. Allow the system PowerShell to run it, then retry. Your legacy installation is intact."
LangString MWPowerShell 2052 "系统 Windows PowerShell 未能运行迁移脚本。请确认系统策略允许后重试。旧版安装已保留。"
LangString MWFailed 1033 "Migration could not finish. Check Windows PowerShell availability and the migration log in LocalAppData\${MW_APP_ID}."
LangString MWFailed 2052 "迁移未完成。请检查系统 Windows PowerShell 和 LocalAppData\${MW_APP_ID} 中的迁移日志。"

Function MetaWorkFindLegacy
  ReadRegStr $MWOldRoot HKCU "${MW_INNO}" "Inno Setup: App Path"
  ${If} $MWOldRoot == ""
    ReadRegStr $MWOldRoot HKCU "${MW_INNO}" "InstallLocation"
  ${EndIf}
  ${If} $MWOldRoot != ""
    ; Keep the registered path even when the directory has disappeared.
    ; Windows PowerShell validates both absolute registration values before cleanup.
    StrCpy $0 "$MWOldRoot" 1 -1
    ${If} $0 == "\"
      StrCpy $MWOldRoot "$MWOldRoot" -1
    ${EndIf}
  ${EndIf}
  ReadRegStr $MWRecoveryTarget HKCU "${MW_RECOVERY}" "Target"
  ${If} $MWOldRoot == ""
    ReadRegStr $0 HKCU "${MW_RECOVERY}" "Phase"
    ${If} $0 == "cleaning"
      ReadRegStr $MWOldRoot HKCU "${MW_RECOVERY}" "LegacyRoot"
    ${EndIf}
  ${EndIf}
FunctionEnd

Function MetaWorkSelectDirectory
  Call MetaWorkFindLegacy
  ${If} $INSTDIR != "$LOCALAPPDATA\Programs\MetaWork"
    Return
  ${EndIf}
  ; NSIS strips /D from $CMDLINE. Preserve even an explicit default path.
  System::Call 'kernel32::GetCommandLineW() p.r0'
  System::Call 'shlwapi::StrStrIW(p r0, w " /D=") p.r1'
  ${If} $1 != 0
    Return
  ${EndIf}
  ReadRegStr $0 HKCU "${MW_SDK}" "InstallLocation"
  ${If} $0 != ""
  ${AndIf} ${FileExists} "$0\app\native-install.json"
    Return
  ${EndIf}
  Call MetaWorkRetireSelectDirectory
  ${If} $INSTDIR != "$LOCALAPPDATA\Programs\MetaWork"
    Return
  ${EndIf}
  ${If} $MWRecoveryTarget != ""
    StrCpy $INSTDIR "$MWRecoveryTarget"
  ${ElseIf} $MWOldRoot != ""
  ${AndIf} ${FileExists} "$MWOldRoot\bin\metawork.exe"
    StrCpy $INSTDIR "$MWOldRoot"
  ${EndIf}
FunctionEnd

!macro MW_LOG_FUNCTION P
Function ${P}MetaWorkLog
  Exch $0
  Push $1
  CreateDirectory "$LOCALAPPDATA\${MW_APP_ID}"
  FileOpen $1 "$LOCALAPPDATA\${MW_APP_ID}\installer.log" a
  FileSeek $1 0 END
  FileWriteUTF16LE $1 "$0$\r$\n"
  FileClose $1
  Pop $1
  Pop $0
FunctionEnd
!macroend
!insertmacro MW_LOG_FUNCTION ""
!insertmacro MW_LOG_FUNCTION "un."

; Runs COMMAND, a Windows PowerShell command line, with nsExec. An installer
; started from PowerShell 7 inherits 7's PSModulePath, whose Utility module
; shadows Windows PowerShell's and loses Get-FileHash, so the child starts
; without the variable and Windows PowerShell builds its own. The
; installer's value is copied aside through a raw buffer, at any length, and
; put back for what the installer starts later, such as the app on the
; finish page. nsExec's result stays on the stack. Uses $R8 and $R9.
!macro MW_EXEC_WINDOWS_POWERSHELL COMMAND
  System::Alloc 65536
  Pop $R8
  System::Call 'kernel32::GetEnvironmentVariableW(w "PSModulePath", p R8, i 32768) i.R9'
  System::Call 'kernel32::SetEnvironmentVariableW(w "PSModulePath", p 0)'
  nsExec::Exec '${COMMAND}'
  ${If} $R9 != 0
    System::Call 'kernel32::SetEnvironmentVariableW(w "PSModulePath", p R8)'
  ${EndIf}
  System::Free $R8
!macroend

!include /CHARSET=UTF8 "${__FILEDIR__}\close-running.nsh"
; Shares MetaWorkLog, the close functions, MWPowerShell, MWRunning and
; MetaWorkMigrationFailed with the Inno migration below.
!include /CHARSET=UTF8 "${__FILEDIR__}\identity-retire.nsh"

Function MetaWorkMigrationFailed
  Push "$(MWFailed)"
  Call MetaWorkLog
  DetailPrint "$(MWFailed)"
  MessageBox MB_ICONSTOP|MB_OK "$(MWFailed)" /SD IDOK
  SetErrorLevel 1
  Quit
FunctionEnd

!macro NATIVE_HOOK_PREINSTALL
  ; First: the old NSIS uninstaller deletes MW_RECOVERY, which the Inno
  ; migration below writes before it removes anything.
  Call MetaWorkRetirePreinstall
  Call MetaWorkFindLegacy
  ${If} $MWOldRoot == ""
    EnumRegValue $0 HKCU "${MW_INNO}" 0
    ${If} $0 != ""
      Call MetaWorkMigrationFailed
    ${EndIf}
  ${EndIf}
  ${If} $MWOldRoot != ""
  ${OrIf} $MWRecoveryTarget != ""
    System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\MetaWork-InnoMigration") p.r0 ?e'
    Pop $1
    StrCpy $MWMutex $0
    ${If} $MWMutex == 0
    ${OrIf} $1 == 183
      Call MetaWorkMigrationFailed
    ${EndIf}
    StrCpy $MWMigrating 1
    ${If} ${Silent}
    ${AndIf} $NativeCommandLineDir == ""
      ${If} $MWOldRoot != ""
      ${AndIf} $MWOldRoot != $INSTDIR
        Goto mw_need_dir
      ${EndIf}
      ${If} $MWRecoveryTarget != ""
      ${AndIf} $MWRecoveryTarget != $INSTDIR
        mw_need_dir:
        Push "$(MWDirectory)"
        Call MetaWorkLog
        DetailPrint "$(MWDirectory)"
        SetErrorLevel 1
        Quit
      ${EndIf}
    ${EndIf}
    ${If} $MWOldRoot != ""
      InitPluginsDir
      File "/oname=$PLUGINSDIR\migration.ps1" "${MW_SCRIPT}"
      mw_retry:
      Delete "$PLUGINSDIR\migration.started"
      Delete "$PLUGINSDIR\migration.ready"
      ; Inno-era payloads ran as the identity identity-retire.nsh retires.
      !insertmacro MW_EXEC_WINDOWS_POWERSHELL '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$PLUGINSDIR\migration.ps1" -Target "$INSTDIR" -AppId "${MW_APP_ID}" -InnoAppId "${MW_LEGACY_ID}"'
      Pop $0
      ${If} $0 == "error"
      ${OrIfNot} ${FileExists} "$PLUGINSDIR\migration.started"
        Push "$(MWPowerShell)"
        Call MetaWorkLog
        MessageBox MB_ICONSTOP|MB_OK "$(MWPowerShell)" /SD IDOK
        SetErrorLevel 1
        Quit
      ${EndIf}
      ${If} $0 == 2
        IfSilent mw_in_use
        ; The script has validated the registered root. Its busy check also
        ; protects the old profile, which can be held from outside bin.
        StrCpy $MWProcessPrefix "$MWOldRoot\bin\"
        Call MetaWorkCheckRunning
        ${If} $MWFound != 0
          Call MetaWorkCloseRunning
          Goto mw_retry
        ${EndIf}
        Push "Migration still reports the legacy installation in use."
        Call MetaWorkLog
        MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MWRunning)" IDRETRY mw_retry
        Push "User cancelled migration."
        Call MetaWorkLog
        mw_in_use:
        SetErrorLevel 2
        Quit
      ${EndIf}
      ${If} $0 != 0
      ${OrIfNot} ${FileExists} "$PLUGINSDIR\migration.ready"
        Call MetaWorkMigrationFailed
      ${EndIf}
    ${EndIf}
  ${EndIf}
!macroend

Function MetaWorkRestoreShortcut
  ClearErrors
  ExecWait '"$PLUGINSDIR\native-setup-helper.exe" --installer-helper shortcut "$INSTDIR" "$R0"' $0
  IfErrors 0 +2
    Call MetaWorkMigrationFailed
  ${If} $0 != 0
    Call MetaWorkMigrationFailed
  ${EndIf}
FunctionEnd

!macro NATIVE_HOOK_POSTINSTALL
  ${If} $MWMigrating == 1
    ReadRegDWORD $1 HKCU "${MW_RECOVERY}" "Desktop"
    ${If} $1 == 1
      StrCpy $R0 "$DESKTOP\MetaWork.lnk"
      Call MetaWorkRestoreShortcut
      WriteRegStr HKCU "${MW_SDK}" "NativeSdkDesktopShortcut" "$R0"
    ${EndIf}
    StrCpy $2 0
    mw_pin:
    EnumRegValue $3 HKCU "${MW_RECOVERY}\Pins" $2
    ${If} $3 != ""
      ${GetFileName} "$3" $4
      ${GetFileExt} "$3" $5
      ${If} $3 == $4
      ${AndIf} $5 == "lnk"
        StrCpy $R0 "$APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\$3"
        ${If} ${FileExists} "$R0"
          Call MetaWorkRestoreShortcut
        ${EndIf}
      ${EndIf}
      IntOp $2 $2 + 1
      Goto mw_pin
    ${EndIf}
    DeleteRegKey HKCU "${MW_RECOVERY}"
  ${EndIf}
  Call MetaWorkRetirePostinstall
!macroend

!macro NATIVE_HOOK_POSTUNINSTALL
  DeleteRegKey HKCU "${MW_RECOVERY}"
!macroend
