#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <pthread.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

#define RINGSYNC_PATH "/Library/NullMoth/kbl-ringsync"
#define SCHEDWAIT_PATH "/Library/NullMoth/kbl-schedwait-us"
#define TARGETS_LOG_PATH "/tmp/kbl-targets.log"
#define PASSES_LOG_PATH "/tmp/kbl-passes.log"
#define DEFAULT_RING_NAME "CoreDisplay Scanout"
#define SURFACE_CACHE_SIZE 64
#define TARGET_LOG_MAX 64
#define PASS_LOG_MAX 256
#define COPY_PSO_MAX 8

static pthread_mutex_t g_queue_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_sync_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_cache_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_ring_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_log_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_pass_log_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_pso_mu = PTHREAD_MUTEX_INITIALIZER;

static char queue_key;
static char tgt_key;
static char sync_key;

static id<MTLTexture> g_last_screen = nil;

static int g_sched_wait = 0;
static int g_sched_polls = 600;
static int g_ringsync_off = -1;
static int g_full_redraw = -1;
static char g_ring_name[128] = DEFAULT_RING_NAME;
static uint32_t g_ring_refresh_n = 0;

static __thread int t_in_handler = 0;
static __thread int t_in_submit = 0;

typedef id (*new_queue_fn)(id, SEL);
typedef id (*new_queue_count_fn)(id, SEL, NSUInteger);
typedef id (*new_queue_desc_fn)(id, SEL, id);
typedef id (*render_enc_fn)(id, SEL, MTLRenderPassDescriptor *);
typedef void (*commit_fn)(id, SEL);
typedef BOOL (*submit_fn)(id, SEL);
typedef void (*commit_deadline_fn)(id, SEL, uint64_t);
typedef BOOL (*submit_deadline_fn)(id, SEL, uint64_t);
typedef void (*handler_fn)(id, SEL, MTLCommandBufferHandler);

static new_queue_fn real_plain = NULL;
static new_queue_count_fn real_count = NULL;
static new_queue_desc_fn real_desc = NULL;
static render_enc_fn real_enc = NULL;
static render_enc_fn real_par_enc = NULL;
static commit_fn real_commit = NULL;
static submit_fn real_submit = NULL;
static commit_deadline_fn real_commit_deadline = NULL;
static submit_deadline_fn real_submit_deadline = NULL;
static commit_fn real_commit_hold = NULL;
static handler_fn real_sched = NULL;
static handler_fn real_done = NULL;

struct surface_cache_entry {
    const void *tex;
    IOSurfaceID sid;
    char name[64];
};

static struct surface_cache_entry g_surface_cache[SURFACE_CACHE_SIZE];
static uint32_t g_surface_cache_next = 0;

static const void *g_seen_targets[TARGET_LOG_MAX];
static uint32_t g_seen_target_count = 0;
static uint32_t g_pass_log_count = 0;
static int g_pass_log_header_written = 0;

struct copy_pso_entry {
    id<MTLDevice> dev;
    MTLPixelFormat fmt;
    id<MTLRenderPipelineState> pso;
};

static struct copy_pso_entry g_copy_psos[COPY_PSO_MAX];
static int g_copy_pso_count = 0;
static id<MTLLibrary> g_copy_lib = nil;
static id<MTLDevice> g_copy_lib_dev = nil;

static NSString *const kCopyMSL =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"vertex float4 kbl_copy_vs(uint vid [[vertex_id]]) {\n"
    @"    const float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
    @"    return float4(pos[vid], 0.0, 1.0);\n"
    @"}\n"
    @"fragment float4 kbl_copy_fs(float4 pos [[position]], texture2d<float> src [[texture(0)]]) {\n"
    @"    return src.read(uint2(pos.xy));\n"
    @"}\n";

static int hook_method(Class cls, SEL sel, IMP repl, IMP *orig_out) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        return 0;
    }
    IMP prev = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(cls, sel, repl, types)) {
        *orig_out = prev;
    } else {
        *orig_out = method_setImplementation(m, repl);
    }
    return (*orig_out != NULL) ? 1 : 0;
}

static id shared_queue(id dev, id (^creator)(void)) {
    pthread_mutex_lock(&g_queue_mu);
    id q = objc_getAssociatedObject(dev, &queue_key);
    if (!q) {
        q = creator();
        if (q) {
            objc_setAssociatedObject(dev, &queue_key, q, OBJC_ASSOCIATION_RETAIN);
            [q release];
        }
    }
    id ret = q ? [q retain] : nil;
    pthread_mutex_unlock(&g_queue_mu);
    return ret;
}

static id fake_plain(id self, SEL _cmd) {
    return shared_queue(self, ^id {
        return real_plain(self, _cmd);
    });
}

static id fake_count(id self, SEL _cmd, NSUInteger count) {
    return shared_queue(self, ^id {
        return real_count(self, _cmd, count);
    });
}

static id fake_desc(id self, SEL _cmd, id desc) {
    return shared_queue(self, ^id {
        return real_desc(self, _cmd, desc);
    });
}

static void sched_poll(id self) {
    if (!g_sched_wait || t_in_handler > 0) {
        return;
    }
    for (int i = 0; i < g_sched_polls; i++) {
        if ([(id<MTLCommandBuffer>)self status] >= MTLCommandBufferStatusScheduled) {
            return;
        }
        usleep(50);
    }
}

static void note_committed_target(id self) {
    id<MTLTexture> tex = objc_getAssociatedObject(self, &tgt_key);
    if (!tex) {
        return;
    }
    pthread_mutex_lock(&g_sync_mu);
    if (g_last_screen != tex) {
        [g_last_screen release];
        g_last_screen = [tex retain];
    }
    pthread_mutex_unlock(&g_sync_mu);
}

static void fake_sched(id self, SEL _cmd, MTLCommandBufferHandler handler) {
    if (handler) {
        MTLCommandBufferHandler copied = [handler copy];
        MTLCommandBufferHandler wrapper = ^(id<MTLCommandBuffer> cb) {
            t_in_handler++;
            copied(cb);
            t_in_handler--;
        };
        real_sched(self, _cmd, wrapper);
        [copied release];
    } else {
        real_sched(self, _cmd, nil);
    }
}

static void fake_done(id self, SEL _cmd, MTLCommandBufferHandler handler) {
    if (handler) {
        MTLCommandBufferHandler copied = [handler copy];
        MTLCommandBufferHandler wrapper = ^(id<MTLCommandBuffer> cb) {
            t_in_handler++;
            copied(cb);
            t_in_handler--;
        };
        real_done(self, _cmd, wrapper);
        [copied release];
    } else {
        real_done(self, _cmd, nil);
    }
}

static void fake_commit(id self, SEL _cmd) {
    note_committed_target(self);
    real_commit(self, _cmd);
    if (!t_in_submit) {
        sched_poll(self);
    }
}

static BOOL fake_submit(id self, SEL _cmd) {
    note_committed_target(self);
    t_in_submit++;
    BOOL ok = real_submit(self, _cmd);
    t_in_submit--;
    sched_poll(self);
    return ok;
}

static void fake_commit_deadline(id self, SEL _cmd, uint64_t deadline) {
    note_committed_target(self);
    t_in_submit++;
    real_commit_deadline(self, _cmd, deadline);
    t_in_submit--;
    sched_poll(self);
}

static BOOL fake_submit_deadline(id self, SEL _cmd, uint64_t deadline) {
    note_committed_target(self);
    t_in_submit++;
    BOOL ok = real_submit_deadline(self, _cmd, deadline);
    t_in_submit--;
    sched_poll(self);
    return ok;
}

static void fake_commit_hold(id self, SEL _cmd) {
    note_committed_target(self);
    t_in_submit++;
    real_commit_hold(self, _cmd);
    t_in_submit--;
    sched_poll(self);
}

static int ringsync_disabled(void) {
    int v = __atomic_load_n(&g_ringsync_off, __ATOMIC_RELAXED);
    if (v >= 0) {
        return v;
    }
    v = (getenv("KBL_RINGSYNC_OFF") != NULL) ? 1 : 0;
    __atomic_store_n(&g_ringsync_off, v, __ATOMIC_RELAXED);
    return v;
}

static int full_redraw_enabled(void) {
    int v = __atomic_load_n(&g_full_redraw, __ATOMIC_RELAXED);
    if (v >= 0) {
        return v;
    }
    const char *e = getenv("CA_DISABLE_DIRTY_REGIONS");
    v = (e != NULL && e[0] != '\0' && strcmp(e, "0") != 0) ? 1 : 0;
    __atomic_store_n(&g_full_redraw, v, __ATOMIC_RELAXED);
    return v;
}

static void get_ring_name(char out[128]) {
    pthread_mutex_lock(&g_ring_mu);
    if ((g_ring_refresh_n++ & 63u) == 0u) {
        FILE *fp = fopen(RINGSYNC_PATH, "r");
        if (!fp) {
            strlcpy(g_ring_name, DEFAULT_RING_NAME, sizeof(g_ring_name));
        } else {
            char buf[128];
            if (fgets(buf, (int)sizeof(buf), fp)) {
                buf[strcspn(buf, "\r\n")] = '\0';
                strlcpy(g_ring_name, buf, sizeof(g_ring_name));
            } else {
                g_ring_name[0] = '\0';
            }
            fclose(fp);
        }
    }
    strlcpy(out, g_ring_name, 128);
    pthread_mutex_unlock(&g_ring_mu);
}

static void lookup_surface_name(id<MTLTexture> tex, IOSurfaceRef surf, char out[64]) {
    IOSurfaceID sid = surf ? IOSurfaceGetID(surf) : 0;
    const void *key = (const void *)tex;

    pthread_mutex_lock(&g_cache_mu);
    for (int i = 0; i < SURFACE_CACHE_SIZE; i++) {
        if (g_surface_cache[i].tex == key && g_surface_cache[i].sid == sid) {
            strlcpy(out, g_surface_cache[i].name, 64);
            pthread_mutex_unlock(&g_cache_mu);
            return;
        }
    }
    pthread_mutex_unlock(&g_cache_mu);

    char name[64];
    name[0] = '\0';
    if (surf) {
        CFTypeRef val = IOSurfaceCopyValue(surf, CFSTR("IOSurfaceName"));
        if (val) {
            if (CFGetTypeID(val) == CFStringGetTypeID()) {
                CFStringGetCString((CFStringRef)val, name, (CFIndex)sizeof(name), kCFStringEncodingUTF8);
            }
            CFRelease(val);
        }
    }

    pthread_mutex_lock(&g_cache_mu);
    uint32_t idx = g_surface_cache_next & (SURFACE_CACHE_SIZE - 1);
    g_surface_cache[idx].tex = key;
    g_surface_cache[idx].sid = sid;
    strlcpy(g_surface_cache[idx].name, name, sizeof(g_surface_cache[idx].name));
    g_surface_cache_next++;
    pthread_mutex_unlock(&g_cache_mu);

    strlcpy(out, name, 64);
}

static void note_target_log(id<MTLTexture> tex, IOSurfaceRef surf, const char *name) {
    const void *key = (const void *)tex;
    int should_log = 0;

    pthread_mutex_lock(&g_log_mu);
    for (uint32_t i = 0; i < g_seen_target_count; i++) {
        if (g_seen_targets[i] == key) {
            pthread_mutex_unlock(&g_log_mu);
            return;
        }
    }
    if (g_seen_target_count < TARGET_LOG_MAX) {
        g_seen_targets[g_seen_target_count++] = key;
        should_log = 1;
    }
    pthread_mutex_unlock(&g_log_mu);

    if (!should_log) {
        return;
    }
    int fd = open(TARGETS_LOG_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        return;
    }
    char line[256];
    int n = snprintf(line, sizeof(line), "%p %lux%lu f%d iosurface %d name '%s'\n",
                     (const void *)tex,
                     (unsigned long)tex.width,
                     (unsigned long)tex.height,
                     (int)tex.pixelFormat,
                     surf ? 1 : 0,
                     name ? name : "");
    if (n > 0) {
        if ((size_t)n >= sizeof(line)) {
            n = (int)sizeof(line) - 1;
        }
        (void)write(fd, line, (size_t)n);
    }
    close(fd);
}

static void note_pass_log(const char *kind,
                          id<MTLTexture> tex,
                          IOSurfaceID sid,
                          MTLLoadAction load_action,
                          const char *sync_mode,
                          id<MTLTexture> prev,
                          IOSurfaceID prev_sid) {
    uint32_t seq = 0;
    int need_header = 0;

    pthread_mutex_lock(&g_pass_log_mu);
    if (g_pass_log_count >= PASS_LOG_MAX) {
        pthread_mutex_unlock(&g_pass_log_mu);
        return;
    }
    seq = g_pass_log_count++;
    if (!g_pass_log_header_written) {
        g_pass_log_header_written = 1;
        need_header = 1;
    }
    pthread_mutex_unlock(&g_pass_log_mu);

    int fd = open(PASSES_LOG_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        return;
    }
    char buf[512];
    int n = 0;
    if (need_header) {
        const char *e1 = getenv("CA_DISABLE_DIRTY_REGIONS");
        const char *e2 = getenv("CA_DISABLE_PARTIAL_FLATTEN");
        const char *e3 = getenv("CA_DISABLE_SOFT_DIRTY_REGION");
        n = snprintf(buf, sizeof(buf),
                     "# env CA_DISABLE_DIRTY_REGIONS=%s CA_DISABLE_PARTIAL_FLATTEN=%s CA_DISABLE_SOFT_DIRTY_REGION=%s\n",
                     e1 ? e1 : "(unset)",
                     e2 ? e2 : "(unset)",
                     e3 ? e3 : "(unset)");
        if (n > 0) {
            if ((size_t)n >= sizeof(buf)) {
                n = (int)sizeof(buf) - 1;
            }
            (void)write(fd, buf, (size_t)n);
        }
    }
    n = snprintf(buf, sizeof(buf),
                 "%u %s tex=%p sid=%u %lux%lu f%d load=%d sync=%s prev=%p prev_sid=%u prev_f%d\n",
                 seq,
                 kind ? kind : "enc",
                 (const void *)tex,
                 (unsigned)sid,
                 (unsigned long)tex.width,
                 (unsigned long)tex.height,
                 (int)tex.pixelFormat,
                 (int)load_action,
                 sync_mode ? sync_mode : "none",
                 (const void *)prev,
                 (unsigned)prev_sid,
                 prev ? (int)prev.pixelFormat : 0);
    if (n > 0) {
        if ((size_t)n >= sizeof(buf)) {
            n = (int)sizeof(buf) - 1;
        }
        (void)write(fd, buf, (size_t)n);
    }
    close(fd);
}

static id<MTLRenderPipelineState> get_copy_pso(id<MTLDevice> dev, MTLPixelFormat dst_fmt) {
    if (!dev) {
        return nil;
    }
    pthread_mutex_lock(&g_pso_mu);
    for (int i = 0; i < g_copy_pso_count; i++) {
        if (g_copy_psos[i].dev == dev && g_copy_psos[i].fmt == dst_fmt) {
            id<MTLRenderPipelineState> hit = g_copy_psos[i].pso ? [g_copy_psos[i].pso retain] : nil;
            pthread_mutex_unlock(&g_pso_mu);
            return hit;
        }
    }

    if (!g_copy_lib || g_copy_lib_dev != dev) {
        NSError *libErr = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kCopyMSL options:nil error:&libErr];
        if (!lib) {
            os_log(OS_LOG_DEFAULT, "kbl_onequeue: copy MSL compile failed: %{public}s",
                   libErr ? [[libErr localizedDescription] UTF8String] : "unknown");
            pthread_mutex_unlock(&g_pso_mu);
            return nil;
        }
        [g_copy_lib release];
        g_copy_lib = lib;
        g_copy_lib_dev = dev;
    }

    id<MTLFunction> vs = [g_copy_lib newFunctionWithName:@"kbl_copy_vs"];
    id<MTLFunction> fs = [g_copy_lib newFunctionWithName:@"kbl_copy_fs"];
    id<MTLRenderPipelineState> pso = nil;
    if (vs && fs) {
        MTLRenderPipelineDescriptor *rpd = [[MTLRenderPipelineDescriptor alloc] init];
        rpd.vertexFunction = vs;
        rpd.fragmentFunction = fs;
        rpd.colorAttachments[0].pixelFormat = dst_fmt;
        rpd.colorAttachments[0].blendingEnabled = NO;
        NSError *psoErr = nil;
        pso = [dev newRenderPipelineStateWithDescriptor:rpd error:&psoErr];
        if (!pso) {
            os_log(OS_LOG_DEFAULT, "kbl_onequeue: copy PSO failed for fmt %lu: %{public}s",
                   (unsigned long)dst_fmt,
                   psoErr ? [[psoErr localizedDescription] UTF8String] : "unknown");
        }
        [rpd release];
    }
    [vs release];
    [fs release];

    if (pso && g_copy_pso_count < COPY_PSO_MAX) {
        g_copy_psos[g_copy_pso_count].dev = dev;
        g_copy_psos[g_copy_pso_count].fmt = dst_fmt;
        g_copy_psos[g_copy_pso_count].pso = [pso retain];
        g_copy_pso_count++;
    }
    pthread_mutex_unlock(&g_pso_mu);
    return pso;
}

static int copy_texture_via_shader(id cmd_buf, id<MTLTexture> prev, id<MTLTexture> tex) {
    if (!real_enc || !cmd_buf || !prev || !tex) {
        return 0;
    }
    id<MTLDevice> dev = [(id<MTLCommandBuffer>)cmd_buf device];
    id<MTLRenderPipelineState> pso = get_copy_pso(dev, tex.pixelFormat);
    if (!pso) {
        return 0;
    }

    id<MTLTexture> src = nil;
    int wrapped = 0;
    if ((prev.usage & MTLTextureUsageShaderRead) != 0) {
        src = [prev retain];
    } else {
        IOSurfaceRef prev_surf = prev.iosurface;
        if (!prev_surf) {
            [pso release];
            return 0;
        }
        MTLTextureDescriptor *td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:prev.pixelFormat
                                                               width:prev.width
                                                              height:prev.height
                                                           mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        src = [dev newTextureWithDescriptor:td iosurface:prev_surf plane:0];
        wrapped = 1;
    }

    int ok = 0;
    if (src) {
        MTLRenderPassDescriptor *copy_rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        copy_rpd.colorAttachments[0].texture = tex;
        copy_rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        copy_rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc =
            real_enc(cmd_buf, @selector(renderCommandEncoderWithDescriptor:), copy_rpd);
        if (enc) {
            [enc setRenderPipelineState:pso];
            [enc setFragmentTexture:src atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            ok = 1;
        }
        [src release];
    }
    (void)wrapped;
    [pso release];
    return ok;
}

static void sync_scanout_if_needed(id cmd_buf, MTLRenderPassDescriptor *desc, const char *kind) {
    if (ringsync_disabled() || !desc) {
        return;
    }
    MTLRenderPassColorAttachmentDescriptor *att0 = desc.colorAttachments[0];
    id<MTLTexture> tex = att0 ? att0.texture : nil;
    if (!tex) {
        return;
    }
    IOSurfaceRef surf = tex.iosurface;
    if (!surf || tex.textureType != MTLTextureType2D) {
        return;
    }

    char surf_name[64];
    lookup_surface_name(tex, surf, surf_name);
    note_target_log(tex, surf, surf_name);

    char ring_name[128];
    get_ring_name(ring_name);
    if (ring_name[0] == '\0' || strcmp(surf_name, ring_name) != 0) {
        return;
    }

    IOSurfaceID sid = IOSurfaceGetID(surf);
    objc_setAssociatedObject(cmd_buf, &tgt_key, tex, OBJC_ASSOCIATION_RETAIN);

    MTLLoadAction orig_load = att0.loadAction;
    const char *sync_mode = "skip_load";
    id<MTLTexture> logged_prev = nil;
    IOSurfaceID logged_prev_sid = 0;

    if (orig_load == MTLLoadActionDontCare && full_redraw_enabled()) {
        note_pass_log(kind, tex, sid, orig_load, "skip_fullredraw", nil, 0);
        return;
    }

    if (orig_load == MTLLoadActionLoad || orig_load == MTLLoadActionDontCare) {
        if (objc_getAssociatedObject(cmd_buf, &sync_key) == tex) {
            sync_mode = "already";
        } else {
            pthread_mutex_lock(&g_sync_mu);
            id<MTLTexture> prev = g_last_screen ? [g_last_screen retain] : nil;
            pthread_mutex_unlock(&g_sync_mu);

            logged_prev = prev;
            IOSurfaceRef prev_surf = prev ? prev.iosurface : NULL;
            IOSurfaceID prev_sid = prev_surf ? IOSurfaceGetID(prev_surf) : 0;
            logged_prev_sid = prev_sid;

            if (!prev) {
                sync_mode = "no_prev";
            } else if (prev == tex) {
                sync_mode = "same_tex";
            } else if (prev.width != tex.width || prev.height != tex.height) {
                sync_mode = "diff_size";
            } else if (prev_sid != 0 && prev_sid == sid) {
                sync_mode = "same_sid";
                objc_setAssociatedObject(cmd_buf, &sync_key, tex, OBJC_ASSOCIATION_RETAIN);
            } else if (prev.pixelFormat == tex.pixelFormat) {
                id<MTLBlitCommandEncoder> blit = [(id<MTLCommandBuffer>)cmd_buf blitCommandEncoder];
                if (blit) {
                    [blit copyFromTexture:prev
                              sourceSlice:0
                              sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(tex.width, tex.height, 1)
                                toTexture:tex
                         destinationSlice:0
                         destinationLevel:0
                        destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                    sync_mode = "blit";
                    if (orig_load == MTLLoadActionDontCare) {
                        att0.loadAction = MTLLoadActionLoad;
                    }
                    objc_setAssociatedObject(cmd_buf, &sync_key, tex, OBJC_ASSOCIATION_RETAIN);
                } else {
                    sync_mode = "blit_fail";
                }
            } else {
                if (copy_texture_via_shader(cmd_buf, prev, tex)) {
                    sync_mode = "shader";
                    if (orig_load == MTLLoadActionDontCare) {
                        att0.loadAction = MTLLoadActionLoad;
                    }
                    objc_setAssociatedObject(cmd_buf, &sync_key, tex, OBJC_ASSOCIATION_RETAIN);
                } else {
                    sync_mode = "shader_fail";
                }
            }

            note_pass_log(kind, tex, sid, orig_load, sync_mode, logged_prev, logged_prev_sid);
            [prev release];
            return;
        }
    }

    note_pass_log(kind, tex, sid, orig_load, sync_mode, logged_prev, logged_prev_sid);
}

static id fake_enc(id self, SEL _cmd, MTLRenderPassDescriptor *desc) {
    sync_scanout_if_needed(self, desc, "enc");
    return real_enc(self, _cmd, desc);
}

static id fake_par_enc(id self, SEL _cmd, MTLRenderPassDescriptor *desc) {
    sync_scanout_if_needed(self, desc, "par");
    return real_par_enc(self, _cmd, desc);
}

static void load_schedwait_config(void) {
    g_sched_wait = 0;
    if (getenv("KBL_SCHEDWAIT_OFF") != NULL) {
        return;
    }
    FILE *fp = fopen(SCHEDWAIT_PATH, "r");
    if (!fp) {
        return;
    }
    long us = 0;
    if (fscanf(fp, "%ld", &us) == 1 && us > 0 && us <= 50000) {
        g_sched_wait = 1;
        g_sched_polls = (us >= 100) ? (int)(us / 50) : 2;
    }
    fclose(fp);
}

static int install_hooks(void) {
    Class dev_cls = objc_getClass("MTLIGAccelDevice");
    Class cb_cls = objc_getClass("MTLIGAccelCommandBuffer");
    if (!dev_cls || !cb_cls) {
        return 0;
    }

    load_schedwait_config();

    int ok_sched = hook_method(cb_cls, @selector(addScheduledHandler:), (IMP)fake_sched, (IMP *)&real_sched);
    int ok_done = hook_method(cb_cls, @selector(addCompletedHandler:), (IMP)fake_done, (IMP *)&real_done);
    if (!ok_sched || !ok_done) {
        g_sched_wait = 0;
    }

    int ok_commit = hook_method(cb_cls, @selector(commit), (IMP)fake_commit, (IMP *)&real_commit);
    int ok_submit = hook_method(cb_cls, sel_registerName("commitAndWaitUntilSubmitted"), (IMP)fake_submit, (IMP *)&real_submit);
    int ok_cdl = hook_method(cb_cls, sel_registerName("commitWithDeadline:"), (IMP)fake_commit_deadline, (IMP *)&real_commit_deadline);
    int ok_sdl = hook_method(cb_cls, sel_registerName("commitAndWaitUntilSubmittedWithDeadline:"), (IMP)fake_submit_deadline, (IMP *)&real_submit_deadline);
    int ok_hold = hook_method(cb_cls, sel_registerName("commitAndHold"), (IMP)fake_commit_hold, (IMP *)&real_commit_hold);
    int ok_enc = hook_method(cb_cls, @selector(renderCommandEncoderWithDescriptor:), (IMP)fake_enc, (IMP *)&real_enc);
    int ok_par = hook_method(cb_cls, sel_registerName("parallelRenderCommandEncoderWithDescriptor:"), (IMP)fake_par_enc, (IMP *)&real_par_enc);

    int ok_plain = hook_method(dev_cls, @selector(newCommandQueue), (IMP)fake_plain, (IMP *)&real_plain);
    int ok_count = hook_method(dev_cls, @selector(newCommandQueueWithMaxCommandBufferCount:), (IMP)fake_count, (IMP *)&real_count);
    int ok_desc = hook_method(dev_cls, sel_registerName("newCommandQueueWithDescriptor:"), (IMP)fake_desc, (IMP *)&real_desc);

    const char *ca_dirty = getenv("CA_DISABLE_DIRTY_REGIONS");
    os_log(OS_LOG_DEFAULT,
           "kbl_onequeue v3: installed (q=%d/%d/%d enc=%d par=%d c=%d/%d cdl=%d sdl=%d hold=%d sched_wait=%d CA_DISABLE_DIRTY_REGIONS=%{public}s)",
           ok_plain, ok_count, ok_desc, ok_enc, ok_par, ok_commit, ok_submit, ok_cdl, ok_sdl, ok_hold,
           g_sched_wait, ca_dirty ? ca_dirty : "(unset)");
    return 1;
}

static void *wait_for_class(void *unused) {
    (void)unused;
    for (int i = 0; i < 5000; i++) {
        if (install_hooks()) {
            return NULL;
        }
        usleep(1000);
    }
    os_log(OS_LOG_DEFAULT, "kbl_onequeue v3: driver class never appeared - not installed");
    return NULL;
}

__attribute__((constructor))
static void kbl_onequeue_init(void) {
    const char *prog = getprogname();
    int is_ws = (prog && strcmp(prog, "WindowServer") == 0);
    if (!is_ws && getenv("KBL_ONEQUEUE_TEST") == NULL) {
        return;
    }
    if (getenv("KBL_ONEQUEUE_OFF") != NULL) {
        return;
    }
    if (!install_hooks()) {
        pthread_t th;
        if (pthread_create(&th, NULL, wait_for_class, NULL) == 0) {
            pthread_detach(th);
        }
    }
}
