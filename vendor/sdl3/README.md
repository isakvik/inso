SDL 3.4.2 as static libraries, with only the video, event and dialog parts enabled. the odin bindings still come from `vendor:sdl3`.

to update, download the SDL source and run `build_clibs_windows.cmd <path>` or `build_clibs_linux.sh <path>`. linux needs these packages for X11 support:

    libx11-dev libxext-dev libxcursor-dev libxi-dev libxfixes-dev libxrandr-dev libxss-dev libxtst-dev libudev-dev

the linux library in the repo is built on ubuntu 20.04 without wayland. anyone can still run inso with their own SDL by setting `SDL3_DYNAMIC_API=/path/to/libSDL3.so.0`.
