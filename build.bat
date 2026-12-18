@echo off
setlocal

if not exist build mkdir build

set "MODE=%~1"
if "%MODE%"=="" set "MODE=debug"

set "APP=%~2"
if "%APP%"=="" set "APP=studio"

if /i "%APP%"=="studio" (
    set "APP_DIR=apps\studio"
    set "OUT_EXE=build\haze-studio.exe"
) else if /i "%APP%"=="minimal" (
    set "APP_DIR=apps\minimal"
    set "OUT_EXE=build\minimal.exe"
) else (
    echo Usage: build.bat [debug^|release^|gui^|dgui] [studio^|minimal]
    exit /b 1
)

rem Locate fxc.exe (PATH first, then latest installed Windows 10/11 SDK)
set "FXC="
where fxc >nul 2>&1
if %ERRORLEVEL%==0 (
    set "FXC=fxc"
) else (
    for /d %%D in ("C:\Program Files (x86)\Windows Kits\10\bin\10.*") do (
        if exist "%%D\x64\fxc.exe" set "FXC=%%D\x64\fxc.exe"
    )
)
if "%FXC%"=="" (
    echo ERROR: fxc.exe not found in PATH or Windows 10 SDK.
    exit /b 1
)

if /i "%MODE%"=="debug" (
    set "FXC_FLAGS=/nologo /Zi /Od"
) else if /i "%MODE%"=="release" (
    set "FXC_FLAGS=/nologo /O3"
) else if /i "%MODE%"=="gui" (
    set "FXC_FLAGS=/nologo /O3"
) else if /i "%MODE%"=="dgui" (
    set "FXC_FLAGS=/nologo /Zi"
) else (
    echo Usage: build.bat [debug^|release^|gui^|dgui] [studio^|minimal]
    exit /b 1
)

"%FXC%" %FXC_FLAGS% /T vs_5_0 /E vs_main /Fo build\prim_vs.cso framework\prim.hlsl || exit /b 1
"%FXC%" %FXC_FLAGS% /T ps_5_0 /E ps_main /Fo build\prim_ps.cso framework\prim.hlsl || exit /b 1

set "COMMON=-out:%OUT_EXE% -vet"

if /i "%MODE%"=="debug" (
    odin build %APP_DIR% %COMMON% -debug -subsystem:console
) else if /i "%MODE%"=="release" (
    odin build %APP_DIR% %COMMON% -o:speed -subsystem:console
) else if /i "%MODE%"=="gui" (
    odin build %APP_DIR% %COMMON% -o:speed -subsystem:windows
) else if /i "%MODE%"=="dgui" (
    odin build %APP_DIR% %COMMON% -debug -subsystem:windows
)

exit /b %ERRORLEVEL%
