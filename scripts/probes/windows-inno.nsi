Unicode true
Name "Uninstall wait probe"
OutFile "wait-probe.exe"
RequestExecutionLevel user
SilentInstall silent
Section
  SetRegView 64
  ReadEnvStr $0 "PROBE_ROOT"
  ReadEnvStr $1 "RUNNER_TEMP"
  System::Call 'kernel32::GetTickCount()i.r2'
  ClearErrors
  ExecWait '"$0\unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG="$1\inno-uninstall.log"' $3
  IfErrors 0 +2
    StrCpy $3 "launch-error"
  System::Call 'kernel32::GetTickCount()i.r4'
  IntOp $4 $4 - $2
  ReadRegStr $5 HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1" "DisplayName"
  ReadRegStr $6 HKCU "Software\Classes\metawork\shell\open\command" ""
  StrCpy $7 "absent"
  IfFileExists "$0\bin\metawork.exe" 0 +2
    StrCpy $7 "present"
  FileOpen $8 "$1\wait-result.txt" w
  FileWrite $8 "ExecWaitMs=$4 exit=$3 display=[$5] scheme=[$6] binary=$7"
  FileClose $8
SectionEnd
