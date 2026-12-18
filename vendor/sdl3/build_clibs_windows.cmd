@echo off
setlocal

if "%~1"=="" (
    echo usage: build_clibs_windows.cmd ^<path to sdl source^>
    exit /b 1
)

set build_dir=%TEMP%\inso_sdl3_static
if exist "%build_dir%" rmdir /S /Q "%build_dir%"

cmake -S "%~1" -B "%build_dir%" -A x64 ^
    -DSDL_SHARED=OFF -DSDL_STATIC=ON -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded ^
    -DSDL_AUDIO=OFF -DSDL_CAMERA=OFF -DSDL_GPU=OFF -DSDL_HAPTIC=OFF -DSDL_HIDAPI=OFF -DSDL_JOYSTICK=OFF ^
    -DSDL_POWER=OFF -DSDL_RENDER=OFF -DSDL_SENSOR=OFF -DSDL_TRAY=OFF -DSDL_OPENGLES=OFF -DSDL_VULKAN=OFF ^
    -DSDL_EXAMPLES=OFF -DSDL_INSTALL=OFF -DSDL_TESTS=OFF -DSDL_TEST_LIBRARY=OFF
if errorlevel 1 exit /b 1

cmake --build "%build_dir%" --config Release --parallel
if errorlevel 1 exit /b 1

copy /Y "%build_dir%\Release\SDL3-static.lib" "%~dp0SDL3-static.lib"
if errorlevel 1 exit /b 1
rmdir /S /Q "%build_dir%"
