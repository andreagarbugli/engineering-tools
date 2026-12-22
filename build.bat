@echo off
setlocal EnableDelayedExpansion
cd /d "%~dp0"

if not exist build mkdir build

rem RAD Debugger style: flatten every CLI arg into a flag variable (any order, combinable).
rem Examples:
rem   build.bat                       -> debug studio
rem   build.bat release studio        -> release studio
rem   build.bat demo_themes demo_data -> debug demo_themes + demo_data
rem   build.bat release all           -> release all 8 apps
rem   build.bat arch                  -> build all 6 architecture examples (examples/arch_*)
rem   build.bat shaders studio        -> force shader recompile + debug studio
rem   build.bat test                  -> run framework + studio unit tests
for %%a in (%*) do set "%%a=1"

if not "%release%"=="1" set "debug=1"
if "%release%"=="1"     set "debug=0"

if "%all%"=="1" (
    set "studio=1"
    set "minimal=1"
    set "demo_themes=1"
    set "demo_widgets=1"
    set "demo_docking=1"
    set "demo_data=1"
    set "demo_image=1"
    set "demo_effects=1"
)

if "%arch%"=="1" (
    set "arch_1=1"
    set "arch_2=1"
    set "arch_3=1"
    set "arch_4=1"
    set "arch_5=1"
    set "arch_6=1"
)

set "any_app=0"
if "%studio%"=="1"       set "any_app=1"
if "%minimal%"=="1"      set "any_app=1"
if "%demo_themes%"=="1"  set "any_app=1"
if "%demo_widgets%"=="1" set "any_app=1"
if "%demo_docking%"=="1" set "any_app=1"
if "%demo_data%"=="1"    set "any_app=1"
if "%demo_image%"=="1"   set "any_app=1"
if "%demo_effects%"=="1" set "any_app=1"
if "%arch_1%"=="1"       set "any_app=1"
if "%arch_2%"=="1"       set "any_app=1"
if "%arch_3%"=="1"       set "any_app=1"
if "%arch_4%"=="1"       set "any_app=1"
if "%arch_5%"=="1"       set "any_app=1"
if "%arch_6%"=="1"       set "any_app=1"
if "%any_app%"=="0" if not "%test%"=="1" set "studio=1" & set "any_app=1"

set "mode=debug"
if "%release%"=="1" set "mode=release"

rem --- 1. Incremental HLSL Shader Compile (once per invocation, skipped when up to date) ---
rem The framework embeds the compiled shaders, so its tests need them as much as the apps do.
set "need_binaries=%any_app%"
if "%test%"=="1" set "need_binaries=1"
if "%need_binaries%"=="1" (
    set "need_shaders=0"
    if "%shaders%"=="1"             set "need_shaders=1"
    if not exist build\prim_vs.cso  set "need_shaders=1"
    if not exist build\prim_ps.cso  set "need_shaders=1"
    if not exist build\.shader_mode set "need_shaders=1"

    if "!need_shaders!"=="0" (
        set /p last_shader_mode=<build\.shader_mode
        if /i not "!last_shader_mode!"=="!mode!" set "need_shaders=1"
    )
    if "!need_shaders!"=="0" (
        powershell -NoProfile -Command "if ((Get-Item 'framework\prim.hlsl').LastWriteTimeUtc -gt (Get-Item 'build\prim_vs.cso').LastWriteTimeUtc -or (Get-Item 'framework\prim.hlsl').LastWriteTimeUtc -gt (Get-Item 'build\prim_ps.cso').LastWriteTimeUtc) { exit 1 } else { exit 0 }"
        if errorlevel 1 set "need_shaders=1"
    )
    if "!need_shaders!"=="1" (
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
        set "fxc_flags=/nologo /Zi /Od"
        if "%release%"=="1" set "fxc_flags=/nologo /O3"
        "!fxc!" !fxc_flags! /T vs_5_0 /E vs_main /Fo build\prim_vs.cso framework\prim.hlsl || exit /b 1
        "!fxc!" !fxc_flags! /T ps_5_0 /E ps_main /Fo build\prim_ps.cso framework\prim.hlsl || exit /b 1
        > build\.shader_mode echo !mode!
    )
)

rem --- 2. Odin Builds (Odin already parallelizes LLVM codegen across all cores per app) ---
set "odin_flags=-vet -subsystem:windows"
if "%release%"=="1" (
    set "odin_flags=%odin_flags% -o:speed"
) else (
    set "odin_flags=%odin_flags% -debug"
)
if "%timings%"=="1" set "odin_flags=%odin_flags% -show-timings"

if "%studio%"=="1"       call :build_one apps\studio       build\haze-studio.exe  || exit /b 1
if "%minimal%"=="1"      call :build_one apps\minimal      build\minimal.exe      || exit /b 1
if "%demo_themes%"=="1"  call :build_one apps\demo_themes  build\demo_themes.exe  || exit /b 1
if "%demo_widgets%"=="1" call :build_one apps\demo_widgets build\demo_widgets.exe || exit /b 1
if "%demo_docking%"=="1" call :build_one apps\demo_docking build\demo_docking.exe || exit /b 1
if "%demo_data%"=="1"    call :build_one apps\demo_data    build\demo_data.exe    || exit /b 1
if "%demo_image%"=="1"   call :build_one apps\demo_image   build\demo_image.exe   || exit /b 1
if "%demo_effects%"=="1" call :build_one apps\demo_effects build\demo_effects.exe || exit /b 1
if "%arch_1%"=="1"       call :build_one examples\arch_1_layers         build\arch_1_layers.exe         || exit /b 1
if "%arch_2%"=="1"       call :build_one examples\arch_2_commands       build\arch_2_commands.exe       || exit /b 1
if "%arch_3%"=="1"       call :build_one examples\arch_3_soa_tables     build\arch_3_soa_tables.exe     || exit /b 1
if "%arch_4%"=="1"       call :build_one examples\arch_4_schema_ui      build\arch_4_schema_ui.exe      || exit /b 1
if "%arch_5%"=="1"       call :build_one examples\arch_5_async_snapshot build\arch_5_async_snapshot.exe || exit /b 1
if "%arch_6%"=="1"       call :build_one examples\arch_6_combined       build\arch_6_combined.exe       || exit /b 1

rem --- 3. Optional Unit Tests ---
if "%test%"=="1" (
    echo [test] framework
    odin test framework -out:build\test_framework.exe -vet || exit /b 1
    echo [test] apps\studio
    odin test apps\studio -out:build\test_studio.exe -vet || exit /b 1
)

exit /b 0

:build_one
echo [build %mode%] %~1 -^> %~2
odin build %~1 -out:%~2 %odin_flags%
exit /b %errorlevel%
