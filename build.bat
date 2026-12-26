@echo off
setlocal EnableDelayedExpansion
cd /d "%~dp0"

rem Arguments in any order. A program is named by its folder in apps\, demos\ or examples\, or by how
rem that name begins.
rem   build.bat                       -> debug studio
rem   build.bat release studio        -> release studio
rem   build.bat demo_themes demo_data -> two demos
rem   build.bat demo                  -> all demos
rem   build.bat arch_2                -> one architecture example, `arch` for all
rem   build.bat release all           -> everything in apps\, demos\ and examples\
rem   build.bat shaders studio        -> compile the shaders again too
rem   build.bat test                  -> framework + studio unit tests
rem   build.bat timings studio        -> show where the compiler spends its time
rem
rem   build\debug\ and build\release\ -> haze-studio.exe, minimal.exe, demos\, arch\
set "programs="
for %%a in (%*) do (
    set "%%a=1"
    for /d %%d in (apps\%%a* demos\%%a* examples\%%a*) do if exist "%%d\main.odin" set "programs=!programs! %%d"
)
if "%all%"=="1" for /d %%d in (apps\* demos\* examples\*) do if exist "%%d\main.odin" set "programs=!programs! %%d"
if "%programs%"=="" if not "%test%"=="1" set "programs=apps\studio"

set "mode=debug"
set "fxc_flags=/nologo /Zi /Od"
set "odin_flags=-vet -subsystem:windows -debug"
if "%release%"=="1" (
    set "mode=release"
    set "fxc_flags=/nologo /O3"
    set "odin_flags=-vet -subsystem:windows -o:speed"
)
if "%timings%"=="1" set "odin_flags=%odin_flags% -show-timings"

rem --- 1. Shaders, only when needed. Both modes share them: `odin check` and the editor must find them too ---
if not exist build mkdir build
set "need_shaders=%shaders%"
if not exist build\prim_vs.cso             set "need_shaders=1"
if not exist build\prim_ps.cso             set "need_shaders=1"
if not exist build\prim_glass_ps.cso       set "need_shaders=1"
if not exist build\prim_fs_vs.cso          set "need_shaders=1"
if not exist build\prim_kawase_down_ps.cso set "need_shaders=1"
if not exist build\prim_kawase_up_ps.cso   set "need_shaders=1"
if not exist build\.shader_mode            set "need_shaders=1"
if not "%need_shaders%"=="1" (
    set /p last_shader_mode=<build\.shader_mode
    if /i not "!last_shader_mode!"=="%mode%" set "need_shaders=1"
)
if not "%need_shaders%"=="1" (
    powershell -NoProfile -Command "$src=(Get-Item 'framework\gfx\prim.hlsl').LastWriteTimeUtc; $outs=@('build\prim_vs.cso','build\prim_ps.cso','build\prim_glass_ps.cso','build\prim_fs_vs.cso','build\prim_kawase_down_ps.cso','build\prim_kawase_up_ps.cso'); foreach($o in $outs){ if($src -gt (Get-Item $o).LastWriteTimeUtc){ exit 1 } } exit 0"
    if errorlevel 1 set "need_shaders=1"
)
if "%need_shaders%"=="1" (
    set "fxc="
    where fxc >nul 2>&1
    if !errorlevel!==0 (
        set "fxc=fxc"
    ) else (
        for /d %%D in ("C:\Program Files (x86)\Windows Kits\10\bin\10.*") do (
            if exist "%%D\x64\fxc.exe" set "fxc=%%D\x64\fxc.exe"
        )
    )
    if "!fxc!"=="" (
        echo ERROR: fxc.exe not found in PATH or Windows 10 SDK.
        exit /b 1
    )
    "!fxc!" %fxc_flags% /T vs_5_0 /E vs_main        /Fo build\prim_vs.cso             framework\gfx\prim.hlsl || exit /b 1
    "!fxc!" %fxc_flags% /T ps_5_0 /E ps_main        /Fo build\prim_ps.cso             framework\gfx\prim.hlsl || exit /b 1
    "!fxc!" %fxc_flags% /T ps_5_0 /E ps_glass       /Fo build\prim_glass_ps.cso       framework\gfx\prim.hlsl || exit /b 1
    "!fxc!" %fxc_flags% /T vs_5_0 /E vs_fullscreen  /Fo build\prim_fs_vs.cso          framework\gfx\prim.hlsl || exit /b 1
    "!fxc!" %fxc_flags% /T ps_5_0 /E ps_kawase_down /Fo build\prim_kawase_down_ps.cso framework\gfx\prim.hlsl || exit /b 1
    "!fxc!" %fxc_flags% /T ps_5_0 /E ps_kawase_up   /Fo build\prim_kawase_up_ps.cso   framework\gfx\prim.hlsl || exit /b 1
    > build\.shader_mode echo %mode%
)

rem --- 2. Programs, one after the other: Odin already uses all cores for one ---
for %%p in (%programs%) do call :build_one %%p || exit /b 1

rem --- 3. Unit tests ---
if "%test%"=="1" (
    echo [test] framework\base
    odin test framework\base -out:build\test_base.exe -vet || exit /b 1
    echo [test] framework\gfx
    odin test framework\gfx -out:build\test_gfx.exe -vet || exit /b 1
    echo [test] framework\font
    odin test framework\font -out:build\test_font.exe -vet || exit /b 1
    echo [test] framework\ui
    odin test framework\ui -out:build\test_ui.exe -vet || exit /b 1
    echo [test] framework\kit
    odin test framework\kit -out:build\test_kit.exe -vet || exit /b 1
    echo [test] apps\studio
    odin test apps\studio -out:build\test_studio.exe -vet || exit /b 1
)
exit /b 0

:build_one
set "name=%~nx1"
set "folder=build\%mode%"
if "%name:~0,5%"=="demo_" set "folder=%folder%\demos"
if "%name:~0,5%"=="arch_" set "folder=%folder%\arch"
if "%name%"=="studio"     set "name=haze-studio"
if not exist %folder% mkdir %folder%
echo [build %mode%] %1 -^> %folder%\%name%.exe
odin build %1 -out:%folder%\%name%.exe %odin_flags%
exit /b %errorlevel%
