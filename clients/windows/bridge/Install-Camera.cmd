@echo off
setlocal
set "target=%ProgramW6432%\ZSir Camera"
set "native=%SystemRoot%\System32"
if defined PROCESSOR_ARCHITEW6432 set "native=%SystemRoot%\Sysnative"
if not defined ProgramW6432 goto fail
if exist "%target%\ZSirCamera64.dll" goto existing
if exist "%target%\ZSirCamera32.dll" goto existing
if not exist "%target%\" mkdir "%target%" || goto fail
copy /Y "%~dp0ZSirCamera64.dll" "%target%\" >nul || goto fail
copy /Y "%~dp0ZSirCamera32.dll" "%target%\" >nul || goto rollback
"%native%\regsvr32.exe" /s "%target%\ZSirCamera64.dll" || goto rollback
"%SystemRoot%\SysWOW64\regsvr32.exe" /s "%target%\ZSirCamera32.dll" || goto rollback
echo ZSir Camera installed. Restart Feishu, enable sharing, then select ZSir Camera.
pause
exit /b 0
:existing
echo Already installed. Run Uninstall-Camera.cmd before replacing the component.
pause
exit /b 1
:rollback
"%SystemRoot%\SysWOW64\regsvr32.exe" /u /s "%target%\ZSirCamera32.dll"
"%native%\regsvr32.exe" /u /s "%target%\ZSirCamera64.dll"
del /q "%target%\ZSirCamera32.dll" "%target%\ZSirCamera64.dll"
:fail
echo Install failed. Check both DLLs are present and run as administrator on x64 Windows.
pause
exit /b 1
