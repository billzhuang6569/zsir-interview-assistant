@echo off
setlocal
cd /d "%~dp0"
if /I "%VSCMD_ARG_TGT_ARCH%"=="x64" (set bits=64) else if /I "%VSCMD_ARG_TGT_ARCH%"=="x86" (set bits=32) else exit /b 2
if not exist obj%bits% mkdir obj%bits%
cl /nologo /MP4 /EHsc /std:c++17 /O2 /MT /DUNICODE /D_UNICODE /DNDEBUG /DWIN32 /D_CRT_SECURE_NO_WARNINGS /I. /Isrc /Isrc\baseclasses /Foobj%bits%\ /LD src\baseclasses\*.cpp src\softcam\softcam.cpp src\softcamcore\DShowSoftcam.cpp /link /DEF:src\softcam\softcam.def /OUT:ZSirCamera%bits%.dll winmm.lib strmiids.lib ole32.lib oleaut32.lib uuid.lib gdi32.lib user32.lib advapi32.lib
if errorlevel 1 exit /b 1
cl /nologo /EHsc /std:c++17 /O2 /MT /FeProbe%bits%.exe Probe.cpp /link strmiids.lib ole32.lib oleaut32.lib uuid.lib
