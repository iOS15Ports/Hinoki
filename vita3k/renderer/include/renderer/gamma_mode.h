// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along
// with this program; if not, write to the Free Software Foundation, Inc.,
// 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

#pragma once

#include <cstdlib>
#include <cstring>

namespace renderer {

// Colour gamma A/B (Settings > Graphics > Colour gamma, set per launch through
// V3K_GAMMA_MODE). Three ways to treat the guest's gamma flags:
//
//   paired      upstream behaviour: sRGB textures decode on sample and gamma
//               render targets encode on write. Correct if the game outputs
//               linear colour into a gamma surface; washed out if it already
//               outputs display-ready colour (PCSG00228 looked that way).
//   shield      the 2026-12-25 experiment and current default: textures still
//               decode, render targets do not encode. Darker, higher
//               contrast, closer to real hardware for PCSG00228.
//   passthrough no decode and no encode: raw bytes end to end, like PPSSPP
//               and Dolphin. Opaque texels match the source bytes exactly;
//               blending and mip filtering happen in gamma space.
//
// Read on every call: the value is set before each game launch and may change
// between launches in the same process.
enum class GammaMode {
    Paired,
    Shield,
    Passthrough,
};

inline GammaMode gamma_mode() {
    const char *value = std::getenv("V3K_GAMMA_MODE");
    if (value) {
        if (std::strcmp(value, "paired") == 0)
            return GammaMode::Paired;
        if (std::strcmp(value, "passthrough") == 0)
            return GammaMode::Passthrough;
    }
    return GammaMode::Shield;
}

// sRGB texture decode on sample (and the shader-interlock manual encode,
// which is paired with it in the shader).
inline bool gamma_texture_decode() {
    return gamma_mode() != GammaMode::Passthrough;
}

// Render-target encode on write through an sRGB attachment format.
inline bool gamma_rt_encode() {
    return gamma_mode() == GammaMode::Paired;
}

} // namespace renderer
