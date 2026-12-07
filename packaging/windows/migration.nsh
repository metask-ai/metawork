!ifndef MUI_INCLUDED
  !error "MetaWork hooks require MUI2.nsh"
!endif
!ifdef MUI_INSERT
  !error "MetaWork GUIINIT must precede MUI_LANGUAGE"
!endif
!include FileFunc.nsh
!define MW_SCRIPT "${__FILEDIR__}/migration.ps1"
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
LangString MWFailed 1033 "Migration could not finish. Check Windows PowerShell availability and the migration log in LocalAppData\com.metask.metawork.dev."
LangString MWFailed 2052 "迁移未完成。请检查系统 Windows PowerShell 和 LocalAppData\com.metask.metawork.dev 中的迁移日志。"

Function MetaWorkFindLegacy
  ReadRegStr $MWOldRoot HKCU "${MW_INNO}" "Inno Setup: App Path"
  ${If} $MWOldRoot == ""
    ReadRegStr $MWOldRoot HKCU "${MW_INNO}" "InstallLocation"
  ${EndIf}
  ${If} $MWOldRoot != ""
    GetFullPathName $MWOldRoot "$MWOldRoot"
  ${EndIf}
  ReadRegStr $MWRecoveryTarget HKCU "${MW_RECOVERY}" "Target"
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

Function MetaWorkMigrationFailed
  DetailPrint "$(MWFailed)"
  MessageBox MB_ICONSTOP|MB_OK "$(MWFailed)" /SD IDOK
  SetErrorLevel 1
  Quit
FunctionEnd

!macro NATIVE_HOOK_PREINSTALL
  Call MetaWorkFindLegacy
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
        DetailPrint "$(MWDirectory)"
        SetErrorLevel 1
        Quit
      ${EndIf}
    ${EndIf}
    ${If} $MWOldRoot != ""
      InitPluginsDir
      File "/oname=$PLUGINSDIR\migration.ps1" "${MW_SCRIPT}"
      mw_retry:
      ClearErrors
      ExecWait '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$PLUGINSDIR\migration.ps1" -Target "$INSTDIR"' $0
      IfErrors mw_failed
      ${If} $0 == 2
        IfSilent mw_in_use
        MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MWRunning)" IDRETRY mw_retry
        mw_in_use:
        SetErrorLevel 2
        Quit
      ${EndIf}
      ${If} $0 != 0
      ${OrIfNot} ${FileExists} "$PLUGINSDIR\migration.ready"
        mw_failed:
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
