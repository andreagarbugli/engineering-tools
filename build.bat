@echo off
setlocal

if not exist build mkdir build

set "MODE=%~1"
if "%MODE%"=="" set "MODE=debug"

set "COMMON=-out:build\haze-studio.exe -vet"

if /i "%MODE%"=="debug" (
    odin build . %COMMON% -debug -subsystem:console
) else if /i "%MODE%"=="release" (
    odin build . %COMMON% -o:speed -subsystem:console
) else if /i "%MODE%"=="gui" (
    odin build . %COMMON% -o:speed -subsystem:windows
) else (
    echo Usage: build.bat [debug^|release^|gui]
    exit /b 1
)

exit /b %ERRORLEVEL%
