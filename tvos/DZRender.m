// Runs Butterchurn in JavaScriptCore on its own thread, with the WebGL calls it needs
// mapped to OpenGL ES 3 and its heaviest loops done in C.
#define GLES_SILENCE_DEPRECATION 1
#import "DZRender.h"
#import <JavaScriptCore/JavaScriptCore.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <stdatomic.h>
#import <mach/mach_time.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wparentheses"
#include "equations.h"
#pragma clang diagnostic pop

#pragma mark - JavaScript helpers

typedef JSContextRef Ctx;
typedef const JSValueRef *Args;
static __weak DZRenderView *gView;      // only one visualizer exists at a time
static GLuint gScreenFramebuffer;
static dispatch_queue_t gCompileQueue;
static EAGLContext *gCompileContext;
static NSMutableDictionary<NSNumber *, NSNumber *> *gCompiled;
static int gNextToken;
static _Atomic NSInteger gAppState;     // UIApplicationState, readable from the render thread
static BOOL gPointerIncludesOffset;     // depends on the JavaScriptCore version

static void Log(NSString *m) { DZRenderView *v = gView; if (v.onLog) v.onLog(m); }
static double Num(Ctx c, Args a, size_t n, size_t i) {   // null, undefined and NaN become 0
    if (i >= n) return 0;
    double d = JSValueToNumber(c, a[i], NULL);
    return isfinite(d) ? d : 0;
}
static GLint Loc(Ctx c, Args a, size_t n, size_t i) {    // a missing location is -1, never 0
    if (i >= n || !JSValueIsNumber(c, a[i])) return -1;
    double d = JSValueToNumber(c, a[i], NULL);
    return isfinite(d) ? (GLint)d : -1;
}
static JSValueRef Number(Ctx c, double d) { return JSValueMakeNumber(c, d); }
static char *Str(Ctx c, Args a, size_t n, size_t i) {    // free() the result
    if (i >= n) return strdup("");
    JSStringRef s = JSValueToStringCopy(c, a[i], NULL);
    if (!s) return strdup("");
    size_t max = JSStringGetMaximumUTF8CStringSize(s);
    char *b = malloc(max); JSStringGetUTF8CString(s, b, max); JSStringRelease(s);
    return b;
}
typedef struct { void *p; size_t bytes; JSTypedArrayType type; } Array;
static Array Typed(Ctx c, JSValueRef v) {
    Array r = {0};
    if (!v) return r;
    r.type = JSValueGetTypedArrayType(c, v, NULL);
    if (r.type == kJSTypedArrayTypeNone || r.type == kJSTypedArrayTypeArrayBuffer) return r;
    JSObjectRef o = (JSObjectRef)v;
    r.p = JSObjectGetTypedArrayBytesPtr(c, o, NULL);
    r.bytes = JSObjectGetTypedArrayByteLength(c, o, NULL);
    if (r.p && !gPointerIncludesOffset) r.p = (char *)r.p + JSObjectGetTypedArrayByteOffset(c, o, NULL);
    return r;
}
static int Floats(Ctx c, JSValueRef v, float *out, int max) {   // typed or plain array
    Array t = Typed(c, v);
    if (t.type == kJSTypedArrayTypeFloat32Array) {
        int n = MIN(max, (int)(t.bytes / 4)); memcpy(out, t.p, n * 4); return n;
    }
    if (!JSValueIsObject(c, v)) return 0;
    int n = 0;
    for (; n < max; n++) {
        JSValueRef e = JSObjectGetPropertyAtIndex(c, (JSObjectRef)v, n, NULL);
        if (JSValueIsUndefined(c, e)) break;
        out[n] = (float)JSValueToNumber(c, e, NULL);
    }
    return n;
}
#define F(name) static JSValueRef name(Ctx c, JSObjectRef callee, JSObjectRef me, size_t n, Args a, JSValueRef *ex)
#define N(i) Num(c, a, n, i)
#define UNDEF JSValueMakeUndefined(c)

#pragma mark - Shaders

// Two things browsers do for WebGL shaders: treat texture lookups as full precision, and set
// local variables to zero. Some presets read a variable before writing it and turn black otherwise.
static NSString *Prepare(const char *source) {
    static NSRegularExpression *local; static dispatch_once_t once;
    dispatch_once(&once, ^{
        local = [NSRegularExpression regularExpressionWithPattern:@"(^|[;{}])(\\s*)(float|vec[234]|mat[234]) (\\w+)\\s*;" options:0 error:nil];
    });
    NSMutableString *s = [[@(source) stringByReplacingOccurrencesOfString:@"mediump sampler" withString:@"highp sampler"] mutableCopy];
    NSRange start = [s rangeOfString:@"void main"];
    if (start.location == NSNotFound) return s;
    // Twice, because neighbouring declarations share the ';' between them.
    for (int i = 0; i < 2; i++)
        [local replaceMatchesInString:s options:0 range:NSMakeRange(start.location, s.length - start.location) withTemplate:@"$1$2$3 $4 = $3(0.0);"];
    return s;
}
static GLuint Compile(GLenum type, const char *source, NSString *what) {
    NSString *s = Prepare(source);
    const char *text = s.UTF8String;
    GLuint sh = glCreateShader(type);
    glShaderSource(sh, 1, &text, NULL); glCompileShader(sh);
    GLint ok = 0; glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) { char log[600] = ""; glGetShaderInfoLog(sh, sizeof log, NULL, log); Log([NSString stringWithFormat:@"shader error (%@): %s", what, log]); }
    return sh;
}
static BOOL Link(GLuint p, NSString *what) {
    glLinkProgram(p);
    GLint ok = 0; glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { char log[600] = ""; glGetProgramInfoLog(p, sizeof log, NULL, log); Log([NSString stringWithFormat:@"link error (%@): %s", what, log]); }
    return ok;
}
F(g_shaderSource) {
    char *s = Str(c, a, n, 1);
    NSString *t = Prepare(s);
    const char *u = t.UTF8String; glShaderSource((GLuint)N(0), 1, &u, NULL); free(s); return UNDEF;
}
F(g_compileShader) {
    GLuint s = N(0); glCompileShader(s);
    GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) { char log[600] = ""; glGetShaderInfoLog(s, sizeof log, NULL, log); Log([NSString stringWithFormat:@"shader error: %s", log]); }
    return UNDEF;
}
F(g_linkProgram) { Link(N(0), @"built-in"); return UNDEF; }

// Compile on another thread with a shared context, so switching presets never blocks drawing.
F(g_compileAsync) {
    char *vs = Str(c, a, n, 0), *fs = Str(c, a, n, 1), *name = Str(c, a, n, 2);
    NSNumber *token = @(++gNextToken); NSString *what = @(name); free(name);
    EAGLContext *ctx = gCompileContext; NSMutableDictionary *results = gCompiled;
    dispatch_async(gCompileQueue, ^{
        [EAGLContext setCurrentContext:ctx];
        GLuint v = Compile(GL_VERTEX_SHADER, vs, what), f = Compile(GL_FRAGMENT_SHADER, fs, what), p = glCreateProgram();
        glAttachShader(p, v); glAttachShader(p, f);
        BOOL ok = Link(p, what);
        glDeleteShader(v); glDeleteShader(f);
        glFlush();
        @synchronized (results) { results[token] = ok ? @(p) : @(-1); }
        [EAGLContext setCurrentContext:nil];
        free(vs); free(fs);
    });
    return Number(c, token.intValue);
}
F(g_compiled) {   // 0 = still working, -1 = failed, otherwise the program
    NSNumber *token = @((int)N(0)), *r;
    @synchronized (gCompiled) { r = gCompiled[token]; if (r) [gCompiled removeObjectForKey:token]; }
    return Number(c, r ? r.intValue : 0);
}

#pragma mark - WebGL subset

F(g_createShader) { return Number(c, glCreateShader(N(0))); }
F(g_deleteShader) { glDeleteShader(N(0)); return UNDEF; }
F(g_createProgram) { return Number(c, glCreateProgram()); }
F(g_deleteProgram) { glDeleteProgram(N(0)); return UNDEF; }
F(g_attachShader) { glAttachShader(N(0), N(1)); return UNDEF; }
F(g_useProgram) { glUseProgram(N(0)); return UNDEF; }
F(g_getUniformLocation) { char *s = Str(c, a, n, 1); GLint l = glGetUniformLocation(N(0), s); free(s); return Number(c, l); }
F(g_getAttribLocation) { char *s = Str(c, a, n, 1); GLint l = glGetAttribLocation(N(0), s); free(s); return Number(c, l); }
F(g_uniform1f) { glUniform1f(Loc(c, a, n, 0), N(1)); return UNDEF; }
F(g_uniform1i) { glUniform1i(Loc(c, a, n, 0), N(1)); return UNDEF; }
F(g_uniform2fv) { float v[64]; int k = Floats(c, a[1], v, 64); if (k > 1) glUniform2fv(Loc(c, a, n, 0), k / 2, v); return UNDEF; }
F(g_uniform4fv) { float v[128]; int k = Floats(c, a[1], v, 128); if (k > 3) glUniform4fv(Loc(c, a, n, 0), k / 4, v); return UNDEF; }
F(g_createBuffer) { GLuint b; glGenBuffers(1, &b); return Number(c, b); }
F(g_bindBuffer) { glBindBuffer(N(0), N(1)); return UNDEF; }
F(g_bufferData) {
    Array t = Typed(c, a[1]);
    if (t.p) glBufferData(N(0), t.bytes, t.p, N(2)); else glBufferData(N(0), N(1), NULL, N(2));
    return UNDEF;
}
F(g_bufferSubData) { Array t = Typed(c, a[2]); if (t.p) glBufferSubData(N(0), N(1), t.bytes, t.p); return UNDEF; }
F(g_vertexAttribPointer) {
    GLint l = Loc(c, a, n, 0);
    if (l >= 0) glVertexAttribPointer(l, N(1), N(2), N(3) != 0, N(4), (void *)(intptr_t)N(5));
    return UNDEF;
}
F(g_enableVertexAttribArray) { GLint l = Loc(c, a, n, 0); if (l >= 0) glEnableVertexAttribArray(l); return UNDEF; }
F(g_createTexture) { GLuint t; glGenTextures(1, &t); return Number(c, t); }
F(g_deleteTexture) { GLuint t = N(0); glDeleteTextures(1, &t); return UNDEF; }
F(g_activeTexture) { glActiveTexture(N(0)); return UNDEF; }
F(g_bindTexture) { glBindTexture(N(0), N(1)); return UNDEF; }
F(g_generateMipmap) { glGenerateMipmap(N(0)); return UNDEF; }
F(g_texParameteri) { glTexParameteri(N(0), N(1), N(2)); return UNDEF; }
F(g_texParameterf) { glTexParameterf(N(0), N(1), N(2)); return UNDEF; }
F(g_pixelStorei) { if (N(0) == GL_UNPACK_ALIGNMENT) glPixelStorei(GL_UNPACK_ALIGNMENT, N(1)); return UNDEF; }
F(g_texImage2D) {   // always the nine-argument form
    Array t = n > 8 ? Typed(c, a[8]) : (Array){0};
    int w = N(3), h = N(4);
    glTexImage2D(N(0), N(1), N(2), w, h, 0, N(6), N(7), t.p && t.bytes >= (size_t)w * h * 4 ? t.p : NULL);
    return UNDEF;
}
F(g_texImage3D) {
    Array t = n > 9 ? Typed(c, a[9]) : (Array){0};
    int w = N(3), h = N(4), d = N(5);
    glTexImage3D(N(0), N(1), N(2), w, h, d, 0, N(7), N(8), t.p && t.bytes >= (size_t)w * h * d * 4 ? t.p : NULL);
    return UNDEF;
}
F(g_createSampler) { GLuint s; glGenSamplers(1, &s); return Number(c, s); }
F(g_bindSampler) { glBindSampler(N(0), N(1)); return UNDEF; }
F(g_samplerParameteri) { glSamplerParameteri(N(0), N(1), N(2)); return UNDEF; }
F(g_createFramebuffer) { GLuint f; glGenFramebuffers(1, &f); return Number(c, f); }
F(g_deleteFramebuffer) { GLuint f = N(0); glDeleteFramebuffers(1, &f); return UNDEF; }
F(g_bindFramebuffer) { GLuint f = N(1); glBindFramebuffer(N(0), f ?: gScreenFramebuffer); return UNDEF; }
F(g_framebufferTexture2D) { glFramebufferTexture2D(N(0), N(1), N(2), N(3), N(4)); return UNDEF; }
F(g_viewport) { glViewport(N(0), N(1), N(2), N(3)); return UNDEF; }
F(g_clear) { glClear(N(0)); return UNDEF; }
F(g_clearColor) { glClearColor(N(0), N(1), N(2), N(3)); return UNDEF; }
F(g_enable) { glEnable(N(0)); return UNDEF; }
F(g_disable) { glDisable(N(0)); return UNDEF; }
F(g_blendFunc) { glBlendFunc(N(0), N(1)); return UNDEF; }
F(g_blendEquation) { glBlendEquation(N(0)); return UNDEF; }
F(g_lineWidth) { glLineWidth(N(0)); return UNDEF; }
F(g_drawArrays) { glDrawArrays(N(0), N(1), N(2)); return UNDEF; }
F(g_drawElements) { glDrawElements(N(0), N(1), N(2), (void *)(intptr_t)N(3)); return UNDEF; }
F(g_getParameter) { GLfloat f = 0; glGetFloatv(N(0), &f); return Number(c, f); }
F(g_getError) { return Number(c, glGetError()); }

static const struct { const char *name; JSObjectCallAsFunctionCallback fn; } kGL[] = {
#define G(x) {#x, g_##x}
    G(shaderSource), G(compileShader), G(linkProgram), G(compileAsync), G(compiled), G(createShader), G(deleteShader), G(createProgram),
    G(deleteProgram), G(attachShader), G(useProgram), G(getUniformLocation), G(getAttribLocation), G(uniform1f), G(uniform1i),
    G(uniform2fv), G(uniform4fv), G(createBuffer), G(bindBuffer), G(bufferData), G(bufferSubData), G(vertexAttribPointer),
    G(enableVertexAttribArray), G(createTexture), G(deleteTexture), G(activeTexture), G(bindTexture), G(generateMipmap),
    G(texParameteri), G(texParameterf), G(pixelStorei), G(texImage2D), G(texImage3D), G(createSampler), G(bindSampler),
    G(samplerParameteri), G(createFramebuffer), G(deleteFramebuffer), G(bindFramebuffer), G(framebufferTexture2D), G(viewport),
    G(clear), G(clearColor), G(enable), G(disable), G(blendFunc), G(blendEquation), G(lineWidth), G(drawArrays), G(drawElements),
    G(getParameter), G(getError),
#undef G
};
static const struct { const char *name; int value; } kConstants[] = {
#define K(x) {#x, GL_##x}
    K(ARRAY_BUFFER), K(BLEND), K(CLAMP_TO_EDGE), K(COLOR_ATTACHMENT0), K(COLOR_BUFFER_BIT), K(DYNAMIC_DRAW), K(ELEMENT_ARRAY_BUFFER),
    K(FLOAT), K(FRAGMENT_SHADER), K(FRAMEBUFFER), K(FUNC_ADD), K(HIGH_FLOAT), K(LINE_STRIP), K(LINEAR), K(LINEAR_MIPMAP_LINEAR), K(LINES),
    K(MEDIUM_FLOAT), K(NEAREST), K(NEAREST_MIPMAP_NEAREST), K(ONE), K(ONE_MINUS_SRC_ALPHA), K(POINTS), K(REPEAT), K(RGBA), K(SRC_ALPHA),
    K(STATIC_DRAW), K(TEXTURE_2D), K(TEXTURE_3D), K(TEXTURE_MAG_FILTER), K(TEXTURE_MIN_FILTER), K(TEXTURE_WRAP_R), K(TEXTURE_WRAP_S),
    K(TEXTURE_WRAP_T), K(TRIANGLE_FAN), K(TRIANGLE_STRIP), K(TRIANGLES), K(UNPACK_ALIGNMENT), K(UNSIGNED_BYTE), K(UNSIGNED_SHORT),
    K(VERTEX_SHADER),
#undef K
};

#pragma mark - Heavy loops in C

F(n_log) { char *s = Str(c, a, n, 0); Log(@(s)); free(s); return UNDEF; }
F(n_now) { return Number(c, CACurrentMediaTime() * 1000); }

F(n_find) {   // find(kind, source): index of the translated equation or -1
    char *k = Str(c, a, n, 0), *s = Str(c, a, n, 1);
    int i = FindEquation(k[0], s); free(k); free(s); return Number(c, i);
}
F(n_names) {
    int i = N(0), count = kEquations[i].count;
    JSObjectRef arr = JSObjectMakeArray(c, 0, NULL, NULL);
    for (int k = 0; k < count; k++) {
        JSStringRef s = JSStringCreateWithUTF8CString(kEquations[i].names[k]);
        JSObjectSetPropertyAtIndex(c, arr, k, JSValueMakeString(c, s), NULL); JSStringRelease(s);
    }
    return arr;
}

// Decode the engine's small built-in pictures.
F(n_image) {
    char *s = Str(c, a, n, 0); NSString *url = @(s); free(s);
    NSData *d = [[NSData alloc] initWithBase64EncodedString:[url componentsSeparatedByString:@","].lastObject options:0];
    CGImageRef img = d ? [UIImage imageWithData:d].CGImage : NULL;
    if (!img) { Log(@"image could not be decoded"); return JSValueMakeNull(c); }
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    uint8_t *px = calloc(w * h, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef g = CGBitmapContextCreate(px, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(g, CGRectMake(0, 0, w, h), img);
    CGContextRelease(g); CGColorSpaceRelease(cs);
    JSObjectRef arr = JSObjectMakeTypedArray(c, kJSTypedArrayTypeUint8Array, w * h * 4, NULL);
    Array t = Typed(c, arr); if (t.p) memcpy(t.p, px, t.bytes);
    free(px);
    return arr;
}

// fft(samples Int8Array[1024], out Float32Array[512]): same maths and scaling as Butterchurn's FFT.
F(n_fft) {
    enum { SIZE = 1024, OUT = 512 };
    static uint16_t rev[SIZE]; static float eq[OUT], tab[2][10]; static BOOL ready;
    if (!ready) {
        for (int i = 0; i < SIZE; i++) rev[i] = i;
        for (int i = 0, j = 0; i < SIZE; i++) {
            if (j > i) { uint16_t t = rev[i]; rev[i] = rev[j]; rev[j] = t; }
            int m = SIZE >> 1;
            while (m >= 1 && j >= m) { j -= m; m >>= 1; }
            j += m;
        }
        for (int i = 0; i < OUT; i++) eq[i] = -0.02 * log((OUT - i) / (double)OUT);
        for (int i = 0, d = 2; d <= SIZE; i++, d <<= 1) { tab[0][i] = cos(-2 * M_PI / d); tab[1][i] = sin(-2 * M_PI / d); }
        ready = YES;
    }
    Array in = Typed(c, a[0]), out = Typed(c, a[1]);
    if (!in.p || !out.p || in.bytes < SIZE || out.bytes < OUT * 4) return UNDEF;
    float re[SIZE], im[SIZE] = {0};
    for (int i = 0; i < SIZE; i++) re[i] = ((int8_t *)in.p)[rev[i]];
    for (int d = 2, t = 0; d <= SIZE; d <<= 1, t++) {
        double wpr = tab[0][t], wpi = tab[1][t], wr = 1, wi = 0; int h = d >> 1;
        for (int m = 0; m < h; m++) {
            for (int i = m; i < SIZE; i += d) {
                int j = i + h;
                double x = wr * re[j] - wi * im[j], y = wr * im[j] + wi * re[j];
                re[j] = re[i] - x; im[j] = im[i] - y; re[i] += x; im[i] += y;
            }
            double w = wr; wr = w * wpr - wi * wpi; wi = wi * wpr + w * wpi;
        }
    }
    for (int i = 0; i < OUT; i++) ((float *)out.p)[i] = eq[i] * sqrt((double)re[i] * re[i] + (double)im[i] * im[i]);
    return UNDEF;
}

static Mem Memory(Ctx c, JSValueRef own, JSValueRef shared) {
    Array o = Typed(c, own), s = Typed(c, shared);
    return (Mem){{o.p, o.p ? (int)(o.bytes / 8) : 0}, {s.p, s.p ? (int)(s.bytes / 8) : 0}};
}

// pixel(id, vars, own, shared, params, uvs, colors, infoA, infoC): the warp mesh.
F(n_pixel) {
    int id = N(0); Array V = Typed(c, a[1]), P = Typed(c, a[4]), U = Typed(c, a[5]), C = Typed(c, a[6]), IA = Typed(c, a[7]), IC = Typed(c, a[8]);
    if (!V.p || !P.p || !U.p || !C.p || !IA.p || !IC.p) return UNDEF;
    Mem m = Memory(c, a[2], a[3]);
    double *v = V.p, *p = P.p, base[14]; float *uv = U.p, *col = C.p, *ia = IA.p, *ic = IC.p;
    memcpy(base, v, sizeof base);
    int gx = p[0], gz = p[1]; double ax = p[2], ay = p[3], T = p[4], S = p[5], progress = p[7]; BOOL blending = p[6] != 0;
    if (U.bytes < (size_t)(gx + 1) * (gz + 1) * 8) return UNDEF;
    double f0 = 11.68 + 4 * cos(T * 1.413 + 10), f1 = 8.77 + 3 * cos(T * 1.113 + 7),
           f2 = 10.54 + 3 * cos(T * 1.233 + 3), f3 = 11.49 + 4 * cos(T * 0.933 + 5);
    EquationFn fn = id >= 0 ? kEquations[id].fn : NULL;
    for (int iz = 0, k = 0; iz <= gz; iz++) for (int ix = 0; ix <= gx; ix++, k++) {
        double x = ix / (double)gx * 2 - 1, y = iz / (double)gz * 2 - 1, rad = sqrt(x * x * ax * ax + y * y * ay * ay);
        if (fn) {
            double ang = 0;
            if (!(iz * 2 == gz && ix * 2 == gx)) { ang = atan2(y * ay, x * ax); if (ang < 0) ang += 2 * M_PI; }
            memcpy(v, base, sizeof base);
            v[0] = x * 0.5 * ax + 0.5; v[1] = y * -0.5 * ay + 0.5; v[2] = rad; v[3] = ang;
            fn(v, &m);
        }
        double zoom = v[4], zexp = v[5], rot = v[6], warp = v[7], cx = v[8], cy = v[9], dx = v[10], dy = v[11], sx = v[12], sy = v[13];
        double zi = 1 / pow(zoom, pow(zexp, rad * 2 - 1));
        double u = x * 0.5 * ax * zi + 0.5, w = -y * 0.5 * ay * zi + 0.5;
        u = (u - cx) / sx + cx; w = (w - cy) / sy + cy;
        if (warp != 0) {
            u += warp * 0.0035 * sin(T * 0.333 + S * (x * f0 - y * f3));
            w += warp * 0.0035 * cos(T * 0.375 - S * (x * f2 + y * f1));
            u += warp * 0.0035 * cos(T * 0.753 - S * (x * f1 - y * f2));
            w += warp * 0.0035 * sin(T * 0.825 + S * (x * f0 + y * f3));
        }
        double u2 = u - cx, v2 = w - cy, cr = cos(rot), sr = sin(rot);
        u = u2 * cr - v2 * sr + cx - dx; w = u2 * sr + v2 * cr + cy - dy;
        u = (u - 0.5) / ax + 0.5; w = (w - 0.5) / ay + 0.5;
        float *q = col + k * 4; q[0] = q[1] = q[2] = q[3] = 1;
        if (!blending) { uv[k * 2] = u; uv[k * 2 + 1] = w; }
        else {
            double mix = ia[k] * progress + ic[k]; mix = mix < 0 ? 0 : mix > 1 ? 1 : mix;
            uv[k * 2] = uv[k * 2] * mix + u * (1 - mix); uv[k * 2 + 1] = uv[k * 2 + 1] * mix + w * (1 - mix); q[3] = mix;
        }
    }
    return UNDEF;
}

static double Sample(Array t, double i) {
    if (!(i >= 0)) return NAN;
    size_t k = (size_t)i;
    if (t.type == kJSTypedArrayTypeInt8Array) return k < t.bytes ? ((int8_t *)t.p)[k] : NAN;
    return k < t.bytes / 4 ? ((float *)t.p)[k] : NAN;
}
static void Smooth(const float *in, float *out, const float *cin, float *cout, int n) {
    int below = 0, above, above2 = 1, j = 0;
    for (int i = 0; i < n - 1; i++, j += 2) {
        above = above2; above2 = MIN(n - 1, i + 2);
        for (int k = 0; k < 3; k++) out[j * 3 + k] = in[i * 3 + k];
        for (int k = 0; k < 2; k++)
            out[(j + 1) * 3 + k] = (-0.15 * in[below * 3 + k] + 1.15 * in[i * 3 + k] + 1.15 * in[above * 3 + k] - 0.15 * in[above2 * 3 + k]) / 2.0;
        out[(j + 1) * 3 + 2] = 0;
        if (cin) for (int k = 0; k < 4; k++) cout[j * 4 + k] = cout[(j + 1) * 4 + k] = cin[i * 4 + k];
        below = i;
    }
    for (int k = 0; k < 3; k++) out[j * 3 + k] = in[(n - 1) * 3 + k];
    if (cin) for (int k = 0; k < 4; k++) cout[j * 4 + k] = cin[(n - 1) * 4 + k];
}
F(n_smooth) {   // smooth(positions, smoothed, count)
    Array p = Typed(c, a[0]), s = Typed(c, a[1]); int k = N(2);
    if (p.p && s.p && k > 0 && p.bytes >= (size_t)k * 12 && s.bytes >= (size_t)(k * 2 - 1) * 12) Smooth(p.p, s.p, NULL, NULL, k);
    return UNDEF;
}

// wave(id, vars, own, shared, params, left, right, positions, colors, smoothedPositions, smoothedColors)
F(n_wave) {
    int id = N(0); Array V = Typed(c, a[1]), P = Typed(c, a[4]), L = Typed(c, a[5]), R = Typed(c, a[6]);
    Array pos = Typed(c, a[7]), col = Typed(c, a[8]), sp = Typed(c, a[9]), sc = Typed(c, a[10]);
    if (!V.p || !P.p || !L.p || !R.p || !pos.p || !col.p || !sp.p || !sc.p) return UNDEF;
    Mem m = Memory(c, a[2], a[3]); double *v = V.p, *p = P.p;
    int count = MIN(512, (int)p[0]); double ax = p[1], ay = p[2], alpha = p[3], j0 = p[4], j1 = p[5], t = p[6], mix1 = p[7], scale = p[8], mix2 = 1 - mix1;
    if (count < 1) return UNDEF;
    static double l[512], r[512];
    l[0] = Sample(L, j0); r[0] = Sample(R, j1);
    for (int j = 1; j < count; j++) {
        l[j] = Sample(L, floor(j * t + j0)) * mix2 + l[j - 1] * mix1;
        r[j] = Sample(R, floor(j * t + j1)) * mix2 + r[j - 1] * mix1;
    }
    for (int j = count - 2; j >= 0; j--) { l[j] = l[j] * mix2 + l[j + 1] * mix1; r[j] = r[j] * mix2 + r[j + 1] * mix1; }
    double color[4] = {v[5], v[6], v[7], v[8]}; float *q = pos.p, *k = col.p;
    EquationFn fn = id >= 0 ? kEquations[id].fn : NULL;
    for (int j = 0; j < count; j++) {
        v[0] = j / (double)(count - 1); v[1] = l[j] * scale; v[2] = r[j] * scale; v[3] = 0.5 + v[1]; v[4] = 0.5 + v[2];
        memcpy(v + 5, color, sizeof color);
        if (fn) fn(v, &m);
        q[j * 3] = (v[3] * 2 - 1) * ax; q[j * 3 + 1] = (v[4] * -2 + 1) * ay; q[j * 3 + 2] = 0;
        k[j * 4] = v[5]; k[j * 4 + 1] = v[6]; k[j * 4 + 2] = v[7]; k[j * 4 + 3] = v[8] * alpha;
    }
    if (p[9] != 0) Smooth(q, sp.p, k, sc.p, count);
    return UNDEF;
}

// shape(id, vars, own, shared, params, locations): runs and draws every instance, joining
// neighbours into one draw call where the result is the same.
enum { MAX_VERTS = 30000 };
typedef struct { float x, y, r, g, b, a, u, v; } Vertex;
static Vertex *gVerts; static int gVertCount; static GLuint gShapeBuffer, gBorderBuffer;
static void FlushShapes(const GLint *loc) {
    if (!gVertCount) return;
    glUseProgram(loc[0]);
    glBindBuffer(GL_ARRAY_BUFFER, gShapeBuffer);
    glBufferData(GL_ARRAY_BUFFER, gVertCount * sizeof(Vertex), gVerts, GL_STREAM_DRAW);
    const int size[3] = {2, 4, 2}; const size_t off[3] = {0, 8, 24};
    for (int i = 0; i < 3; i++) if (loc[1 + i] >= 0) {
        glVertexAttribPointer(loc[1 + i], size[i], GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)off[i]);
        glEnableVertexAttribArray(loc[1 + i]);
    }
    glDrawArrays(GL_TRIANGLES, 0, gVertCount);
    gVertCount = 0;
}
F(n_shape) {
    int id = N(0); Array V = Typed(c, a[1]), P = Typed(c, a[4]), O = Typed(c, a[5]);
    if (!V.p || !P.p || !O.p) return UNDEF;
    Mem m = Memory(c, a[2], a[3]); double *v = V.p, *p = P.p; GLint *loc = O.p;
    int count = MAX(1, MIN(1024, (int)ceil(p[0]))); double aspecty = p[1], alpha = p[2], tx = 2 / p[3], ty = 2 / p[4];
    GLuint texture = p[5], sampler = p[6];
    double base[22]; memcpy(base, v, sizeof base);   // every fixed slot except the side count
    EquationFn fn = id >= 0 ? kEquations[id].fn : NULL;
    if (!gVerts) { gVerts = malloc(MAX_VERTS * sizeof(Vertex)); }
    if (!gShapeBuffer) { glGenBuffers(1, &gShapeBuffer); glGenBuffers(1, &gBorderBuffer); }
    glUseProgram(loc[0]);
    glActiveTexture(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, texture); glBindSampler(0, sampler); glUniform1i(loc[5], 0);
    int wasTextured = -1, wasAdditive = -1;
    for (int j = 0; j < count; j++) {
        memcpy(v, base, sizeof base); v[0] = j;
        if (fn) fn(v, &m);
        double s = v[22]; int sides = isnan(s) ? 0 : (int)floor(s < 3 ? 3 : s > 100 ? 100 : s);
        if (!sides) continue;
        double x = v[1] * 2 - 1, y = v[2] * -2 + 1, rad = v[3], ang = v[4], texZoom = v[19], texAng = v[20];
        BOOL textured = fabs(v[18]) >= 1, additive = fabs(v[21]) >= 1, thick = fabs(v[17]) >= 1, border = v[16] * alpha > 0;
        if (textured != wasTextured || additive != wasAdditive || gVertCount + sides * 3 > MAX_VERTS) {
            FlushShapes(loc);
            glUseProgram(loc[0]); glUniform1f(loc[4], textured);
            glBlendFunc(GL_SRC_ALPHA, additive ? GL_ONE : GL_ONE_MINUS_SRC_ALPHA);
            wasTextured = textured; wasAdditive = additive;
        }
        Vertex mid = {x, y, v[5], v[6], v[7], v[8] * alpha, 0.5, 0.5}, prev = mid; float line[101][3];
        for (int k = 0; k <= sides; k++) {
            double t = k / (double)sides * 2 * M_PI, g = t + ang + M_PI_4, h = t + texAng + M_PI_4;
            Vertex e = {x + rad * cos(g) * aspecty, y + rad * sin(g), v[9], v[10], v[11], v[12] * alpha, 0, 0};
            if (textured) { e.u = 0.5 + 0.5 * cos(h) / texZoom * aspecty; e.v = 0.5 + 0.5 * sin(h) / texZoom; }
            line[k][0] = e.x; line[k][1] = e.y; line[k][2] = 0;
            if (k) { Vertex *q = gVerts + gVertCount; q[0] = mid; q[1] = prev; q[2] = e; gVertCount += 3; }
            prev = e;
        }
        if (border) {
            FlushShapes(loc);
            glUseProgram(loc[6]);
            glBindBuffer(GL_ARRAY_BUFFER, gBorderBuffer);
            glBufferData(GL_ARRAY_BUFFER, (sides + 1) * sizeof line[0], line, GL_STREAM_DRAW);
            glVertexAttribPointer(loc[7], 3, GL_FLOAT, GL_FALSE, 0, NULL); glEnableVertexAttribArray(loc[7]);
            glUniform4f(loc[8], v[13], v[14], v[15], v[16] * alpha);
            for (int i = 0; i < (thick ? 4 : 1); i++) {
                glUniform2f(loc[9], i & 1 ? tx : 0, i & 2 ? ty : 0);
                glDrawArrays(GL_LINE_STRIP, 0, sides + 1);
            }
        }
    }
    FlushShapes(loc);
    return UNDEF;
}

// look() copies a small version of the finished frame without waiting for the GPU;
// seen() returns [average, brightest, change since the previous look] in 0..255 once it has arrived.
enum { LW = 240, LH = 135 };
static GLuint gLookFrame[2], gLookColor[2], gLookPixels; static BOOL gLooking;
static uint8_t gLast[LW * LH * 4];
static int gScreenW, gScreenH;
F(n_look) {
    if (gLooking) return UNDEF;
    if (!gLookPixels) {
        glGenFramebuffers(2, gLookFrame); glGenRenderbuffers(2, gLookColor); glGenBuffers(1, &gLookPixels);
        for (int i = 0; i < 2; i++) {
            glBindRenderbuffer(GL_RENDERBUFFER, gLookColor[i]);
            glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, i ? LW : LW * 4, i ? LH : LH * 4);
            glBindFramebuffer(GL_FRAMEBUFFER, gLookFrame[i]);
            glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, gLookColor[i]);
        }
        glBindBuffer(GL_PIXEL_PACK_BUFFER, gLookPixels);
        glBufferData(GL_PIXEL_PACK_BUFFER, sizeof gLast, NULL, GL_STREAM_READ);
    }
    glBindFramebuffer(GL_READ_FRAMEBUFFER, gScreenFramebuffer); glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gLookFrame[0]);
    glBlitFramebuffer(0, 0, gScreenW, gScreenH, 0, 0, LW * 4, LH * 4, GL_COLOR_BUFFER_BIT, GL_LINEAR);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, gLookFrame[0]); glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gLookFrame[1]);
    glBlitFramebuffer(0, 0, LW * 4, LH * 4, 0, 0, LW, LH, GL_COLOR_BUFFER_BIT, GL_LINEAR);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, gLookFrame[1]);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, gLookPixels);
    glReadPixels(0, 0, LW, LH, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glBindFramebuffer(GL_FRAMEBUFFER, gScreenFramebuffer);
    gLooking = YES;
    return UNDEF;
}
F(n_seen) {
    if (!gLooking) return JSValueMakeNull(c);
    gLooking = NO;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, gLookPixels);
    const uint8_t *p = glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, sizeof gLast, GL_MAP_READ_BIT);
    double sum = 0, change = 0; int top = 0;
    if (p) for (int i = 0; i < LW * LH * 4; i++) {
        if ((i & 3) == 3) continue;
        sum += p[i]; change += abs(p[i] - gLast[i]); top = MAX(top, p[i]); gLast[i] = p[i];
    }
    glUnmapBuffer(GL_PIXEL_PACK_BUFFER); glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    JSObjectRef arr = JSObjectMakeArray(c, 0, NULL, NULL);
    double v[3] = {sum / (LW * LH * 3), top, change / (LW * LH * 3)};
    for (int i = 0; i < 3; i++) JSObjectSetPropertyAtIndex(c, arr, i, Number(c, v[i]), NULL);
    return arr;
}

static const struct { const char *name; JSObjectCallAsFunctionCallback fn; } kNative[] = {
    {"log", n_log}, {"now", n_now}, {"find", n_find}, {"names", n_names}, {"image", n_image}, {"fft", n_fft},
    {"pixel", n_pixel}, {"wave", n_wave}, {"smooth", n_smooth}, {"shape", n_shape}, {"look", n_look}, {"seen", n_seen},
};

#pragma mark - View

@implementation DZRenderView {
    NSBundle *_bundle; NSThread *_thread; CGSize _pixels; CADisplayLink *_link;
    EAGLContext *_gl; GLuint _color; JSContext *_js; JSObjectRef _frame, _samples; uint8_t *_sampleBytes;
    NSString *_savePath; CFTimeInterval _lastFrame, _spent, _worst; int _frames; CFTimeInterval _statsAt;
}
+ (Class)layerClass { return CAEAGLLayer.class; }

- (instancetype)initWithFrame:(CGRect)frame bundle:(NSBundle *)bundle size:(CGSize)pixels {
    if ((self = [super initWithFrame:frame])) {
        _bundle = bundle; _pixels = pixels;
        CAEAGLLayer *l = (CAEAGLLayer *)self.layer;
        l.opaque = YES;
        l.contentsScale = pixels.width / MAX(1, frame.size.width);
        l.drawableProperties = @{kEAGLDrawablePropertyRetainedBacking: @NO, kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8};
    }
    return self;
}
- (BOOL)canBecomeFocused { return NO; }

- (void)start {
    if (_thread) return;
    gView = self;
    CAEAGLLayer *layer = (CAEAGLLayer *)self.layer;
    __weak DZRenderView *weak = self;
    _thread = [[NSThread alloc] initWithBlock:^{ [DZRenderView run:weak layer:layer]; }];
    _thread.name = @"dzmilk.render"; _thread.qualityOfService = NSQualityOfServiceUserInteractive;
    _thread.stackSize = 4 << 20;
    [_thread start];
}
- (void)stop {
    NSThread *t = _thread; if (!t) return;
    _thread = nil;
    [self performSelector:@selector(tearDown) onThread:t withObject:nil waitUntilDone:YES];
}
- (void)evaluate:(NSString *)script {
    if (_thread) [self performSelector:@selector(run:) onThread:_thread withObject:script waitUntilDone:NO];
}
- (void)run:(NSString *)script { [_js evaluateScript:script]; }
- (void)saveFrameTo:(NSString *)path {
    if (_thread) [self performSelector:@selector(setSavePath:) onThread:_thread withObject:path waitUntilDone:NO];
}
- (void)setSavePath:(NSString *)path { _savePath = path; }

+ (void)run:(DZRenderView *)view layer:(CAEAGLLayer *)layer {
    @autoreleasepool {
        [NSRunLoop.currentRunLoop addPort:[NSMachPort port] forMode:NSDefaultRunLoopMode];   // keeps the loop waiting
        if (![view setUp:layer]) Log(@"the visualizer could not start");
    }
    while (!NSThread.currentThread.isCancelled) @autoreleasepool {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantFuture];
    }
}

static void Define(JSContextRef c, JSObjectRef o, const char *name, JSValueRef v) {
    JSStringRef s = JSStringCreateWithUTF8CString(name);
    JSObjectSetProperty(c, o, s, v, kJSPropertyAttributeNone, NULL); JSStringRelease(s);
}
static void DefineFunction(JSContextRef c, JSObjectRef o, const char *name, JSObjectCallAsFunctionCallback f) {
    JSStringRef s = JSStringCreateWithUTF8CString(name);
    JSObjectSetProperty(c, o, s, JSObjectMakeFunctionWithCallback(c, s, f), kJSPropertyAttributeNone, NULL); JSStringRelease(s);
}

- (BOOL)setUp:(CAEAGLLayer *)layer {
    CFTimeInterval t0 = CACurrentMediaTime();
    _gl = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3];
    if (!_gl || ![EAGLContext setCurrentContext:_gl]) { Log(@"no OpenGL ES 3 context"); return NO; }
    gCompileContext = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3 sharegroup:_gl.sharegroup];
    gCompileQueue = dispatch_queue_create("dzmilk.compile", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    gCompiled = [NSMutableDictionary new];
    gShapeBuffer = gBorderBuffer = gLookPixels = 0; gVertCount = 0; gLooking = NO;
    gSeed ^= mach_absolute_time();

    glGenRenderbuffers(1, &_color); glBindRenderbuffer(GL_RENDERBUFFER, _color);
    if (![_gl renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer]) { Log(@"no drawable"); return NO; }
    GLint w, h; glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
    glGenFramebuffers(1, &gScreenFramebuffer); glBindFramebuffer(GL_FRAMEBUFFER, gScreenFramebuffer);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, _color);
    _pixels = CGSizeMake(w, h); gScreenW = w; gScreenH = h;

    _js = [JSContext new];
    _js.exceptionHandler = ^(JSContext *x, JSValue *e) {
        Log([NSString stringWithFormat:@"JS error: %@ @%@ %@", e, e[@"line"], e[@"stack"]]);
    };
    JSContextRef c = _js.JSGlobalContextRef;
    JSObjectRef global = JSContextGetGlobalObject(c), gl = JSObjectMake(c, NULL, NULL), nat = JSObjectMake(c, NULL, NULL);
    for (size_t i = 0; i < sizeof kGL / sizeof *kGL; i++) DefineFunction(c, gl, kGL[i].name, kGL[i].fn);
    for (size_t i = 0; i < sizeof kConstants / sizeof *kConstants; i++) Define(c, gl, kConstants[i].name, JSValueMakeNumber(c, kConstants[i].value));
    for (int i = 0; i < 16; i++) { char s[16]; snprintf(s, sizeof s, "TEXTURE%d", i); Define(c, gl, s, JSValueMakeNumber(c, GL_TEXTURE0 + i)); }
    for (size_t i = 0; i < sizeof kNative / sizeof *kNative; i++) DefineFunction(c, nat, kNative[i].name, kNative[i].fn);
    Define(c, global, "gl", gl); Define(c, global, "native", nat);

    // Find out whether the byte pointer of a sub-array already includes its offset.
    JSObjectRef sub = (JSObjectRef)[_js evaluateScript:@"new Uint8Array(new Uint8Array([1,2,3,4]).buffer,2)"].JSValueRef;
    uint8_t *q = JSObjectGetTypedArrayBytesPtr(c, sub, NULL);
    gPointerIncludesOffset = q && q[0] == 3;

    NSString *(^load)(NSString *) = ^(NSString *f) {
        return [NSString stringWithContentsOfURL:[self->_bundle URLForResource:f withExtension:@"js"] encoding:NSUTF8StringEncoding error:nil];
    };
    [_js evaluateScript:load(@"tv-before")];
    // Plain arrays of a million numbers are slow to fill here; typed arrays start out as zeros.
    NSString *engine = [load(@"butterchurn.min") stringByReplacingOccurrencesOfString:@"new Array(1048576).fill(0)" withString:@"new Float64Array(MEGA)"];
    if (![engine containsString:@"Float64Array(MEGA)"]) Log(@"engine memory patch did not apply");
    [_js evaluateScript:engine withSourceURL:[NSURL URLWithString:@"butterchurn.js"]];
    [_js evaluateScript:load(@"butterchurnPresets.min")];
    [_js evaluateScript:load(@"butterchurnPresetsExtra.min")];
    [_js evaluateScript:load(@"tv") withSourceURL:[NSURL URLWithString:@"tv.js"]];
    [_js evaluateScript:[NSString stringWithFormat:@"start(%d,%d)", w, h]];
    JSValue *frame = _js[@"frame"], *samples = _js[@"samples"];
    if (!frame.isObject || !samples.isObject) { Log(@"engine did not start"); return NO; }
    _frame = (JSObjectRef)frame.JSValueRef; JSValueProtect(c, _frame);
    _samples = (JSObjectRef)samples.JSValueRef; JSValueProtect(c, _samples);
    _sampleBytes = Typed(c, _samples).p;
    Log([NSString stringWithFormat:@"engine ready in %.0f ms, %dx%d, %s", (CACurrentMediaTime() - t0) * 1000, w, h, (const char *)glGetString(GL_RENDERER)]);

    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [_link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
    return YES;
}

- (void)tick:(CADisplayLink *)link {
    if (UIApplicationStateBackground == atomic_load(&gAppState)) return;   // OpenGL is not allowed in the background
    CFTimeInterval t = CACurrentMediaTime();
    [EAGLContext setCurrentContext:_gl];
    if (self.onSamples && _sampleBytes) self.onSamples(_sampleBytes);
    JSContextRef c = _js.JSGlobalContextRef;
    JSValueRef arg = JSValueMakeNumber(c, t * 1000), ex = NULL;
    JSObjectCallAsFunction(c, _frame, NULL, 1, &arg, &ex);
    if (ex) { _js.exceptionHandler(_js, [JSValue valueWithJSValueRef:ex inContext:_js]); link.paused = YES; return; }
    if (_savePath) { [self writePNG:_savePath]; _savePath = nil; }
    CFTimeInterval cpu = CACurrentMediaTime() - t;
    glBindRenderbuffer(GL_RENDERBUFFER, _color);
    [_gl presentRenderbuffer:GL_RENDERBUFFER];

    if (_lastFrame) _worst = MAX(_worst, t - _lastFrame);
    _lastFrame = t; _spent += cpu; _frames++;
    if (!_statsAt) _statsAt = t;
    else if (t - _statsAt >= 5) {
        Log([NSString stringWithFormat:@"%.1f fps, cpu %.1f ms, worst frame %.0f ms, gl error 0x%x | %@", _frames / (t - _statsAt),
             _spent / _frames * 1000, _worst * 1000, glGetError(), [_js evaluateScript:@"current()"]]);
        _statsAt = t; _frames = 0; _spent = 0; _worst = 0;
    }
}

- (void)writePNG:(NSString *)path {
    int w = _pixels.width, h = _pixels.height; size_t row = w * 4; uint8_t *px = malloc(row * h), *flip = malloc(row * h);
    glBindFramebuffer(GL_FRAMEBUFFER, gScreenFramebuffer);
    glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, px);
    for (int y = 0; y < h; y++) memcpy(flip + y * row, px + (h - 1 - y) * row, row);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef g = CGBitmapContextCreate(flip, w, h, 8, row, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(g);
    [UIImagePNGRepresentation([UIImage imageWithCGImage:img]) writeToFile:path atomically:YES];
    CGImageRelease(img); CGContextRelease(g); CGColorSpaceRelease(cs); free(px); free(flip);
}

- (void)tearDown {
    [_link invalidate]; _link = nil;
    dispatch_sync(gCompileQueue, ^{});
    if (_js) {
        JSContextRef c = _js.JSGlobalContextRef;
        if (_frame) JSValueUnprotect(c, _frame);
        if (_samples) JSValueUnprotect(c, _samples);
    }
    _frame = _samples = NULL; _sampleBytes = NULL; _js = nil;
    [EAGLContext setCurrentContext:_gl];
    glDeleteFramebuffers(1, &gScreenFramebuffer); glDeleteRenderbuffers(1, &_color); glFinish();
    [EAGLContext setCurrentContext:nil];
    gCompileContext = nil; _gl = nil;   // frees every other GPU object with the share group
    [NSThread.currentThread cancel];
}

+ (void)load {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *x) {
        atomic_store(&gAppState, UIApplicationStateBackground);
        DZRenderView *v = gView;   // finish the current frame before iOS suspends the GPU
        if (v && v->_thread) [v performSelector:@selector(finishGPU) onThread:v->_thread withObject:nil waitUntilDone:YES];
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *x) {
        atomic_store(&gAppState, UIApplicationStateActive);
    }];
}
- (void)finishGPU { [EAGLContext setCurrentContext:_gl]; glFinish(); _lastFrame = 0; }
@end
