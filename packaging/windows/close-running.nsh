!include WinMessages.nsh

!define MUI_PAGE_CUSTOMFUNCTION_LEAVE MetaWorkCloseSdkApp
!define MUI_CUSTOMFUNCTION_UNGUIINIT un.MetaWorkCloseSdkApp

LangString MWConfirmClose 1033 "MetaWork needs to close before you can continue. Click OK to close it and stop any tasks in progress, or Cancel to exit setup."
LangString MWConfirmClose 2052 "需要先关闭 MetaWork 才能继续。点击“确定”将关闭 MetaWork 并停止正在进行的任务，点击“取消”将退出向导。"
LangString MWClosing 1033 "Closing MetaWork. Please wait…"
LangString MWClosing 2052 "正在关闭 MetaWork，请稍候…"
LangString MWRunning 1033 "Please exit MetaWork from the system tray, then click Retry."
LangString MWRunning 2052 "请从系统托盘退出 MetaWork，然后点重试。"

!define /math MW_MAX_PATH_CHARS ${NSIS_MAX_STRLEN} - 1

Var MWProcessPrefix ; includes the trailing backslash
Var MWAction        ; check, close or force
Var MWFound         ; 0, 1, or "error" if enumeration failed

!macro MW_CLOSE_FUNCTIONS P
; $4 is a PID whose process handle is held by the caller. Hidden SDK main
; windows are still top-level windows. Execution hosts have no such window.
Function ${P}MetaWorkEndSession
  StrCpy $R0 0
  ${Do}
    FindWindow $R0 "NativeSdkWindowsHost" "" 0 $R0
    ${If} $R0 == 0
      Return
    ${EndIf}
    System::Call 'user32::GetWindowThreadProcessId(p R0, *i .R1)'
  ${LoopUntil} $R1 == $4
  ; SMTO_ABORTIFHUNG, ENDSESSION_CLOSEAPP. Only confirm an answered query.
  System::Call 'user32::SendMessageTimeoutW(p R0, i ${WM_QUERYENDSESSION}, p 0, p 1, i 2, i 1000, *p .R1) p.R2'
  Push "WM_QUERYENDSESSION pid=$4 sent=$R2 reply=$R1"
  Call ${P}MetaWorkLog
  ${If} $R2 != 0
  ${AndIf} $R1 != 0
    System::Call 'user32::GetWindowThreadProcessId(p R0, *i .R1)'
    ${If} $R1 == $4
      System::Call 'user32::SendMessageTimeoutW(p R0, i ${WM_ENDSESSION}, p 1, p 1, i 2, i 1000, p 0) p.R2'
      Push "WM_ENDSESSION pid=$4 sent=$R2"
      Call ${P}MetaWorkLog
    ${EndIf}
  ${EndIf}
FunctionEnd

; Like the SDK launcher, enumerate PIDs and identify accessible processes by
; image path. Query and terminate on the same handle so PID reuse is harmless.
Function ${P}MetaWorkScan
  System::Store S
  StrCpy $8 $MWProcessPrefix
  StrLen $9 $8
  ; A truncated prefix could include sibling directories. Leave this case
  ; to the existing SDK or migration guard.
  ${If} $9 >= ${MW_MAX_PATH_CHARS}
    Push "Process prefix at NSIS string limit. Deferring to existing check."
    Call ${P}MetaWorkLog
    StrCpy $MWFound 0
    Goto done
  ${EndIf}

  StrCpy $MWFound error
  StrCpy $0 16384
  ${Do}
    System::Alloc $0
    Pop $1
    ${If} $1 == 0
      Goto done
    ${EndIf}
    System::Call 'kernel32::K32EnumProcesses(p r1, i r0, *i .r2) i.r3'
    ${If} $3 == 0
      Goto free_pids
    ${EndIf}
    ${If} $2 < $0
      ${ExitDo}
    ${EndIf}
    System::Free $1
    IntOp $0 $0 * 2
  ${Loop}

  System::StrAlloc 32768
  Pop $7
  ${If} $7 == 0
    Goto free_pids
  ${EndIf}
  StrCpy $MWFound 0
  StrCpy $3 $1 ; next DWORD in the PID array
  System::Call 'kernel32::GetCurrentProcessId() i.R3'
  StrCpy $R4 0x1000 ; PROCESS_QUERY_LIMITED_INFORMATION
  ${If} $MWAction == force
    IntOp $R4 $R4 | 1 ; PROCESS_TERMINATE
  ${EndIf}
  ${DoWhile} $2 > 0
    System::Call '*$3(i .r4)'
    IntPtrOp $3 $3 + 4
    IntOp $2 $2 - 4
    ${If} $4 == $R3
      ${Continue}
    ${EndIf}
    System::Call 'kernel32::OpenProcess(i R4, i 0, i r4) p.r5'
    ${If} $5 == 0
      ${Continue}
    ${EndIf}
    System::Call 'kernel32::QueryFullProcessImageNameW(p r5, i 0, p r7, *i 32768 R5) i.r6'
    ${If} $6 != 0
    ${AndIf} $R5 >= $9
      System::Call 'kernel32::CompareStringOrdinal(p r7, i r9, w r8, i r9, i 1) i.r6'
      ${If} $6 == 2 ; CSTR_EQUAL
        StrCpy $MWFound 1
        ${If} $MWAction == close
          Call ${P}MetaWorkEndSession
        ${ElseIf} $MWAction == force
          System::Call 'kernel32::TerminateProcess(p r5, i 1) i.r6'
          Push "TerminateProcess pid=$4 result=$6"
          Call ${P}MetaWorkLog
        ${EndIf}
      ${EndIf}
    ${EndIf}
    System::Call 'kernel32::CloseHandle(p r5)'
    ${If} $MWAction == check
    ${AndIf} $MWFound == 1
      ${ExitDo}
    ${EndIf}
  ${Loop}
  System::Free $7
  free_pids:
  System::Free $1
  done:
  System::Store L
FunctionEnd

; $0 is the timeout in milliseconds. Re-scan rather than just waiting on
; the UI process: execution hosts may outlive it or start during shutdown.
Function ${P}MetaWorkWait
  StrCpy $MWAction check
  System::Call 'kernel32::GetTickCount() i.r1'
  ${Do}
    Call ${P}MetaWorkScan
    ${If} $MWFound != 1
      Return
    ${EndIf}
    Sleep 250
    System::Call 'kernel32::GetTickCount() i.r2'
    IntOp $2 $2 - $1
  ${LoopUntil} $2 >= $0
FunctionEnd

Function ${P}MetaWorkCheckRunning
  StrCpy $MWAction check
  Call ${P}MetaWorkScan
  Push "Checking $MWProcessPrefix for running processes: $MWFound"
  Call ${P}MetaWorkLog
FunctionEnd

; MWFound is the result of the initial directory check.
Function ${P}MetaWorkCloseRunning
  System::Store S
  close:
  ${If} $MWFound == 0
    Goto done
  ${ElseIf} $MWFound == error
    Goto retry
  ${EndIf}
  MessageBox MB_OKCANCEL|MB_ICONEXCLAMATION "$(MWConfirmClose)" IDCANCEL cancel
  Banner::show /set 76 "MetaWork" "$(MWClosing)"
  Push "User confirmed shutdown. Requesting a normal exit."
  Call ${P}MetaWorkLog
  StrCpy $MWAction close
  Call ${P}MetaWorkScan
  StrCpy $0 15000
  Call ${P}MetaWorkWait
  ${If} $MWFound == 1
    Push "Grace period expired. Forcing remaining processes to exit."
    Call ${P}MetaWorkLog
    StrCpy $MWAction force
    Call ${P}MetaWorkScan
    StrCpy $0 2000
    Call ${P}MetaWorkWait
  ${EndIf}
  Banner::destroy
  Push "Shutdown check for $MWProcessPrefix: $MWFound"
  Call ${P}MetaWorkLog
  ${If} $MWFound == 0
    Goto done
  ${EndIf}
  retry:
  Push "$(MWRunning)"
  Call ${P}MetaWorkLog
  MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MWRunning)" IDCANCEL cancel
  Call ${P}MetaWorkCheckRunning
  Goto close
  cancel:
  Push "User cancelled setup."
  Call ${P}MetaWorkLog
  SetErrorLevel 2
  Quit
  done:
  System::Store L
FunctionEnd

Function ${P}MetaWorkCloseSdkApp
  ${IfNot} ${Silent}
    !if "${P}" == ""
      ; Leaving the welcome page, before the directory page checks the folder.
      ; It explains itself first, then closes the old installation if it runs.
      Call MetaWorkRetireWelcomeLeave
    !endif
    StrCpy $MWProcessPrefix "$INSTDIR\app\"
    Call ${P}MetaWorkCheckRunning
    Call ${P}MetaWorkCloseRunning
  ${EndIf}
FunctionEnd
!macroend

!insertmacro MW_CLOSE_FUNCTIONS ""
!insertmacro MW_CLOSE_FUNCTIONS "un."
