!ifndef MUI_INCLUDED
  !error "MetaWork hooks require MUI2.nsh"
!endif
!ifdef MUI_INSERT
  !error "MetaWork GUIINIT must precede MUI_LANGUAGE"
!endif
!include FileFunc.nsh
!define MW_SCRIPT "${__FILEDIR__}\migration.ps1"
!define MW_INNO "Software\Microsoft\Windows\CurrentVersion\Uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1"
!define MW_SDK "Software\Microsoft\Windows\CurrentVersion\Uninstall\com.metask.metawork.dev"
!define MW_RECOVERY "Software\Metask\MetaWork\InnoMigration"
!define MUI_CUSTOMFUNCTION_GUIINIT MetaWorkSelectDirectory

Var MWOldRoot
Var MWRecoveryTarget
Var MWMigrating
Var MWMutex

LangString MWRunning 1033 "Please exit MetaWork from the system tray, then click Retry."
LangString MWRunning 2052 "请从系统托盘退出 MetaWork，然后点重试。"
LangString MWDirectory 1033 "Legacy installation found in a different directory. Specify /D=path to migrate."
LangString MWDirectory 2052 "检测到旧版安装在其他目录。请用 /D=路径 指定目标后重试。"
LangString MWPowerShell 1033 "Windows PowerShell could not start the migration script. Allow the system PowerShell to run it, then retry. Your legacy installation is intact."
LangString MWPowerShell 2052 "系统 Windows PowerShell 未能运行迁移脚本。请确认系统策略允许后重试。旧版安装已保留。"
LangString MWFailed 1033 "Migration could not finish. Check Windows PowerShell availability and the migration log in LocalAppData\com.metask.metawork.dev."
LangString MWFailed 2052 "迁移未完成。请检查系统 Windows PowerShell 和 LocalAppData\com.metask.metawork.dev 中的迁移日志。"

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
  ${If} $MWRecoveryTarget != ""
    StrCpy $INSTDIR "$MWRecoveryTarget"
  ${ElseIf} $MWOldRoot != ""
  ${AndIf} ${FileExists} "$MWOldRoot\bin\metawork.exe"
    StrCpy $INSTDIR "$MWOldRoot"
  ${EndIf}
FunctionEnd

Function MetaWorkLog
  Exch $0
  Push $1
  CreateDirectory "$LOCALAPPDATA\com.metask.metawork.dev"
  FileOpen $1 "$LOCALAPPDATA\com.metask.metawork.dev\installer.log" a
  FileSeek $1 0 END
  FileWriteUTF16LE $1 "$0$\r$\n"
  FileClose $1
  Pop $1
  Pop $0
FunctionEnd

Function MetaWorkMigrationFailed
  Push "$(MWFailed)"
  Call MetaWorkLog
  DetailPrint "$(MWFailed)"
  MessageBox MB_ICONSTOP|MB_OK "$(MWFailed)" /SD IDOK
  SetErrorLevel 1
  Quit
FunctionEnd

!macro NATIVE_HOOK_PREINSTALL
  Call MetaWorkFindLegacy
  ; SDK rewrites these whole directories. Preserve a user's unrelated tree
  ; if the chosen destination is not already an SDK installation.
  ${IfNot} ${FileExists} "$INSTDIR\app\native-install.json"
    ${If} ${FileExists} "$INSTDIR\app\*.*"
    ${OrIf} ${FileExists} "$INSTDIR\app.next\*.*"
    ${OrIf} ${FileExists} "$INSTDIR\app.prev\*.*"
      MessageBox MB_ICONSTOP|MB_OK "$(native_folder_holds_other)" /SD IDOK
      SetErrorLevel 1
      Quit
    ${EndIf}
  ${EndIf}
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
      ClearErrors
      ExecWait '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$PLUGINSDIR\migration.ps1" -Target "$INSTDIR"' $0
      IfErrors mw_ps_unavailable
      ${IfNot} ${FileExists} "$PLUGINSDIR\migration.started"
        mw_ps_unavailable:
        Push "$(MWPowerShell)"
        Call MetaWorkLog
        MessageBox MB_ICONSTOP|MB_OK "$(MWPowerShell)" /SD IDOK
        SetErrorLevel 1
        Quit
      ${EndIf}
      ${If} $0 == 2
        IfSilent mw_in_use
        MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MWRunning)" IDRETRY mw_retry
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
!macroend

!macro NATIVE_HOOK_POSTUNINSTALL
  DeleteRegKey HKCU "${MW_RECOVERY}"
!macroend
