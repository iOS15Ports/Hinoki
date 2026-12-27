// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.

#pragma once

#include <cstdint>

namespace renderer::texture {

// Native Metal compute BC1-BC5 lossless decode (iOS only; false elsewhere
// or on any failure, caller falls back to the CPU decoder). format_id uses
// the same numbering as decompress_bc_image (1=BC1 .. 7=BC5S). Output layout
// matches the CPU decoder exactly: rows of width pixels, num_comp bytes each
// (RGBA8 for BC1/2/3, R8 for BC4, RG8 for BC5), block-padded dimensions.
bool gpu_bc_decode_metal(uint8_t format_id, uint32_t width, uint32_t height,
    const uint8_t *src, uint8_t *dst, uint32_t num_comp);

} // namespace renderer::texture
