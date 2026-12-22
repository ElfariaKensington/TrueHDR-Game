#import "TrueHDRHUD.h"
#import <Carbon/Carbon.h>
#include <math.h>
#include <algorithm>
#include <vector>

static constexpr CGFloat kPanelW = 392.0;
static constexpr CGFloat kPanelH = 376.0;
static constexpr CGFloat kBannerMaxW = 520.0;
static constexpr CGFloat kBannerH = 28.0;
static constexpr CGFloat kScale = 2.0;
static constexpr int kNumSliders = 6;

struct HUDSliderSpec {
    const char *label;
    float minVal;
    float maxVal;
    BOOL isPercent;
    const char *fmt;
};

static const HUDSliderSpec kSliders[kNumSliders] = {
    {"Peak Boost",          1.0f,  12.0f, NO,  "%.2fx"},
    {"Highlight Threshold", 0.15f, 0.88f, NO,  "%.2f"},
    {"Local Detail Punch",  0.00f, 1.50f, NO,  "%.2f"},
    {"P3 Gamut Expansion",  0.00f, 1.00f, NO,  "%.2f"},
    {"Shadow Toe Depth",    0.00f, 0.50f, NO,  "%.2f"},
    {"APL Headroom Guard",  0.00f, 1.00f, NO,  "%.2f"},
};

static float GetSliderValue(const TrueHDRSettings &s, int idx) {
    switch (idx) {
        case 0: return s.peakBoost;
        case 1: return s.threshold;
        case 2: return s.localPunch;
        case 3: return s.gamutBoost;
        case 4: return s.shadowDepth;
        case 5: return s.aplGuard;
        default: return 0.0f;
    }
}

static void SetSliderValue(TrueHDRSettings &s, int idx, float v) {
    float c = fminf(kSliders[idx].maxVal, fmaxf(kSliders[idx].minVal, v));
    switch (idx) {
        case 0: s.peakBoost = c; break;
        case 1: s.threshold = c; break;
        case 2: s.localPunch = c; break;
        case 3: s.gamutBoost = c; break;
        case 4: s.shadowDepth = c; break;
        case 5: s.aplGuard = c; break;
        default: return;
    }
    strlcpy(s.preset, "custom", sizeof(s.preset));
}

static const char *ShortFormatName(MTLPixelFormat fmt) {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm: return "BGRA8";
        case MTLPixelFormatBGRA8Unorm_sRGB: return "BGRA8_sRGB";
        case MTLPixelFormatRGBA8Unorm: return "RGBA8";
        case MTLPixelFormatRGBA8Unorm_sRGB: return "RGBA8_sRGB";
        case MTLPixelFormatBGR10A2Unorm: return "BGR10A2";
        case MTLPixelFormatRGB10A2Unorm: return "RGB10A2";
        case MTLPixelFormatRGBA16Float: return "RGBA16F";
        default: return "Metal";
    }
}

@implementation TrueHDRHUD {
    id<MTLDevice> _device;
    id<MTLTexture> _panelTex;
    id<MTLTexture> _panelTexRing[3];
    int _panelRingIdx;
    id<MTLTexture> _bannerTex;
    BOOL _overlayOpen;
    BOOL _panelDirty;
    BOOL _bannerDirty;
    CFAbsoluteTime _bannerUntil;
    CFAbsoluteTime _lastTelemetryRedraw;
    NSString *_bannerText;

    // Telemetry
    uint32_t _texW, _texH;
    MTLPixelFormat _texFmt;
    float _fps;
    float _gpuMs;
    float _apl;
    float _effPeak;
    float _edrHeadroom;
    NSString *_iniPath;
    NSString *_appName;

    // Interaction state
    int _dragTarget; // -1 none, -2 move panel, 0..6 slider
    CGPoint _dragStartMouse;
    CGPoint _dragStartHudPos;
    CGSize _drawViewSize; // render-space view size for accurate hit testing
    TrueHDRSettings _lastRenderedSettings;
}

@synthesize overlayOpen = _overlayOpen;

- (instancetype)initWithDevice:(id<MTLDevice>)device {
    self = [super init];
    if (self) {
        _device = device;
        _dragTarget = -1;
        _panelDirty = YES;
        _bannerDirty = YES;
        _edrHeadroom = 1.0f;
        _appName = [[NSProcessInfo processInfo] processName] ?: @"Game";
        _iniPath = @"TrueHDR.ini";
    }
    return self;
}

- (void)showBannerText:(NSString *)text duration:(NSTimeInterval)duration {
    if (!text) return;
    @synchronized (self) {
        _bannerText = [text copy];
        _bannerUntil = CFAbsoluteTimeGetCurrent() + duration;
        _bannerDirty = YES;
    }
}

- (void)toggleOverlay {
    BOOL opened = NO;
    @synchronized (self) {
        _overlayOpen = !_overlayOpen;
        _panelDirty = YES;
        opened = _overlayOpen;
    }
    if (opened) {
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
    }
}

- (void)updateTelemetryWithWidth:(uint32_t)w
                          height:(uint32_t)h
                     pixelFormat:(MTLPixelFormat)fmt
                             fps:(float)fps
                           gpuMs:(float)gpuMs
                             apl:(float)apl
                         effPeak:(float)effPeak
                     edrHeadroom:(float)headroom
                         iniPath:(NSString *)iniPath {
    @synchronized (self) {
        _texW = w;
        _texH = h;
        _texFmt = fmt;
        _fps = fps;
        _gpuMs = gpuMs;
        _apl = apl;
        _effPeak = effPeak;
        _edrHeadroom = headroom;
        if (iniPath) _iniPath = iniPath;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (_overlayOpen && now - _lastTelemetryRedraw >= 0.35) {
            _lastTelemetryRedraw = now;
            _panelDirty = YES;
        }
    }
}

- (id<MTLTexture>)ensureTexture:(id<MTLTexture>)tex width:(NSUInteger)w height:(NSUInteger)h {
    if (!_device) return nil;
    if (tex && tex.width == w && tex.height == h) return tex;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    return [_device newTextureWithDescriptor:td];
}

- (void)drawRect:(CGRect)r radius:(CGFloat)rad fill:(NSColor *)fill stroke:(NSColor *)stroke lineWidth:(CGFloat)lw {
    NSBezierPath *p = rad > 0.1
        ? [NSBezierPath bezierPathWithRoundedRect:r xRadius:rad yRadius:rad]
        : [NSBezierPath bezierPathWithRect:r];
    if (fill) { [fill setFill]; [p fill]; }
    if (stroke && lw > 0) { [stroke setStroke]; [p setLineWidth:lw]; [p stroke]; }
}

- (void)drawText:(NSString *)str inRect:(CGRect)r font:(NSFont *)font color:(NSColor *)color align:(NSTextAlignment)align {
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: color, NSParagraphStyleAttributeName: ps};
    CGSize sz = [str sizeWithAttributes:attrs];
    CGRect tr = CGRectMake(r.origin.x, r.origin.y + (r.size.height - sz.height) * 0.5, r.size.width, sz.height);
    [str drawInRect:tr withAttributes:attrs];
}

- (void)drawCheckbox:(CGRect)box checked:(BOOL)on frameCol:(NSColor *)frameCol bgCol:(NSColor *)bgCol checkCol:(NSColor *)checkCol {
    [self drawRect:box radius:2 fill:bgCol stroke:frameCol lineWidth:1.0];
    if (on) {
        NSBezierPath *ck = [NSBezierPath bezierPath];
        [ck moveToPoint:CGPointMake(box.origin.x + 3.0, box.origin.y + box.size.height * 0.52)];
        [ck lineToPoint:CGPointMake(box.origin.x + box.size.width * 0.42, box.origin.y + box.size.height - 3.2)];
        [ck lineToPoint:CGPointMake(box.origin.x + box.size.width - 2.8, box.origin.y + 3.2)];
        [checkCol setStroke];
        [ck setLineWidth:1.8];
        [ck stroke];
    }
}

- (CGContextRef)beginTopDownBitmap:(std::vector<uint8_t> &)pixels width:(NSUInteger)pw height:(NSUInteger)ph {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(pixels.data(), pw, ph, 8, pw * 4, cs, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    // Flip CTM so y=0 is top row in buffer memory (matches Metal UV top=0) and text renders upright.
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)ph);
    CGContextScaleCTM(ctx, kScale, -kScale);
    return ctx;
}

- (void)renderBannerTextureLocked {
    NSUInteger pw = (NSUInteger)(kBannerMaxW * kScale);
    NSUInteger ph = (NSUInteger)(kBannerH * kScale);
    _bannerTex = [self ensureTexture:_bannerTex width:pw height:ph];
    if (!_bannerTex) return;

    std::vector<uint8_t> pixels(pw * ph * 4, 0);
    CGContextRef ctx = [self beginTopDownBitmap:pixels width:pw height:ph];
    if (!ctx) return;

    NSGraphicsContext *nsg = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:nsg];

    NSString *msg = _bannerText ?: @"TrueHDR  |  Press Opt+G for HUD";
    NSFont *font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    CGFloat tw = ceil([msg sizeWithAttributes:@{NSFontAttributeName: font}].width) + 24.0;
    CGFloat boxW = fmin(kBannerMaxW - 2.0, fmax(190.0, tw));

    [self drawRect:CGRectMake(0.5, 0.5, boxW, kBannerH - 1.0)
            radius:2
              fill:[NSColor colorWithSRGBRed:0.06 green:0.07 blue:0.09 alpha:0.93]
            stroke:[NSColor colorWithSRGBRed:0.25 green:0.29 blue:0.36 alpha:0.95]
         lineWidth:1.0];
    [self drawRect:CGRectMake(0.5, kBannerH - 2.5, boxW, 2.0)
            radius:0
              fill:[NSColor colorWithSRGBRed:0.26 green:0.59 blue:0.98 alpha:1.0]
            stroke:nil
         lineWidth:0];
    [self drawText:msg
            inRect:CGRectMake(12, 0, boxW - 22, kBannerH - 2)
              font:font
             color:[NSColor colorWithSRGBRed:0.93 green:0.95 blue:0.98 alpha:1.0]
             align:NSTextAlignmentLeft];

    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(ctx);

    [_bannerTex replaceRegion:MTLRegionMake2D(0, 0, pw, ph) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:pw * 4];
    _bannerDirty = NO;
}

- (void)renderPanelTextureLocked:(const TrueHDRSettings &)s {
    NSUInteger pw = (NSUInteger)(kPanelW * kScale);
    NSUInteger ph = (NSUInteger)(kPanelH * kScale);
    _panelRingIdx = (_panelRingIdx + 1) % 3;
    _panelTexRing[_panelRingIdx] = [self ensureTexture:_panelTexRing[_panelRingIdx] width:pw height:ph];
    _panelTex = _panelTexRing[_panelRingIdx];
    if (!_panelTex) return;

    std::vector<uint8_t> pixels(pw * ph * 4, 0);
    CGContextRef ctx = [self beginTopDownBitmap:pixels width:pw height:ph];
    if (!ctx) return;

    NSGraphicsContext *nsg = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:nsg];

    // Classic OptiScaler / Dear ImGui Dark Palette
    NSColor *winBg     = [NSColor colorWithSRGBRed:0.060 green:0.065 blue:0.082 alpha:0.94];
    NSColor *titleBg   = [NSColor colorWithSRGBRed:0.110 green:0.215 blue:0.385 alpha:0.98];
    NSColor *headerBg  = [NSColor colorWithSRGBRed:0.135 green:0.195 blue:0.305 alpha:0.95];
    NSColor *childBg   = [NSColor colorWithSRGBRed:0.090 green:0.100 blue:0.125 alpha:0.96];
    NSColor *frameBg   = [NSColor colorWithSRGBRed:0.140 green:0.160 blue:0.200 alpha:1.00];
    NSColor *borderCol = [NSColor colorWithSRGBRed:0.270 green:0.300 blue:0.365 alpha:0.90];
    NSColor *blueAc    = [NSColor colorWithSRGBRed:0.260 green:0.590 blue:0.980 alpha:1.00];
    NSColor *blueFill  = [NSColor colorWithSRGBRed:0.195 green:0.445 blue:0.780 alpha:0.95];
    NSColor *hdrTag    = [NSColor colorWithSRGBRed:0.220 green:0.780 blue:0.560 alpha:1.00];
    NSColor *txtMain   = [NSColor colorWithSRGBRed:0.930 green:0.950 blue:0.980 alpha:1.00];
    NSColor *txtDim    = [NSColor colorWithSRGBRed:0.610 green:0.655 blue:0.730 alpha:1.00];

    [self drawRect:CGRectMake(0.5, 0.5, kPanelW - 1.0, kPanelH - 1.0) radius:3 fill:winBg stroke:borderCol lineWidth:1.0];

    // Title Bar (y=1..25)
    [self drawRect:CGRectMake(1, 1, kPanelW - 2, 24) radius:2 fill:titleBg stroke:nil lineWidth:0];
    [self drawText:@"TrueHDR"
            inRect:CGRectMake(10, 1, 180, 24)
              font:[NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold]
             color:txtMain
             align:NSTextAlignmentLeft];
    [self drawText:s.enabled ? @"ACTIVE" : @"BYPASS"
            inRect:CGRectMake(kPanelW - 96, 1, 64, 24)
              font:[NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightBold]
             color:s.enabled ? hdrTag : txtDim
             align:NSTextAlignmentRight];
    [self drawRect:CGRectMake(kPanelW - 24, 3.5, 18, 18) radius:2 fill:[NSColor colorWithSRGBRed:0.16 green:0.25 blue:0.40 alpha:1.0] stroke:borderCol lineWidth:0.8];
    [self drawText:@"×" inRect:CGRectMake(kPanelW - 24, 2.5, 18, 18) font:[NSFont systemFontOfSize:12.5 weight:NSFontWeightBold] color:txtMain align:NSTextAlignmentCenter];

    // Live Game Telemetry Strip (y=30..64)
    [self drawRect:CGRectMake(10, 30, kPanelW - 20, 34) radius:2 fill:childBg stroke:borderCol lineWidth:0.8];
    float ms = _fps > 1.0f ? (1000.0f / _fps) : 16.6f;
    NSString *line1 = [NSString stringWithFormat:@"%@  |  %ux%u  |  %s → P3 EDR", _appName, _texW, _texH, ShortFormatName(_texFmt)];
    NSString *line2 = s.showFps
        ? [NSString stringWithFormat:@"%.0f fps (%.1f ms)  |  GPU %.1f ms  |  EDR %.1fx", _fps, ms, _gpuMs, _edrHeadroom]
        : [NSString stringWithFormat:@"GPU %.1f ms  |  EDR %.1fx", _gpuMs, _edrHeadroom];
    [self drawText:line1 inRect:CGRectMake(16, 32, kPanelW - 32, 15) font:[NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightMedium] color:txtMain align:NSTextAlignmentLeft];
    [self drawText:line2 inRect:CGRectMake(16, 47, kPanelW - 32, 15) font:[NSFont monospacedDigitSystemFontOfSize:9.5 weight:NSFontWeightRegular] color:txtDim align:NSTextAlignmentLeft];

    // Section Header: TrueHDR (y=70..89)
    [self drawRect:CGRectMake(10, 70, kPanelW - 20, 19) radius:2 fill:headerBg stroke:nil lineWidth:0];
    [self drawText:@"▼  TrueHDR" inRect:CGRectMake(16, 70, 200, 19) font:[NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold] color:txtMain align:NSTextAlignmentLeft];
    [self drawText:[NSString stringWithUTF8String:s.preset] inRect:CGRectMake(kPanelW - 110, 70, 94, 19) font:[NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightMedium] color:blueAc align:NSTextAlignmentRight];

    // Preset Buttons (y=93..115)
    const char *presets[4] = {"vivid", "natural", "cinema", "comfort"};
    const char *presetTitles[4] = {"Vivid", "Natural", "Cinema", "Comfort"};
    CGFloat btnW = (kPanelW - 20 - 12) / 4.0;
    for (int i = 0; i < 4; i++) {
        BOOL sel = (strcmp(s.preset, presets[i]) == 0);
        CGRect br = CGRectMake(10 + i * (btnW + 4), 93, btnW, 22);
        [self drawRect:br radius:2 fill:sel ? blueFill : frameBg stroke:sel ? blueAc : borderCol lineWidth:0.8];
        [self drawText:[NSString stringWithUTF8String:presetTitles[i]]
                inRect:br
                  font:[NSFont systemFontOfSize:11 weight:sel ? NSFontWeightSemibold : NSFontWeightRegular]
                 color:txtMain
                 align:NSTextAlignmentCenter];
    }

    // Enable Checkbox (y=121..142)
    CGRect box = CGRectMake(14, 124, 14, 14);
    [self drawCheckbox:box checked:s.enabled frameCol:borderCol bgCol:frameBg checkCol:blueAc];
    [self drawText:@"Enable TrueHDR"
            inRect:CGRectMake(35, 121, kPanelW - 50, 20)
              font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular]
             color:txtMain
             align:NSTextAlignmentLeft];

    // Section Header: Tone Mapping (y=148..167)
    [self drawRect:CGRectMake(10, 148, kPanelW - 20, 19) radius:2 fill:headerBg stroke:nil lineWidth:0];
    [self drawText:@"▼  Tone Mapping" inRect:CGRectMake(16, 148, 220, 19) font:[NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold] color:txtMain align:NSTextAlignmentLeft];

    // ImGui-style Sliders (y=172..328, 6 x 26pt: bar on left 214pt, label on right)
    for (int i = 0; i < kNumSliders; i++) {
        CGFloat y = 172 + i * 26;
        float val = GetSliderValue(s, i);
        float t = (val - kSliders[i].minVal) / (kSliders[i].maxVal - kSliders[i].minVal);
        t = fminf(1.0f, fmaxf(0.0f, t));

        NSString *valStr = kSliders[i].isPercent
            ? [NSString stringWithFormat:@"%d%%", (int)roundf(val * 100.0f)]
            : [NSString stringWithFormat:[NSString stringWithUTF8String:kSliders[i].fmt], val];

        CGRect track = CGRectMake(12, y + 2, 214, 19);
        [self drawRect:track radius:2 fill:frameBg stroke:borderCol lineWidth:0.8];
        CGFloat fillW = fmax(2.0, (track.size.width - 2.0) * t);
        [self drawRect:CGRectMake(track.origin.x + 1, track.origin.y + 1, fillW, track.size.height - 2)
                radius:1
                  fill:blueFill
                stroke:nil
             lineWidth:0];
        CGFloat grabX = track.origin.x + 2.0 + (track.size.width - 10.0) * t;
        [self drawRect:CGRectMake(grabX, track.origin.y + 2, 6, track.size.height - 4)
                radius:1
                  fill:blueAc
                stroke:nil
             lineWidth:0];

        [self drawText:valStr
                inRect:track
                  font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightSemibold]
                 color:txtMain
                 align:NSTextAlignmentCenter];
        [self drawText:[NSString stringWithUTF8String:kSliders[i].label]
                inRect:CGRectMake(234, y + 1, kPanelW - 244, 20)
                  font:[NSFont systemFontOfSize:11 weight:NSFontWeightRegular]
                 color:txtMain
                 align:NSTextAlignmentLeft];
    }

    // Footer action buttons (y=332..354)
    const char *actTitles[3] = {"Reload INI", "Save INI", "Reset"};
    CGFloat actW = (kPanelW - 20 - 8) / 3.0;
    for (int i = 0; i < 3; i++) {
        CGRect ar = CGRectMake(10 + i * (actW + 4), 332, actW, 22);
        [self drawRect:ar radius:2 fill:frameBg stroke:borderCol lineWidth:0.8];
        [self drawText:[NSString stringWithUTF8String:actTitles[i]]
                inRect:ar
                  font:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium]
                 color:txtMain
                 align:NSTextAlignmentCenter];
    }

    // Single Key Shortcut Hint (y=358..372)
    [self drawText:@"Opt+G: Toggle HUD   •   Esc: Close"
            inRect:CGRectMake(12, 358, kPanelW - 24, 14)
              font:[NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular]
             color:txtDim
             align:NSTextAlignmentCenter];

    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(ctx);

    [_panelTex replaceRegion:MTLRegionMake2D(0, 0, pw, ph) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:pw * 4];
    _lastRenderedSettings = s;
    _panelDirty = NO;
}

- (TrueHDRHUDDrawQuad)prepareQuadForSettings:(const TrueHDRSettings &)settings
                                  viewWidth:(CGFloat)viewW
                                 viewHeight:(CGFloat)viewH {
    TrueHDRHUDDrawQuad q = {};
    if (viewW <= 1.0 || viewH <= 1.0) return q;

    @synchronized (self) {
        if (_overlayOpen) {
            if (_panelDirty || memcmp(&_lastRenderedSettings, &settings, sizeof(TrueHDRSettings)) != 0) {
                [self renderPanelTextureLocked:settings];
            }
            if (!_panelTex) return q;
            _drawViewSize = CGSizeMake(viewW, viewH);
            CGFloat scaleFit = fmin(1.0, fmin((viewW - 16.0) / kPanelW, (viewH - 16.0) / kPanelH));
            CGFloat drawW = kPanelW * scaleFit;
            CGFloat drawH = kPanelH * scaleFit;
            CGFloat x = fmin(fmax(8.0, (CGFloat)settings.hudX), fmax(8.0, viewW - drawW - 8.0));
            CGFloat y = fmin(fmax(8.0, (CGFloat)settings.hudY), fmax(8.0, viewH - drawH - 8.0));
            q.visible = YES;
            q.normX = (float)(x / viewW);
            q.normY = (float)(y / viewH);
            q.normW = (float)(drawW / viewW);
            q.normH = (float)(drawH / viewH);
            q.gain = 1.25f;
            q.texture = _panelTex;
            return q;
        }

        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now < _bannerUntil) {
            if (_bannerDirty || !_bannerTex) {
                [self renderBannerTextureLocked];
            }
            if (!_bannerTex) return q;
            q.visible = YES;
            q.normX = (float)(14.0 / viewW);
            q.normY = (float)(14.0 / viewH);
            q.normW = (float)(kBannerMaxW / viewW);
            q.normH = (float)(kBannerH / viewH);
            q.gain = 1.25f;
            q.texture = _bannerTex;
            return q;
        }
    }
    return q;
}

- (BOOL)handleEvent:(NSEvent *)event
             window:(nullable NSWindow *)win
           settings:(TrueHDRSettings &)settings
         outChanged:(BOOL *)outChanged
            outSave:(BOOL *)outSave
          outReload:(BOOL *)outReload
           outReset:(BOOL *)outReset {
    if (outChanged) *outChanged = NO;
    if (outSave) *outSave = NO;
    if (outReload) *outReload = NO;
    if (outReset) *outReset = NO;

    NSEventType type = event.type;
    if (type == NSEventTypeKeyDown && !event.isARepeat) {
        NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        NSEventModifierFlags cleanMods = mods & (NSEventModifierFlagOption | NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagShift);
        unsigned short kc = event.keyCode;
        // Single dedicated HUD toggle shortcut: Opt+G
        if (kc == kVK_ANSI_G && cleanMods == NSEventModifierFlagOption) {
            [self toggleOverlay];
            return YES;
        }
        if (_overlayOpen && kc == kVK_Escape) {
            [self toggleOverlay];
            return YES;
        }
    }

    if (!_overlayOpen) return NO;
    if (type != NSEventTypeLeftMouseDown && type != NSEventTypeLeftMouseDragged && type != NSEventTypeLeftMouseUp) {
        return NO;
    }

    NSWindow *targetWin = event.window ?: win ?: [NSApp keyWindow] ?: [NSApp mainWindow];
    if (!targetWin || !targetWin.contentView) return NO;
    NSView *cv = targetWin.contentView;
    CGSize vs = cv.bounds.size;
    if (vs.width <= 1.0 || vs.height <= 1.0) return NO;

    CGPoint winPt = event.window ? event.locationInWindow : [targetWin convertPointFromScreen:[NSEvent mouseLocation]];
    CGPoint pt = [cv convertPoint:winPt fromView:nil];
    CGFloat mx = pt.x;
    CGFloat my = cv.isFlipped ? pt.y : (vs.height - pt.y);
    // Map pointer into the Metal layer's render space so hit boxes align in both native and Wine windows.
    CGSize ds;
    @synchronized (self) { ds = _drawViewSize; }
    if (ds.width > 1.0 && ds.height > 1.0) {
        mx = mx / vs.width * ds.width;
        my = my / vs.height * ds.height;
        vs = ds;
    }

    CGFloat scaleFit = fmin(1.0, fmin((vs.width - 16.0) / kPanelW, (vs.height - 16.0) / kPanelH));
    CGFloat drawW = kPanelW * scaleFit;
    CGFloat drawH = kPanelH * scaleFit;
    CGFloat hx = fmin(fmax(8.0, (CGFloat)settings.hudX), fmax(8.0, vs.width - drawW - 8.0));
    CGFloat hy = fmin(fmax(8.0, (CGFloat)settings.hudY), fmax(8.0, vs.height - drawH - 8.0));
    CGFloat lx = (mx - hx) / scaleFit;
    CGFloat ly = (my - hy) / scaleFit;
    BOOL inside = (lx >= 0 && lx <= kPanelW && ly >= 0 && ly <= kPanelH);

    if (type == NSEventTypeLeftMouseUp) {
        BOOL wasDragging = (_dragTarget != -1);
        _dragTarget = -1;
        if (wasDragging && outSave) *outSave = YES;
        return wasDragging || inside;
    }

    if (type == NSEventTypeLeftMouseDragged) {
        if (_dragTarget == -2) {
            settings.hudX = (float)fmin(fmax(8.0, _dragStartHudPos.x + (mx - _dragStartMouse.x)), fmax(8.0, vs.width - drawW - 8.0));
            settings.hudY = (float)fmin(fmax(8.0, _dragStartHudPos.y + (my - _dragStartMouse.y)), fmax(8.0, vs.height - drawH - 8.0));
            if (outChanged) *outChanged = YES;
            return YES;
        }
        if (_dragTarget >= 0 && _dragTarget < kNumSliders) {
            float t = (float)((lx - 12.0) / 214.0);
            t = fminf(1.0f, fmaxf(0.0f, t));
            float val = kSliders[_dragTarget].minVal + t * (kSliders[_dragTarget].maxVal - kSliders[_dragTarget].minVal);
            SetSliderValue(settings, _dragTarget, val);
            if (outChanged) *outChanged = YES;
            return YES;
        }
        return inside;
    }

    // LeftMouseDown
    if (!inside) return NO;

    // Close button [×]
    if (lx >= kPanelW - 26 && lx <= kPanelW - 4 && ly >= 2 && ly <= 24) {
        [self toggleOverlay];
        return YES;
    }

    // Titlebar drag
    if (ly <= 26) {
        _dragTarget = -2;
        _dragStartMouse = CGPointMake(mx, my);
        _dragStartHudPos = CGPointMake(hx, hy);
        return YES;
    }

    // Presets (y=93..115)
    if (ly >= 93 && ly <= 116) {
        const char *presets[4] = {"vivid", "natural", "cinema", "comfort"};
        CGFloat btnW = (kPanelW - 20 - 12) / 4.0;
        for (int i = 0; i < 4; i++) {
            CGFloat bx = 10 + i * (btnW + 4);
            if (lx >= bx && lx <= bx + btnW) {
                TrueHDRApplyPreset(&settings, presets[i]);
                if (outChanged) *outChanged = YES;
                if (outSave) *outSave = YES;
                return YES;
            }
        }
    }

    // Enable Checkbox (y=121..142)
    if (ly >= 121 && ly < 142) {
        settings.enabled = !settings.enabled;
        if (outChanged) *outChanged = YES;
        if (outSave) *outSave = YES;
        return YES;
    }

    // Sliders (y=172..328, 6 items)
    if (ly >= 172 && ly < 328 && lx >= 10 && lx <= 232) {
        int idx = (int)((ly - 172) / 26);
        if (idx >= 0 && idx < kNumSliders) {
            _dragTarget = idx;
            float t = (float)((lx - 12.0) / 214.0);
            t = fminf(1.0f, fmaxf(0.0f, t));
            float val = kSliders[idx].minVal + t * (kSliders[idx].maxVal - kSliders[idx].minVal);
            SetSliderValue(settings, idx, val);
            if (outChanged) *outChanged = YES;
            return YES;
        }
    }

    // Footer buttons (y=332..354)
    if (ly >= 332 && ly <= 356) {
        CGFloat actW = (kPanelW - 20 - 8) / 3.0;
        for (int i = 0; i < 3; i++) {
            CGFloat ax = 10 + i * (actW + 4);
            if (lx >= ax && lx <= ax + actW) {
                if (i == 0 && outReload) *outReload = YES;
                else if (i == 1 && outSave) *outSave = YES;
                else if (i == 2 && outReset) *outReset = YES;
                return YES;
            }
        }
    }

    return YES;
}

@end
