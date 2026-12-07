Unicode true
Name "Migration preflight test"
OutFile "preflight.exe"
RequestExecutionLevel user
!include LogicLib.nsh
!ifdef EARLY
  !include migration.nsh
!endif
!include MUI2.nsh
!ifndef LATE
  !include migration.nsh
!endif
Var NativeCommandLineDir
Function .onInit
  StrCpy $NativeCommandLineDir $INSTDIR
  SetRegView 64
FunctionEnd
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "SimpChinese"
!ifdef LATE
  !include migration.nsh
!endif
Section
  !insertmacro NATIVE_HOOK_PREINSTALL
SectionEnd
