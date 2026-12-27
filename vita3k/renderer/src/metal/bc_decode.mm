// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// Native Metal compute BC1-BC5 lossless decode. The kernel mirrors the
// integer formulas of the CPU decoder in src/texture/format.cpp exactly
// (565 expansion, interpolation rounding, signed alpha), so the output is
// byte-identical to the CPU path: full-original, no ASTC, no Vulkan ->
// Metal transit. Decoding writes a shared buffer and the caller waits for
// completion before the existing upload reads it, so no half-decoded
// texture can ever be sampled.

#include <renderer/gpu_bc_decode.h>

#include <util/log.h>

#import <Metal/Metal.h>

#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>

namespace renderer::texture {
namespace {

const char *kShaderSource = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct Params {
    uint format_id;
    uint blocks_x;
    uint num_comp;
};

static uint expand565_r(uint n) { uint r = (n & 0xF800u) >> 8; return r | (r >> 5); }
static uint expand565_g(uint n) { uint g = (n & 0x07E0u) >> 3; return g | (g >> 6); }
static uint expand565_b(uint n) { uint b = (n & 0x001Fu) << 3; return b | (b >> 5); }

// BC1 colour block at src (8 bytes) -> 16 RGBA pixels (alpha 255 or punch-through 0)
static void decode_bc1(device const uchar *src, thread uint *px) {
    uint n0 = uint(src[0]) | (uint(src[1]) << 8);
    uint n1 = uint(src[2]) | (uint(src[3]) << 8);
    uint r0 = expand565_r(n0), g0 = expand565_g(n0), b0 = expand565_b(n0);
    uint r1 = expand565_r(n1), g1 = expand565_g(n1), b1 = expand565_b(n1);
    uint c[4];
    c[0] = 0xFF000000u | (b0 << 16) | (g0 << 8) | r0;
    c[1] = 0xFF000000u | (b1 << 16) | (g1 << 8) | r1;
    if (n0 > n1) {
        uint r2 = (2 * r0 + r1 + 1) / 3, r3 = (2 * r1 + r0 + 1) / 3;
        uint g2 = (2 * g0 + g1 + 1) / 3, g3 = (2 * g1 + g0 + 1) / 3;
        uint b2 = (2 * b0 + b1 + 1) / 3, b3 = (2 * b1 + b0 + 1) / 3;
        c[2] = 0xFF000000u | (b2 << 16) | (g2 << 8) | r2;
        c[3] = 0xFF000000u | (b3 << 16) | (g3 << 8) | r3;
    } else {
        uint r2 = (r0 + r1) / 2, g2 = (g0 + g1) / 2, b2 = (b0 + b1) / 2;
        c[2] = 0xFF000000u | (b2 << 16) | (g2 << 8) | r2;
        c[3] = 0u;
    }
    for (int i = 0; i < 16; i++) {
        uint index = (uint(src[4 + i / 4]) >> uint((i % 4) * 2)) & 0x03u;
        px[i] = c[index];
    }
}

// 8-value alpha block (BC3 alpha / BC4 / BC5 channel), unsigned
static void decode_alpha(device const uchar *src, thread uchar *out) {
    uint a[8];
    a[0] = src[0];
    a[1] = src[1];
    if (a[0] > a[1]) {
        a[2] = (6 * a[0] + a[1] + 3) / 7;
        a[3] = (5 * a[0] + 2 * a[1] + 3) / 7;
        a[4] = (4 * a[0] + 3 * a[1] + 3) / 7;
        a[5] = (3 * a[0] + 4 * a[1] + 3) / 7;
        a[6] = (2 * a[0] + 5 * a[1] + 3) / 7;
        a[7] = (a[0] + 6 * a[1] + 3) / 7;
    } else {
        a[2] = (4 * a[0] + a[1] + 2) / 5;
        a[3] = (3 * a[0] + 2 * a[1] + 2) / 5;
        a[4] = (2 * a[0] + 3 * a[1] + 2) / 5;
        a[5] = (a[0] + 4 * a[1] + 2) / 5;
        a[6] = 0;
        a[7] = 255;
    }
    uint bits = uint(src[2]) | (uint(src[3]) << 8) | (uint(src[4]) << 16)
        | (uint(src[5]) << 24);
    uint bits2 = uint(src[6]) | (uint(src[7]) << 8);
    for (int i = 0; i < 16; i++) {
        uint index;
        if (i < 10)
            index = (bits >> uint(i * 3)) & 0x07u;
        else
            index = ((bits >> 30) | (bits2 << 2)) >> uint((i - 10) * 3) & 0x07u;
        out[i] = uchar(a[index]);
    }
}

// Signed variant: mirrors format.cpp int8 arithmetic (truncating division)
static void decode_alpha_signed(device const uchar *src, thread uchar *out) {
    int a[8];
    a[0] = int(char(src[0]));
    a[1] = int(char(src[1]));
    if (a[0] > a[1]) {
        a[2] = (6 * a[0] + a[1] + 3) / 7;
        a[3] = (5 * a[0] + 2 * a[1] + 3) / 7;
        a[4] = (4 * a[0] + 3 * a[1] + 3) / 7;
        a[5] = (3 * a[0] + 4 * a[1] + 3) / 7;
        a[6] = (2 * a[0] + 5 * a[1] + 3) / 7;
        a[7] = (a[0] + 6 * a[1] + 3) / 7;
    } else {
        a[2] = (4 * a[0] + a[1] + 2) / 5;
        a[3] = (3 * a[0] + 2 * a[1] + 2) / 5;
        a[4] = (2 * a[0] + 3 * a[1] + 2) / 5;
        a[5] = (a[0] + 4 * a[1] + 2) / 5;
        a[6] = -128;
        a[7] = 127;
    }
    uint bits = uint(src[2]) | (uint(src[3]) << 8) | (uint(src[4]) << 16)
        | (uint(src[5]) << 24);
    uint bits2 = uint(src[6]) | (uint(src[7]) << 8);
    for (int i = 0; i < 16; i++) {
        uint index;
        if (i < 10)
            index = (bits >> uint(i * 3)) & 0x07u;
        else
            index = ((bits >> 30) | (bits2 << 2)) >> uint((i - 10) * 3) & 0x07u;
        out[i] = uchar(char(a[index]));
    }
}

kernel void bc_decode(device const uchar *src [[buffer(0)]],
    device uchar *dst [[buffer(1)]],
    constant Params &params [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    uint bx = gid.x;
    uint by = gid.y;
    if (bx >= params.blocks_x)
        return;
    uint block_size = (params.format_id != 1 && params.format_id != 4 && params.format_id != 5) ? 16u : 8u;
    device const uchar *block = src + (by * params.blocks_x + bx) * block_size;
    uint line_pixels = params.blocks_x * 4;
    uint base = (by * 4 * line_pixels + bx * 4) * params.num_comp;
    uint row_stride = line_pixels * params.num_comp;

    if (params.format_id <= 3) {
        uint px[16];
        if (params.format_id == 1) {
            decode_bc1(block, px);
        } else if (params.format_id == 2) {
            decode_bc1(block + 8, px);
            for (int i = 0; i < 8; i++) {
                uint lo = block[i] & 0x0Fu;
                uint hi = block[i] & 0xF0u;
                px[2 * i] = ((lo | (lo << 4)) << 24) | (px[2 * i] & 0x00FFFFFFu);
                px[2 * i + 1] = ((hi | (hi >> 4)) << 24) | (px[2 * i + 1] & 0x00FFFFFFu);
            }
        } else {
            decode_bc1(block + 8, px);
            uchar alpha[16];
            decode_alpha(block, alpha);
            for (int i = 0; i < 16; i++)
                px[i] = (uint(alpha[i]) << 24) | (px[i] & 0x00FFFFFFu);
        }
        for (int i = 0; i < 16; i++) {
            uint off = base + uint(i / 4) * row_stride + uint(i % 4) * 4;
            dst[off + 0] = uchar(px[i] & 0xFFu);
            dst[off + 1] = uchar((px[i] >> 8) & 0xFFu);
            dst[off + 2] = uchar((px[i] >> 16) & 0xFFu);
            dst[off + 3] = uchar((px[i] >> 24) & 0xFFu);
        }
    } else if (params.format_id <= 5) {
        uchar v[16];
        if (params.format_id == 4)
            decode_alpha(block, v);
        else
            decode_alpha_signed(block, v);
        for (int i = 0; i < 16; i++)
            dst[base + uint(i / 4) * row_stride + uint(i % 4)] = v[i];
    } else {
        uchar v0[16];
        uchar v1[16];
        if (params.format_id == 6) {
            decode_alpha(block, v0);
            decode_alpha(block + 8, v1);
        } else {
            decode_alpha_signed(block, v0);
            decode_alpha_signed(block + 8, v1);
        }
        for (int i = 0; i < 16; i++) {
            uint off = base + uint(i / 4) * row_stride + uint(i % 4) * 2;
            dst[off + 0] = v0[i];
            dst[off + 1] = v1[i];
        }
    }
}
)MSL";

struct MetalBcState {
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLComputePipelineState> pipeline = nil;
    bool failed = false;
};

MetalBcState &state() {
    static MetalBcState s;
    return s;
}

bool ensure_pipeline() {
    MetalBcState &s = state();
    if (s.pipeline)
        return true;
    if (s.failed)
        return false;
    s.device = MTLCreateSystemDefaultDevice();
    if (!s.device) {
        s.failed = true;
        return false;
    }
    s.queue = [s.device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> library = [s.device newLibraryWithSource:[NSString stringWithUTF8String:kShaderSource]
                                                     options:nil
                                                       error:&error];
    id<MTLFunction> function = library ? [library newFunctionWithName:@"bc_decode"] : nil;
    if (function)
        s.pipeline = [s.device newComputePipelineStateWithFunction:function error:&error];
    if (!s.pipeline) {
        LOG_ERROR("GPU BC decode: Metal pipeline failed: {}",
            error ? error.localizedDescription.UTF8String : "unknown");
        s.failed = true;
        return false;
    }
    LOG_INFO("GPU BC decode: native Metal compute ready ({})", s.device.name.UTF8String);
    return true;
}

} // namespace

bool gpu_bc_decode_metal(uint8_t format_id, uint32_t width, uint32_t height,
    const uint8_t *src, uint8_t *dst, uint32_t num_comp) {
    if (format_id < 1 || format_id > 7 || !src || !dst)
        return false;
    // Small textures: dispatch + sync overhead beats the CPU decoder.
    if (static_cast<uint64_t>(width) * height < 64ull * 64)
        return false;

    static std::mutex mutex;
    std::lock_guard<std::mutex> lock(mutex);
    if (!ensure_pipeline())
        return false;
    MetalBcState &s = state();

    const uint32_t blocks_x = (width + 3) / 4;
    const uint32_t blocks_y = (height + 3) / 4;
    const uint32_t block_size = (format_id != 1 && format_id != 4 && format_id != 5) ? 16 : 8;
    const size_t src_size = static_cast<size_t>(blocks_x) * blocks_y * block_size;
    const size_t dst_size = static_cast<size_t>(blocks_x) * 4 * blocks_y * 4 * num_comp;

    const auto start = std::chrono::steady_clock::now();
    @autoreleasepool {
        id<MTLBuffer> src_buffer = [s.device newBufferWithBytes:src
                                                          length:src_size
                                                         options:MTLResourceStorageModeShared];
        id<MTLBuffer> dst_buffer = [s.device newBufferWithLength:dst_size
                                                          options:MTLResourceStorageModeShared];
        if (!src_buffer || !dst_buffer)
            return false;
        struct {
            uint32_t format_id;
            uint32_t blocks_x;
            uint32_t num_comp;
        } params{ format_id, blocks_x, num_comp };

        id<MTLCommandBuffer> command = [s.queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        [encoder setComputePipelineState:s.pipeline];
        [encoder setBuffer:src_buffer offset:0 atIndex:0];
        [encoder setBuffer:dst_buffer offset:0 atIndex:1];
        [encoder setBytes:&params length:sizeof(params) atIndex:2];
        const NSUInteger thread_width = std::min<NSUInteger>(blocks_x, s.pipeline.threadExecutionWidth);
        [encoder dispatchThreads:MTLSizeMake(blocks_x, blocks_y, 1)
            threadsPerThreadgroup:MTLSizeMake(thread_width, 1, 1)];
        [encoder endEncoding];
        [command commit];
        // Synchronous: the existing upload must never read half-decoded data.
        [command waitUntilCompleted];
        if (command.status != MTLCommandBufferStatusCompleted) {
            LOG_ERROR("GPU BC decode: command buffer failed, falling back to CPU");
            return false;
        }
        std::memcpy(dst, dst_buffer.contents, dst_size);
    }

    static std::atomic<uint64_t> textures{ 0 };
    static std::atomic<uint64_t> bytes{ 0 };
    static std::atomic<uint64_t> micros{ 0 };
    const uint64_t elapsed = static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - start).count());
    const uint64_t count = textures.fetch_add(1) + 1;
    const uint64_t total_bytes = bytes.fetch_add(src_size) + src_size;
    const uint64_t total_micros = micros.fetch_add(elapsed) + elapsed;
    if (count % 128 == 0)
        LOG_INFO("BC GPU (Metal) decompress: {} textures, {} KiB compressed, {} ms total",
            count, total_bytes >> 10, total_micros / 1000);
    return true;
}

} // namespace renderer::texture
