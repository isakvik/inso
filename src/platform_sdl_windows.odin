package inso

// note(isak): has to be linked ahead of vendor:sdl3's import library, or the exe ends up needing SDL3.dll
@(require, priority_index=-1)
foreign import sdl3_static {
    "../vendor/sdl3/SDL3-static.lib",
    "system:Advapi32.lib",
    "system:Gdi32.lib",
    "system:Imm32.lib",
    "system:Ole32.lib",
    "system:OleAut32.lib",
    "system:Setupapi.lib",
    "system:Shell32.lib",
    "system:User32.lib",
    "system:Version.lib",
    "system:Winmm.lib",
}
