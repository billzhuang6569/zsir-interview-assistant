@echo off
setlocal
if not defined ProgramW6432 goto fail
set "target=%ProgramW6432%\ZSir Camera"
set "native=%SystemRoot%\System32"
if defined PROCESSOR_ARCHITEW6432 set "native=%SystemRoot%\Sysnative"
if exist "%target%\ZSirCamera32.dll" (
    "%SystemRoot%\SysWOW64\regsvr32.exe" /u /s "%target%\ZSirCamera32.dll" || goto fail
    del /q "%target%\ZSirCamera32.dll"
    if exist "%target%\ZSirCamera32.dll" goto fail
)
if exist "%target%\ZSirCamera64.dll" (
    "%native%\regsvr32.exe" /u /s "%target%\ZSirCamera64.dll" || goto fail
    del /q "%target%\ZSirCamera64.dll"
    if exist "%target%\ZSirCamera64.dll" goto fail
)
if exist "%target%\" rmdir "%target%" 2>nul
echo ZSir Camera removed. Restart Feishu and select the original camera.
pause
exit /b 0
:fail
echo Could not remove ZSir Camera. Close all camera apps and run as administrator.
pause
exit /b 1
