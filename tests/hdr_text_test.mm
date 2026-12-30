// Offscreen text/UI HDR check: runs the real TrueHDRLayerContext pipeline (HDR on, no upscale)
// on a raw RGBA8 sRGB frame and reports, for a glyph box: peak output (x SDR white), the spread
// of gains over full-white stroke cores, and the fraction of antialiased edge pixels brighter
// than the cores (rim inversion).
//   build/hdr_text_test <frame.rgba> <w> <h> <x0> <y0> <x1> <y1> [maxPeak]
// Exit 1 when maxPeak is given and the box peak exceeds it.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <algorithm>
#include <cmath>
#include <vector>
#import "TrueHDRRenderer.h"

static float srgbToLin(float c) { return c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f); }

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 8) { fprintf(stderr, "usage: %s frame.rgba w h x0 y0 x1 y1 [maxPeak]\n", argv[0]); return 2; }
        NSData *data = [NSData dataWithContentsOfFile:@(argv[1])];
        int w = atoi(argv[2]), h = atoi(argv[3]);
        int x0 = atoi(argv[4]), y0 = atoi(argv[5]), x1 = atoi(argv[6]), y1 = atoi(argv[7]);
        if (!data || (int)data.length < w * h * 4) { fprintf(stderr, "bad frame\n"); return 2; }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev || !TrueHDRPipelinesReady(dev)) {
            fprintf(stderr, "Metal pipeline initialization failed\n");
            return 1;
        }
        TrueHDRLayerContext *ctx = [[TrueHDRLayerContext alloc] initWithDevice:dev];
        ctx.edrHeadroom = 16.0f;

        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> src = [dev newTextureWithDescriptor:sd];
        [src replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:data.bytes bytesPerRow:w * 4];
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w height:h mipmapped:NO];
        dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        dd.storageMode = MTLStorageModeShared;
        id<MTLTexture> dst = [dev newTextureWithDescriptor:dd];

        TrueHDRSettings s = TrueHDRDefaultSettings();
        s.showBanner = false;
        s.showFps = false;
        id<MTLCommandQueue> q = [dev newCommandQueue];
        for (int i = 0; i < 12; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [ctx encodeTrueHDR:cb sourceTex:src destTex:dst settings:s isLinearInput:NO];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) {
                NSLog(@"Metal command failed: %@", cb.error);
                return 1;
            }
            usleep(16000);
        }
        std::vector<__fp16> px((size_t)w * h * 4);
        [dst getBytes:px.data() bytesPerRow:w * 8 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        const uint8_t *in = (const uint8_t *)data.bytes;
        auto lin = [&](int i) {
            return 0.2126f * srgbToLin(in[i * 4] / 255.f) + 0.7152f * srgbToLin(in[i * 4 + 1] / 255.f) + 0.0722f * srgbToLin(in[i * 4 + 2] / 255.f);
        };
        auto out = [&](int i) {
            return 0.2289746f * std::max(0.f, (float)px[i * 4]) + 0.6917385f * std::max(0.f, (float)px[i * 4 + 1]) + 0.0792869f * std::max(0.f, (float)px[i * 4 + 2]);
        };
        float peak = 0;
        std::vector<float> core;
        for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) {
            int i = y * w + x;
            peak = std::max(peak, out(i));
            if (lin(i) >= 0.95f) core.push_back(out(i));
        }
        std::sort(core.begin(), core.end());
        float med = core.empty() ? 0 : core[core.size() / 2];
        int rim = 0, edgeN = 0;
        for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) {
            int i = y * w + x;
            float l = lin(i);
            if (l > 0.25f && l < 0.8f) { edgeN++; if (out(i) > med * 1.001f) rim++; }
        }
        if (!core.empty() && (!std::isfinite(med) || med < 0.1f)) {
            fprintf(stderr, "Visible white input produced a black or invalid frame\n");
            return 1;
        }
        float spread = core.empty() ? 0 : (core.back() - core.front()) / med;
        printf("peak %.3f  core median %.3f  core spread %.4f  rim inversion %.4f  (%zu core px)\n",
               peak, med, spread, edgeN ? (float)rim / edgeN : 0.f, core.size());
        if (argc > 8 && peak > atof(argv[8])) { printf("FAIL peak > %s\n", argv[8]); return 1; }
        return 0;
    }
}
