// injected into every shader (engine and map) right after its #version line, with
// MAX_TEXTURE_UNITS defined to what the driver allows. quads sample textures[texIndex],
// post passes textures[srcSlots.x] and friends, meshes textures[0].
layout(binding = 0) uniform sampler2DArray textures[MAX_TEXTURE_UNITS];
