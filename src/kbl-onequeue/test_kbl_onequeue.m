#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

static IOSurfaceRef create_named_surface(uint32_t w, uint32_t h, uint32_t pixfmt, CFStringRef name) {
    uint32_t bpr = w * 4;
    uint32_t alloc = bpr * h;
    NSDictionary *props = @{
        (id)kIOSurfaceWidth : @(w),
        (id)kIOSurfaceHeight : @(h),
        (id)kIOSurfaceBytesPerElement : @(4),
        (id)kIOSurfaceBytesPerRow : @(bpr),
        (id)kIOSurfaceAllocSize : @(alloc),
        (id)kIOSurfacePixelFormat : @(pixfmt),
    };
    IOSurfaceRef surf = IOSurfaceCreate((CFDictionaryRef)props);
    if (surf) {
        if (name) {
            IOSurfaceSetValue(surf, CFSTR("IOSurfaceName"), name);
        }
        IOSurfaceLock(surf, 0, NULL);
        memset(IOSurfaceGetBaseAddress(surf), 0, IOSurfaceGetBytesPerRow(surf) * h);
        IOSurfaceUnlock(surf, 0, NULL);
    }
    return surf;
}

static uint32_t read_pixel_u32(IOSurfaceRef surf, uint32_t x, uint32_t y) {
    IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL);
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    size_t bpr = IOSurfaceGetBytesPerRow(surf);
    uint32_t val = *(const uint32_t *)(base + y * bpr + x * 4);
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
    return val;
}

static int run_test(const char *mode, const char *dylib_path) {
    int after = (strcmp(mode, "after") == 0);
    printf("=== Test mode: %s ===\n", mode);

    if (!after) {
        void *h = dlopen(dylib_path, RTLD_NOW | RTLD_GLOBAL);
        if (!h) {
            fprintf(stderr, "FAIL: dlopen before failed: %s\n", dlerror());
            return 1;
        }
    }

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
        fprintf(stderr, "FAIL: MTLCreateSystemDefaultDevice returned nil\n");
        return 1;
    }
    printf("Device: %s (%s)\n", [[dev name] UTF8String], object_getClassName(dev));

    if (after) {
        void *h = dlopen(dylib_path, RTLD_NOW | RTLD_GLOBAL);
        if (!h) {
            fprintf(stderr, "FAIL: dlopen after failed: %s\n", dlerror());
            return 1;
        }
        usleep(50000);
    }

    // 1. One-queue check
    id<MTLCommandQueue> q1 = [dev newCommandQueue];
    id<MTLCommandQueue> q2 = [dev newCommandQueueWithMaxCommandBufferCount:16];
    id<MTLCommandQueue> q3 = nil;
    SEL descSel = sel_registerName("newCommandQueueWithDescriptor:");
    if ([dev respondsToSelector:descSel]) {
        Class descCls = NSClassFromString(@"MTLCommandQueueDescriptor");
        if (descCls) {
            id qd = [[[descCls alloc] init] autorelease];
            q3 = ((id (*)(id, SEL, id))objc_msgSend)(dev, descSel, qd);
        }
    }
    printf("q1=%p q2=%p q3=%p\n", q1, q2, q3);
    if (!q1 || q1 != q2 || (q3 && q1 != q3)) {
        fprintf(stderr, "FAIL: onequeue mismatch!\n");
        return 1;
    }
    printf("PASS [1]: onequeue returned identical queue pointer\n");

    const uint32_t W = 64, H = 64;
    IOSurfaceRef surfA = create_named_surface(W, H, 'BGRA', CFSTR("CoreDisplay Scanout"));
    IOSurfaceRef surfB = create_named_surface(W, H, 'BGRA', CFSTR("CoreDisplay Scanout"));
    IOSurfaceRef surfC = create_named_surface(W, H, 'BGRA', CFSTR("CoreDisplay Scanout"));
    IOSurfaceRef surf94 = create_named_surface(W, H, 'l10r', CFSTR("CoreDisplay Scanout"));
    IOSurfaceRef surf80_back = create_named_surface(W, H, 'BGRA', CFSTR("CoreDisplay Scanout"));
    if (!surfA || !surfB || !surfC || !surf94 || !surf80_back) {
        fprintf(stderr, "FAIL: IOSurfaceCreate failed\n");
        return 1;
    }

    // Deliberately make texA RenderTarget-ONLY to exercise IOSurface shader-read wrapper fallback!
    MTLTextureDescriptor *tdA = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                   width:W
                                                                                  height:H
                                                                               mipmapped:NO];
    tdA.usage = MTLTextureUsageRenderTarget;

    MTLTextureDescriptor *td80 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:W
                                                                                   height:H
                                                                                mipmapped:NO];
    td80.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

    MTLTextureDescriptor *td94 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm
                                                                                    width:W
                                                                                   height:H
                                                                                mipmapped:NO];
    td94.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

    id<MTLTexture> texA = [dev newTextureWithDescriptor:tdA iosurface:surfA plane:0];
    id<MTLTexture> texB = [dev newTextureWithDescriptor:td80 iosurface:surfB plane:0];
    id<MTLTexture> texC = [dev newTextureWithDescriptor:td80 iosurface:surfC plane:0];
    id<MTLTexture> tex94 = [dev newTextureWithDescriptor:td94 iosurface:surf94 plane:0];
    id<MTLTexture> tex80Back = [dev newTextureWithDescriptor:td80 iosurface:surf80_back plane:0];
    if (!texA || !texB || !texC || !tex94 || !tex80Back) {
        fprintf(stderr, "FAIL: texture creation failed\n");
        return 1;
    }

    __block int sched_fired = 0;
    __block int done_fired = 0;

    // Frame 1: clear texA (f80) to solid blue (BGRA: 255, 0, 0, 255)
    {
        id<MTLCommandBuffer> cb = [q1 commandBuffer];
        [cb addScheduledHandler:^(id<MTLCommandBuffer> c) { (void)c; sched_fired++; }];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { (void)c; done_fired++; }];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = texA;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 1.0, 1.0);
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    if (sched_fired != 1 || done_fired != 1) {
        fprintf(stderr, "FAIL: handlers sched=%d done=%d\n", sched_fired, done_fired);
        return 1;
    }
    printf("PASS [2]: scheduled & completed handlers fired cleanly (1, 1)\n");

    // Frame 2: f80 -> f80 with MTLLoadActionLoad (blit)
    {
        id<MTLCommandBuffer> cb = [q1 commandBuffer];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = texB;
        rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    uint32_t pxB = read_pixel_u32(surfB, 32, 32);
    printf("texB (f80 Load) BGRA = (%u,%u,%u,%u)\n", pxB & 0xff, (pxB >> 8) & 0xff, (pxB >> 16) & 0xff, (pxB >> 24) & 0xff);
    if (pxB != 0xFF0000FFu) {
        fprintf(stderr, "FAIL: texB expected 0xFF0000FF got 0x%08X\n", pxB);
        return 1;
    }
    printf("PASS [3]: f80 -> f80 MTLLoadActionLoad blit OK\n");

    // Frame 3: f80 -> f80 with MTLLoadActionDontCare
    // When CA_DISABLE_DIRTY_REGIONS=1 is set, v3 MUST skip redundant full-screen copy (pixel stays 0).
    // When unset, v3 MUST blit + upgrade to Load (pixel becomes 0xFF0000FF).
    const char *ca_env = getenv("CA_DISABLE_DIRTY_REGIONS");
    int full_redraw = (ca_env != NULL && ca_env[0] != '\0' && strcmp(ca_env, "0") != 0);
    {
        id<MTLCommandBuffer> cb = [q1 commandBuffer];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = texC;
        rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    uint32_t pxC = read_pixel_u32(surfC, 32, 32);
    printf("texC (f80 DontCare, full_redraw=%d) BGRA = (%u,%u,%u,%u)\n",
           full_redraw, pxC & 0xff, (pxC >> 8) & 0xff, (pxC >> 16) & 0xff, (pxC >> 24) & 0xff);
    if (full_redraw) {
        if (pxC != 0x00000000u) {
            fprintf(stderr, "FAIL: texC expected 0x00000000 (skip_fullredraw) got 0x%08X\n", pxC);
            return 1;
        }
        printf("PASS [4]: f80 -> f80 MTLLoadActionDontCare skipped redundant copy (CA_DISABLE_DIRTY_REGIONS=1)\n");
    } else {
        if (pxC != 0xFF0000FFu) {
            fprintf(stderr, "FAIL: texC expected 0xFF0000FF got 0x%08X\n", pxC);
            return 1;
        }
        printf("PASS [4]: f80 -> f80 MTLLoadActionDontCare blit + upgrade OK\n");
    }

    // Frame 4: cross-format f80 (texA, RenderTarget-only!) -> f94 (BGR10A2Unorm)
    // First re-commit texA so g_last_screen is definitely texA (RenderTarget-ONLY usage)
    {
        id<MTLCommandBuffer> cb = [q1 commandBuffer];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = texA;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 1.0, 1.0);
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    {
        id<MTLCommandBuffer> cb = [q1 commandBuffer];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = tex94;
        rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    uint32_t px94 = read_pixel_u32(surf94, 32, 32);
    uint32_t b10 = px94 & 0x3FFu;
    uint32_t g10 = (px94 >> 10) & 0x3FFu;
    uint32_t r10 = (px94 >> 20) & 0x3FFu;
    uint32_t a2  = (px94 >> 30) & 0x3u;
    printf("tex94 (f80->f94 shader) word=0x%08X BGR10A2=(%u,%u,%u,%u)\n", px94, b10, g10, r10, a2);
    if (!(b10 == 1023 && g10 == 0 && r10 == 0 && a2 == 3)) {
        fprintf(stderr, "FAIL: tex94 expected 0xC00003FF (1023,0,0,3)\n");
        return 1;
    }
    printf("PASS [5]: cross-format f80 -> f94 shader copy OK (with RenderTarget-only source wrapper!)\n");

    // Frame 5: cross-format f94 -> f80 back
    {
        id<MTLCommandBuffer> cb = [q1 commandBuffer];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = tex80Back;
        rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    uint32_t pxBack = read_pixel_u32(surf80_back, 32, 32);
    printf("tex80Back (f94->f80 shader) BGRA = (%u,%u,%u,%u)\n", pxBack & 0xff, (pxBack >> 8) & 0xff, (pxBack >> 16) & 0xff, (pxBack >> 24) & 0xff);
    if (pxBack != 0xFF0000FFu) {
        fprintf(stderr, "FAIL: tex80Back expected 0xFF0000FF got 0x%08X\n", pxBack);
        return 1;
    }
    printf("PASS [6]: cross-format f94 -> f80 shader copy OK\n");

    [texA release];
    [texB release];
    [texC release];
    [tex94 release];
    [tex80Back release];
    CFRelease(surfA);
    CFRelease(surfB);
    CFRelease(surfC);
    CFRelease(surf94);
    CFRelease(surf80_back);
    [q1 release];
    [q2 release];
    if (q3) [q3 release];
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: %s <before|after> <dylib>\n", argv[0]);
            return 2;
        }
        return run_test(argv[1], argv[2]);
    }
}
