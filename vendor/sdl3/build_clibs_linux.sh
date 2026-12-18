#!/usr/bin/env bash
set -e

if [ -z "$1" ]; then
    echo "usage: build_clibs_linux.sh <path to sdl source> [extra cmake arguments]"
    exit 1
fi

sdl_source=$1
shift
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT

cmake -S "$sdl_source" -B "$build_dir" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS_RELEASE="-Os -DNDEBUG -ffunction-sections -fdata-sections -ffile-prefix-map=$sdl_source=sdl" \
    -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_STATIC_PIC=ON \
    -DSDL_AUDIO=OFF -DSDL_CAMERA=OFF -DSDL_GPU=OFF -DSDL_HAPTIC=OFF -DSDL_HIDAPI=OFF -DSDL_JOYSTICK=OFF \
    -DSDL_POWER=OFF -DSDL_RENDER=OFF -DSDL_SENSOR=OFF -DSDL_TRAY=OFF -DSDL_OPENGLES=OFF -DSDL_VULKAN=OFF \
    -DSDL_KMSDRM=OFF -DSDL_EXAMPLES=OFF -DSDL_INSTALL=OFF -DSDL_TESTS=OFF -DSDL_TEST_LIBRARY=OFF \
    "$@"
cmake --build "$build_dir" --parallel

cp "$build_dir/libSDL3.a" "$(dirname "$0")/libSDL3.a"
