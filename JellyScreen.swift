// JellyScreen.swift — turns your whole macOS screen into real-time jelly.
//
// Inputs (all live, nothing pre-baked):
//   • Mouse         – drags the jelly; clicks send a shockwave.
//   • Screen motion – captured frames are diffed on the GPU. A coarse-scale optical flow
//                     tracks moving things: while an object moves the jelly LAGS behind it,
//                     when it starts/stops an inertia kick fires, and when it halts the jelly
//                     overshoots and wobbles. New content pops outward; constantly-changing
//                     regions (video, spinners) habituate.
//   • Typing        – every key press punches the jelly upward from where that key physically
//                     is on the keyboard (left/right position, and how far its row is from the
//                     screen). Needs Input Monitoring for your terminal; else a centre thump.
//   • Motion sensor – the hidden IMU on Apple Silicon MacBooks: tilt slides it, shake makes it
//                     lag, rotation swirls it. Needs a root helper (admin prompt).
//   • Haptics       – drives the trackpad's actuator directly (works without a finger on it),
//                     falls back to the public API (needs a finger on the trackpad).
//
// Settings: click 🍮 in the menu bar, or press ⌃⌥J anywhere (needs Input Monitoring).
//
// Build:
//   swiftc -O -swift-version 5 JellyScreen.swift -o JellyScreen \
//     -framework Cocoa -framework Metal -framework MetalKit -framework IOKit \
//     -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo
// Run:   ./JellyScreen   (Screen Recording for your terminal; Input Monitoring for key positions)
// Debug: JELLYSCREEN_DEBUG=1 ./JellyScreen   (prints capture + haptic levels)
// Quit:  Ctrl-C in the terminal, or the Quit button in the panel.

import Cocoa
import Metal
import MetalKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import IOKit
import IOKit.hid

let appName = "JellyScreen"
let debugMode = ProcessInfo.processInfo.environment["JELLYSCREEN_DEBUG"] != nil

// MARK: - Shaders

let shaderSrc = """
#include <metal_stdlib>
using namespace metal;

struct Params {
    float2 mouse;
    float2 mvel;
    float2 uni;       // uniform force on the whole jelly (tilt, shake)
    float  pressure;
    float  shock;
    float  aspect;
    float  motion;    // 1 on a processed screen frame, decays between
    float  kHome;
    float  damp;
    float  maxD;
    float  fMouse;
    float  fLag;      // lag behind moving objects
    float  fInert;    // start/stop inertia kick
    float  fPop;      // new-content ripples
    float  swirl;
    float  shockGain;
    float  kick;      // 1 on frames where flow was updated (apply accel once)
    int    keyCount;
    float  pad;
};

struct KeyHit { float2 pos; float strength; float radius; float2 dir; };

constant float DT     = 1.0 / 120.0;
constant float K_NEI  = 5000.0;  // neighbour spring stiffness (wave speed). Keep < ~6000.
constant float RADIUS = 0.11;
constant float HABIT  = 0.04;

// Manual bilinear filtering: 32-bit float textures are read, never hardware-filtered,
// so this works regardless of the GPU's float-filtering support.
static float4 bilerp(texture2d<float, access::read> t, float2 uv) {
    float2 sz = float2(t.get_width(), t.get_height());
    float2 p  = uv * sz - 0.5;
    float2 f  = fract(p);
    int2  i0  = int2(floor(p));
    int2  mx  = int2(sz) - 1;
    uint2 a = uint2(clamp(i0,              int2(0), mx));
    uint2 b = uint2(clamp(i0 + int2(1, 0), int2(0), mx));
    uint2 c = uint2(clamp(i0 + int2(0, 1), int2(0), mx));
    uint2 d = uint2(clamp(i0 + int2(1, 1), int2(0), mx));
    return mix(mix(t.read(a), t.read(b), f.x), mix(t.read(c), t.read(d), f.x), f.y);
}

kernel void clearK(texture2d<float, access::write> dst [[texture(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(float4(0), gid);
}

// Downsample the live screen to a luminance map (size = output texture size).
kernel void lumaK(texture2d<float, access::sample> scr [[texture(0)]],
                  texture2d<float, access::write>  out [[texture(1)]],
                  constant uint& taps [[buffer(0)]],
                  uint2 gid [[thread_position_in_grid]]) {
    uint w = out.get_width(), h = out.get_height();
    if (gid.x >= w || gid.y >= h) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 cell = 1.0 / float2(w, h);
    float2 uv0 = float2(gid) * cell;
    float acc = 0.0;
    for (uint i = 0; i < taps; i++) {
        for (uint j = 0; j < taps; j++) {
            float2 uv = uv0 + (float2(i, j) + 0.5) / float(taps) * cell;
            float3 c = scr.sample(s, uv, level(0)).rgb;
            acc += dot(c, float3(0.299, 0.587, 0.114));
        }
    }
    out.write(float4(acc / float(taps * taps), 0, 0, 1), gid);
}

// Fine-scale novelty (change a cell isn't already used to). out: z = novelty, w = baseline.
kernel void novK(texture2d<float, access::read>  cur  [[texture(0)]],
                 texture2d<float, access::read>  prev [[texture(1)]],
                 texture2d<float, access::read>  mold [[texture(2)]],
                 texture2d<float, access::write> mnew [[texture(3)]],
                 uint2 gid [[thread_position_in_grid]]) {
    int w = int(cur.get_width()), h = int(cur.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    if (gid.x < 2 || gid.y < 2 || int(gid.x) > w - 3 || int(gid.y) > h - 3) {
        mnew.write(float4(0), gid);
        return;
    }
    float ch = fabs(cur.read(gid).x - prev.read(gid).x);
    float4 old = mold.read(gid);
    float nov = max(0.0, ch - old.w * 1.5 - 0.01);
    float base = old.w + (ch - old.w) * HABIT;
    float novS = mix(old.z, nov, 0.6);
    mnew.write(float4(0, 0, novS, base), gid);
}

// Coarse-scale Lucas-Kanade optical flow (coarse cells handle big per-frame moves, like dragging
// a window). out: xy = smoothed flow (coarse cells/frame). acc: xy = acceleration (flow change).
kernel void flowCK(texture2d<float, access::read>  cur  [[texture(0)]],
                   texture2d<float, access::read>  prev [[texture(1)]],
                   texture2d<float, access::read>  mold [[texture(2)]],
                   texture2d<float, access::write> mnew [[texture(3)]],
                   texture2d<float, access::write> acc  [[texture(4)]],
                   uint2 gid [[thread_position_in_grid]]) {
    int w = int(cur.get_width()), h = int(cur.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    if (gid.x < 2 || gid.y < 2 || int(gid.x) > w - 3 || int(gid.y) > h - 3) {
        mnew.write(float4(0), gid);
        acc.write(float4(0), gid);
        return;
    }
    float sxx = 0, sxy = 0, syy = 0, sxt = 0, syt = 0, sat = 0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            uint2 q = uint2(int2(gid) + int2(dx, dy));
            float ix = 0.5 * (cur.read(q + uint2(1, 0)).x - cur.read(q - uint2(1, 0)).x);
            float iy = 0.5 * (cur.read(q + uint2(0, 1)).x - cur.read(q - uint2(0, 1)).x);
            float it = cur.read(q).x - prev.read(q).x;
            sxx += ix * ix; sxy += ix * iy; syy += iy * iy;
            sxt += ix * it; syt += iy * it;
            sat += fabs(it);
        }
    }
    float lam = 0.002;
    float a = sxx + lam, d = syy + lam;
    float det = a * d - sxy * sxy;
    float2 b = float2(-sxt, -syt);
    float2 fl = float2(d * b.x - sxy * b.y, -sxy * b.x + a * b.y) / det;
    float fm = length(fl);
    if (fm > 2.5) fl *= 2.5 / fm;
    float conf = saturate((sxx + syy) * 8.0);              // trust flow only where there is texture
    float act  = saturate((sat / 9.0 - 0.004) * 40.0);     // and where something actually changed

    float4 old = mold.read(gid);
    float2 flow = mix(old.xy, fl * conf * act, 0.5);
    if (length(flow) < 0.04) flow = float2(0);
    float2 a2 = flow - old.xy;
    if (length(a2) < 0.03) a2 = float2(0);
    mnew.write(float4(flow, 0, 0), gid);
    acc.write(float4(a2, 0, 0), gid);
}

kernel void stepK(texture2d<float, access::read>  src  [[texture(0)]],
                  texture2d<float, access::write> dst  [[texture(1)]],
                  texture2d<float, access::read>  mot  [[texture(2)]],
                  texture2d<float, access::read>  cmot [[texture(3)]],
                  texture2d<float, access::read>  cacc [[texture(4)]],
                  constant Params& p [[buffer(0)]],
                  constant KeyHit* keys [[buffer(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width(), h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;
    if (gid.x == 0 || gid.y == 0 || gid.x == w - 1 || gid.y == h - 1) {
        dst.write(float4(0), gid);   // pinned edges
        return;
    }
    float4 c = src.read(gid);
    float2 d = c.xy, v = c.zw;

    float2 lap = src.read(gid + uint2(1, 0)).xy + src.read(gid - uint2(1, 0)).xy
               + src.read(gid + uint2(0, 1)).xy + src.read(gid - uint2(0, 1)).xy
               - 4.0 * d;

    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float2 q  = (uv - p.mouse) * float2(p.aspect, 1.0);
    float  g  = exp(-dot(q, q) / (2.0 * RADIUS * RADIUS));

    float2 force = K_NEI * lap - p.kHome * d - p.damp * v;
    force += p.mvel * g * p.fMouse;                                    // mouse drag
    force += normalize(q + float2(1e-5)) * g * p.shockGain * p.shock;  // click shockwave
    force += p.uni;                                                    // tilt / shake
    float2 qc = (uv - 0.5) * float2(p.aspect, 1.0);
    force += float2(-qc.y, qc.x) * p.swirl;                            // gyro swirl

    // key presses: a punch from where the key physically sits below the screen, mostly
    // upward (toward the top of the screen) and spreading out radially from the key
    for (int i = 0; i < p.keyCount; i++) {
        float2 qk = (uv - keys[i].pos) * float2(p.aspect, 1.0);
        float r = keys[i].radius;
        float gk = exp(-dot(qk, qk) / (2.0 * r * r));
        float2 radial = normalize(qk + float2(1e-5));
        float2 dir = normalize(radial + keys[i].dir * 0.8 + float2(1e-5));
        force += dir * gk * keys[i].strength;
    }

    // screen motion
    float2 cf = bilerp(cmot, uv).xy;                  // flow, coarse cells/frame
    float2 ca = bilerp(cacc, uv).xy;                  // acceleration
    force += -cf * p.fLag * p.motion;                 // lag while moving (springs back on stop)
    force += -ca * p.fInert * p.kick;                 // start: pushed back, stop: thrown forward
    float nx = mot.read(gid + uint2(1, 0)).z - mot.read(gid - uint2(1, 0)).z;
    float ny = mot.read(gid + uint2(0, 1)).z - mot.read(gid - uint2(0, 1)).z;
    float popScale = 1.0 / (1.0 + 3.0 * length(cf)); // moving objects don't also pop
    force += -float2(nx, ny) * p.fPop * p.motion * popScale;

    v += force * DT;
    d += v * DT;
    float m = length(d);
    if (m > p.maxD) { d *= p.maxD / m; v *= 0.5; }
    dst.write(float4(d, v), gid);
}

// Sums a vector magnitude over a texture into acc[slot] (fixed point x1000).
// mode 0: |zw| (jelly velocity), mode 1: |xy| (object acceleration). All threads reach simd_sum.
kernel void sumK(texture2d<float, access::read> t [[texture(0)]],
                 device atomic_uint* acc [[buffer(0)]],
                 constant uint& mode [[buffer(1)]],
                 uint2 gid [[thread_position_in_grid]],
                 uint lane [[thread_index_in_simdgroup]]) {
    float e = 0.0;
    if (gid.x < t.get_width() && gid.y < t.get_height()) {
        float4 v = t.read(gid);
        e = (mode == 0) ? length(v.zw) : length(v.xy);
    }
    float s = simd_sum(e);
    if (lane == 0) atomic_fetch_add_explicit(&acc[mode], uint(s * 1000.0), memory_order_relaxed);
}

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut vs(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv  = float2(p.x, 1.0 - p.y);
    return o;
}

fragment float4 fs(VOut in [[stage_in]],
                   texture2d<float, access::sample> scr [[texture(0)]],
                   texture2d<float, access::read>   fld [[texture(1)]],
                   constant float& topFrac [[buffer(0)]]) {
    constexpr sampler ss(filter::linear, address::clamp_to_edge);

    // the window covers the screen below the menu-bar strip; map back to full-screen uv
    float2 uv = float2(in.uv.x, in.uv.y * (1.0 - topFrac) + topFrac);

    float2 px  = 1.0 / float2(fld.get_width(), fld.get_height());
    float2 d   = bilerp(fld, uv).xy;
    float2 dxp = bilerp(fld, uv + float2(px.x, 0)).xy, dxm = bilerp(fld, uv - float2(px.x, 0)).xy;
    float2 dyp = bilerp(fld, uv + float2(0, px.y)).xy, dym = bilerp(fld, uv - float2(0, px.y)).xy;
    float div = (dxp.x - dxm.x) + (dyp.y - dym.y);     // > 0 stretched (thin), < 0 squashed (thick)

    // refraction through the jelly with a little dispersion (red/blue split grows with offset)
    const float ca = 0.18;
    float3 col;
    col.r = scr.sample(ss, uv - d * (1.0 + ca)).r;
    col.g = scr.sample(ss, uv - d).g;
    col.b = scr.sample(ss, uv - d * (1.0 - ca)).b;

    // thickness shading: squashed regions darken slightly, stretched regions brighten
    col *= 1.0 + clamp(div * 5.0, -0.22, 0.22);

    // the refraction offset is proportional to the surface slope, so use it as the normal;
    // flat (resting) jelly has no highlight at all
    float3 n = normalize(float3(-d * 14.0, 1.0));
    float3 L = normalize(float3(-0.45, -0.6, 0.66));
    float spec = pow(saturate(dot(reflect(-L, n), float3(0, 0, 1))), 48.0);
    col += spec * 0.35;

    return float4(saturate(col), 1.0);
}
"""

// MARK: - Settings

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    var enabled = true
    var jellyness = 0.5          // master knob 0...1
    var mouseOn = true,   mouse = 0.4
    var motionOn = true,  motion = 0.7
    var typingOn = true,  typing = 1.0
    var sensorOn = false, sensor = 1.0      // off by default: needs an admin prompt
    var hapticsOn = true, haptics = 0.6
    var invertTilt = false

    static let defaults: [String: Any] = [
        "enabled": true, "jellyness": 0.5,
        "mouseOn": true, "mouse": 0.4,
        "motionOn": true, "motion": 0.7,
        "typingOn": true, "typing": 1.0,
        "sensorOn": false, "sensor": 1.0,
        "hapticsOn": true, "haptics": 0.6,
        "invertTilt": false,
    ]

    init() { d.register(defaults: Settings.defaults); load() }

    func load() {
        enabled = d.bool(forKey: "enabled");     jellyness = d.double(forKey: "jellyness")
        mouseOn = d.bool(forKey: "mouseOn");     mouse = d.double(forKey: "mouse")
        motionOn = d.bool(forKey: "motionOn");   motion = d.double(forKey: "motion")
        typingOn = d.bool(forKey: "typingOn");   typing = d.double(forKey: "typing")
        sensorOn = d.bool(forKey: "sensorOn");   sensor = d.double(forKey: "sensor")
        hapticsOn = d.bool(forKey: "hapticsOn"); haptics = d.double(forKey: "haptics")
        invertTilt = d.bool(forKey: "invertTilt")
    }

    func save() {
        d.set(enabled, forKey: "enabled");     d.set(jellyness, forKey: "jellyness")
        d.set(mouseOn, forKey: "mouseOn");     d.set(mouse, forKey: "mouse")
        d.set(motionOn, forKey: "motionOn");   d.set(motion, forKey: "motion")
        d.set(typingOn, forKey: "typingOn");   d.set(typing, forKey: "typing")
        d.set(sensorOn, forKey: "sensorOn");   d.set(sensor, forKey: "sensor")
        d.set(hapticsOn, forKey: "hapticsOn"); d.set(haptics, forKey: "haptics")
        d.set(invertTilt, forKey: "invertTilt")
    }

    func reset() {
        for k in Settings.defaults.keys { d.removeObject(forKey: k) }
        load()
    }

    var hasShownPanel: Bool {
        get { d.bool(forKey: "hasShownPanel") }
        set { d.set(newValue, forKey: "hasShownPanel") }
    }
}

// MARK: - Shared types (layouts must match the Metal structs)

struct Params {
    var mouse = SIMD2<Float>(0.5, 0.5)
    var mvel = SIMD2<Float>(0, 0)
    var uni = SIMD2<Float>(0, 0)
    var pressure: Float = 0
    var shock: Float = 0
    var aspect: Float = 1
    var motion: Float = 0
    var kHome: Float = 55
    var damp: Float = 2.7
    var maxD: Float = 0.08
    var fMouse: Float = 0
    var fLag: Float = 0
    var fInert: Float = 0
    var fPop: Float = 0
    var swirl: Float = 0
    var shockGain: Float = 0
    var kick: Float = 0
    var keyCount: Int32 = 0
    var pad: Float = 0
}

struct KeyHit {
    var pos = SIMD2<Float>(0.5, 1.0)
    var strength: Float = 0
    var radius: Float = 0.07
    var dir = SIMD2<Float>(0, -1)      // up the screen (uv y grows downward)
}

let maxKeyHits = 16

final class Captured {
    let cv: CVMetalTexture
    let tex: MTLTexture
    let id: Int
    init(cv: CVMetalTexture, tex: MTLTexture, id: Int) { self.cv = cv; self.tex = tex; self.id = id }
}

// MARK: - Keyboard geometry (US/ISO Mac laptop layout, key centres in key-units; total width 15u)

struct KeyPos { let x: Float; let row: Float; let w: Float }

let keyMap: [Int: KeyPos] = [
    // touch-bar / function row
    0x35: KeyPos(x: 0.75, row: 0, w: 1.5),                                                    // esc
    0x7A: KeyPos(x: 2.0, row: 0, w: 1), 0x78: KeyPos(x: 3.0, row: 0, w: 1), 0x63: KeyPos(x: 4.0, row: 0, w: 1),
    0x76: KeyPos(x: 5.0, row: 0, w: 1), 0x60: KeyPos(x: 6.0, row: 0, w: 1), 0x61: KeyPos(x: 7.0, row: 0, w: 1),
    0x62: KeyPos(x: 8.0, row: 0, w: 1), 0x64: KeyPos(x: 9.0, row: 0, w: 1), 0x65: KeyPos(x: 10.0, row: 0, w: 1),
    0x6D: KeyPos(x: 11.0, row: 0, w: 1), 0x67: KeyPos(x: 12.0, row: 0, w: 1), 0x6F: KeyPos(x: 13.0, row: 0, w: 1),
    // number row
    0x32: KeyPos(x: 0.5, row: 1, w: 1), 0x12: KeyPos(x: 1.5, row: 1, w: 1), 0x13: KeyPos(x: 2.5, row: 1, w: 1),
    0x14: KeyPos(x: 3.5, row: 1, w: 1), 0x15: KeyPos(x: 4.5, row: 1, w: 1), 0x17: KeyPos(x: 5.5, row: 1, w: 1),
    0x16: KeyPos(x: 6.5, row: 1, w: 1), 0x1A: KeyPos(x: 7.5, row: 1, w: 1), 0x1C: KeyPos(x: 8.5, row: 1, w: 1),
    0x19: KeyPos(x: 9.5, row: 1, w: 1), 0x1D: KeyPos(x: 10.5, row: 1, w: 1), 0x1B: KeyPos(x: 11.5, row: 1, w: 1),
    0x18: KeyPos(x: 12.5, row: 1, w: 1), 0x33: KeyPos(x: 14.0, row: 1, w: 2),                // delete
    // qwerty row
    0x30: KeyPos(x: 0.75, row: 2, w: 1.5), 0x0C: KeyPos(x: 2.0, row: 2, w: 1), 0x0D: KeyPos(x: 3.0, row: 2, w: 1),
    0x0E: KeyPos(x: 4.0, row: 2, w: 1), 0x0F: KeyPos(x: 5.0, row: 2, w: 1), 0x11: KeyPos(x: 6.0, row: 2, w: 1),
    0x10: KeyPos(x: 7.0, row: 2, w: 1), 0x20: KeyPos(x: 8.0, row: 2, w: 1), 0x22: KeyPos(x: 9.0, row: 2, w: 1),
    0x1F: KeyPos(x: 10.0, row: 2, w: 1), 0x23: KeyPos(x: 11.0, row: 2, w: 1), 0x21: KeyPos(x: 12.0, row: 2, w: 1),
    0x1E: KeyPos(x: 13.0, row: 2, w: 1), 0x2A: KeyPos(x: 14.25, row: 2, w: 1.5),
    // home row
    0x00: KeyPos(x: 2.25, row: 3, w: 1), 0x01: KeyPos(x: 3.25, row: 3, w: 1), 0x02: KeyPos(x: 4.25, row: 3, w: 1),
    0x03: KeyPos(x: 5.25, row: 3, w: 1), 0x05: KeyPos(x: 6.25, row: 3, w: 1), 0x04: KeyPos(x: 7.25, row: 3, w: 1),
    0x26: KeyPos(x: 8.25, row: 3, w: 1), 0x28: KeyPos(x: 9.25, row: 3, w: 1), 0x25: KeyPos(x: 10.25, row: 3, w: 1),
    0x29: KeyPos(x: 11.25, row: 3, w: 1), 0x27: KeyPos(x: 12.25, row: 3, w: 1), 0x24: KeyPos(x: 13.875, row: 3, w: 2.25), // return
    // bottom letter row
    0x0A: KeyPos(x: 1.8, row: 4, w: 1), 0x06: KeyPos(x: 2.75, row: 4, w: 1), 0x07: KeyPos(x: 3.75, row: 4, w: 1),
    0x08: KeyPos(x: 4.75, row: 4, w: 1), 0x09: KeyPos(x: 5.75, row: 4, w: 1), 0x0B: KeyPos(x: 6.75, row: 4, w: 1),
    0x2D: KeyPos(x: 7.75, row: 4, w: 1), 0x2E: KeyPos(x: 8.75, row: 4, w: 1), 0x2B: KeyPos(x: 9.75, row: 4, w: 1),
    0x2F: KeyPos(x: 10.75, row: 4, w: 1), 0x2C: KeyPos(x: 11.75, row: 4, w: 1),
    0x7E: KeyPos(x: 14.0, row: 4, w: 1),                                                      // up arrow
    // space row
    0x31: KeyPos(x: 7.25, row: 5, w: 6),                                                      // space
    0x7B: KeyPos(x: 13.5, row: 5, w: 1), 0x7D: KeyPos(x: 14.0, row: 5, w: 1), 0x7C: KeyPos(x: 14.5, row: 5, w: 1),
]

// MARK: - Key input (CGEventTap — needs Input Monitoring)

final class KeyInput {
    fileprivate var tap: CFMachPort?
    private let lock = NSLock()
    private var events: [(code: Int, isRepeat: Bool)] = []
    private(set) var active = false
    var onHotkey: (() -> Void)?

    fileprivate func push(_ code: Int, _ rep: Bool) {
        lock.lock(); events.append((code, rep)); lock.unlock()
    }

    func drain() -> [(code: Int, isRepeat: Bool)] {
        lock.lock(); let e = events; events.removeAll(); lock.unlock()
        return e
    }

    @discardableResult
    func start() -> Bool {
        if active { return true }
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        let mask = (1 as CGEventMask) << CGEventMask(CGEventType.keyDown.rawValue)
        let cb: CGEventTapCallBack = { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<KeyInput>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            if type == .keyDown {
                let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
                let rep = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                let f = event.flags
                // ⌃⌥J toggles the settings panel (works even if the menu-bar icon is hidden)
                if code == 0x26, !rep, f.contains(.maskControl), f.contains(.maskAlternate), !f.contains(.maskCommand) {
                    DispatchQueue.main.async { me.onHotkey?() }
                } else {
                    me.push(code, rep)
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .listenOnly, eventsOfInterest: mask, callback: cb,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        active = true
        return true
    }
}

// MARK: - Haptics (private MultitouchSupport actuator, loaded at runtime; public API as fallback)

final class HapticEngine {
    typealias CreateFn = @convention(c) (UInt64) -> UnsafeMutableRawPointer?
    typealias OpenFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias ActFn = @convention(c) (UnsafeMutableRawPointer, Int32, UInt32, Float, Float) -> Int32

    private var actuators: [UnsafeMutableRawPointer] = []
    private var act: ActFn?
    private var lastFire = 0.0
    private(set) var status = "Haptics: starting…"

    static func ids(_ cls: String, _ key: String) -> [UInt64] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { return [] }
        var out: [UInt64] = []
        var s = IOIteratorNext(it)
        while s != 0 {
            if let n = IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber {
                out.append(n.uint64Value)
            }
            IOObjectRelease(s)
            s = IOIteratorNext(it)
        }
        IOObjectRelease(it)
        return out
    }

    init() {
        // dlopen/dlsym rather than linking: calling private framework symbols directly can crash on arm64e
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_NOW),
              let c = dlsym(h, "MTActuatorCreateFromDeviceID"),
              let o = dlsym(h, "MTActuatorOpen"),
              let a = dlsym(h, "MTActuatorActuate") else {
            status = "Haptics: system fallback (needs a finger on the trackpad)"
            return
        }
        let create = unsafeBitCast(c, to: CreateFn.self)
        let openFn = unsafeBitCast(o, to: OpenFn.self)
        act = unsafeBitCast(a, to: ActFn.self)

        // The trackpad's "Multitouch ID" differs per Mac, so read it from the registry.
        var ids = HapticEngine.ids("AppleMultitouchDevice", "Multitouch ID")
        for id in HapticEngine.ids("AppleMultitouchTrackpadHIDEventDriver", "mt-device-id") where !ids.contains(id) { ids.append(id) }
        if ids.isEmpty { ids = [0x200000001000000] }     // value used in a known-good sample, as a last resort
        for id in ids {
            if let ref = create(id), openFn(ref) == 0 { actuators.append(ref) }
        }
        status = actuators.isEmpty
            ? "Haptics: no actuator found — system fallback (needs a finger on the trackpad)"
            : "Haptics: trackpad actuator ready"
    }

    /// actuation IDs: 1 weak click, 2 strong click, 3 buzz, 4 light tap, 5 medium tap, 6 strong tap
    func fire(_ id: Int32) {
        let now = CACurrentMediaTime()
        guard now - lastFire > 0.045 else { return }
        lastFire = now
        var ok = false
        if let act = act { for r in actuators { if act(r, id, 0, 0, 0) == 0 { ok = true } } }
        if !ok { NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) }
    }

    func test() {
        for (i, id) in [Int32(4), 5, 6, 2].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35 * Double(i)) { [weak self] in
                self?.lastFire = 0
                self?.fire(id)
            }
        }
    }
}

// MARK: - Motion sensor (receiver side, runs in the normal app)

final class IMUReceiver {
    let path = "/tmp/jellyscreen-imu-\(getuid()).sock"
    private var fd: Int32 = -1
    private var src: DispatchSourceRead?
    private let queue = DispatchQueue(label: "jellyscreen.imu")
    private let lock = NSLock()

    private var grav = SIMD3<Float>(0, 0, 0)
    private var haveGrav = false
    private var tiltBase = SIMD2<Float>(0, 0)
    private var lin = SIMD3<Float>(0, 0, 0)
    private var gyro = SIMD3<Float>(0, 0, 0)
    private var lastSample = 0.0
    private var lastBeat = 0.0
    private var counts = (accel: 0, gyro: 0, total: 0)
    private(set) var lastLaunch = 0.0

    func start() {
        unlink(path)
        fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strncpy($0, path, 103) }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard r == 0 else { close(fd); fd = -1; return }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.drain() }
        s.resume()
        src = s
    }

    func stop() { src?.cancel(); if fd >= 0 { close(fd) }; unlink(path) }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 64)
        while true {
            let n = recv(fd, &buf, 64, 0)
            if n < 16 { break }
            let kind = buf.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
            let v = buf.withUnsafeBytes { SIMD3<Float>($0.load(fromByteOffset: 4, as: Float.self),
                                                       $0.load(fromByteOffset: 8, as: Float.self),
                                                       $0.load(fromByteOffset: 12, as: Float.self)) }
            handle(kind, v)
        }
    }

    private func handle(_ kind: UInt32, _ v: SIMD3<Float>) {
        lock.lock(); defer { lock.unlock() }
        switch kind {
        case 1:   // accelerometer, in g
            lastSample = CACurrentMediaTime()
            if !haveGrav { grav = v; tiltBase = SIMD2(v.x, v.y); haveGrav = true }  // start level
            grav += (v - grav) * 0.06                        // gravity: low-pass (helper sends ~100 Hz)
            let xy = SIMD2<Float>(grav.x, grav.y)
            tiltBase += (xy - tiltBase) * 0.00033            // slow auto-zero (~30s)
            lin = lin * 0.6 + (v - grav) * 0.4               // linear accel: high-pass
        case 2:   // gyroscope, in deg/s
            lastSample = CACurrentMediaTime()
            gyro = gyro * 0.5 + v * 0.5
        case 98:  // helper heartbeat: x = accel devices, y = gyro devices, z = raw reports so far
            lastBeat = CACurrentMediaTime()
            counts = (Int(v.x), Int(v.y), Int(v.z))
        default: break
        }
    }

    struct Snapshot { var tilt: SIMD2<Float>; var lin: SIMD3<Float>; var gyro: SIMD3<Float>; var live: Bool }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let live = CACurrentMediaTime() - lastSample < 1.0
        var g = gyro
        for i in 0..<3 where abs(g[i]) < 2 { g[i] = 0 }      // deadzone
        return Snapshot(tilt: SIMD2(grav.x, grav.y) - tiltBase, lin: lin, gyro: g, live: live)
    }

    var statusText: String {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        if now - lastSample < 1.0 { return "Sensor: live (accel + gyro)" }
        if now - lastBeat < 3.0 {
            if counts.accel == 0 && counts.gyro == 0 { return "Sensor: none found on this Mac" }
            return counts.total == 0 ? "Sensor: helper running, no samples yet" : "Sensor: waiting for samples…"
        }
        return "Sensor: not connected (log: /tmp/jellyscreen-imu-helper.log)"
    }
    var isLive: Bool { lock.lock(); defer { lock.unlock() }; return CACurrentMediaTime() - lastSample < 1.0 }
    var helperAlive: Bool { lock.lock(); defer { lock.unlock() }; return CACurrentMediaTime() - lastBeat < 3.0 }

    /// Starts this same binary as root (admin password prompt) to read the IMU and forward it here.
    func launchHelper() {
        let now = CACurrentMediaTime()
        guard now - lastLaunch > 5, !isLive, !helperAlive else { return }
        lastLaunch = now
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              !exe.contains("'"), !exe.contains("\""), !exe.contains("\\") else {
            print("Can't start sensor helper: odd executable path"); return
        }
        let cmd = "'\(exe)' --imu-helper \(getpid()) \(getuid()) >/dev/null 2>&1 &"
        let script = "do shell script \"\(cmd)\" with administrator privileges"
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }
}

// MARK: - Motion sensor (root helper side: `JellyScreen --imu-helper <mainPid> <uid>`)

var helperFD: Int32 = -1
var helperTotal = 0
var accSum = SIMD3<Float>(0, 0, 0), gyrSum = SIMD3<Float>(0, 0, 0)
var accN = 0, gyrN = 0

struct IMUPacket { var kind: UInt32; var x: Float; var y: Float; var z: Float }

func helperSend(_ kind: UInt32, _ x: Float, _ y: Float, _ z: Float) {
    var pkt = IMUPacket(kind: kind, x: x, y: y, z: z)
    _ = withUnsafeBytes(of: &pkt) { send(helperFD, $0.baseAddress, 16, 0) }
}

func helperLog(_ s: String) {
    if let f = fopen("/tmp/jellyscreen-imu-helper.log", "a") { fputs(s + "\n", f); fclose(f) }
}

let imuReportCB: IOHIDReportCallback = { ctx, _, _, _, _, report, length in
    guard length >= 18 else { return }
    let kind = UInt(bitPattern: ctx)     // 1 = accel, 2 = gyro
    let raw = UnsafeRawPointer(report)
    let v = SIMD3<Float>(Float(raw.loadUnaligned(fromByteOffset: 6, as: Int32.self)),
                         Float(raw.loadUnaligned(fromByteOffset: 10, as: Int32.self)),
                         Float(raw.loadUnaligned(fromByteOffset: 14, as: Int32.self))) / 65536
    helperTotal += 1
    if helperTotal == 1 { helperLog("first report kind=\(kind) len=\(length)") }
    // the sensor reports ~800 Hz; forward block averages (~100 Hz)
    if kind == 1 {
        accSum += v; accN += 1
        if accN >= 8 { let a = accSum / Float(accN); helperSend(1, a.x, a.y, a.z); accSum = .zero; accN = 0 }
    } else {
        gyrSum += v; gyrN += 1
        if gyrN >= 8 { let g = gyrSum / Float(gyrN); helperSend(2, g.x, g.y, g.z); gyrSum = .zero; gyrN = 0 }
    }
}

func setSPUReporting(_ on: Bool) {
    // Properties must be set on the AppleSPUHIDDriver registry services (setting them on the
    // IOHIDDevice is silently ignored), and only root can change them.
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it) == KERN_SUCCESS else { return }
    var s = IOIteratorNext(it)
    while s != 0 {
        let v: Int = on ? 1 : 0
        let r1 = IORegistryEntrySetCFProperty(s, "SensorPropertyReportingState" as CFString, v as CFNumber)
        let r2 = IORegistryEntrySetCFProperty(s, "SensorPropertyPowerState" as CFString, v as CFNumber)
        let r3 = IORegistryEntrySetCFProperty(s, "ReportInterval" as CFString, (on ? 1000 : 0) as CFNumber)
        if on { helperLog("wake driver: \(r1) \(r2) \(r3)") }
        IOObjectRelease(s)
        s = IOIteratorNext(it)
    }
    IOObjectRelease(it)
}

func runIMUHelper(mainPid: pid_t, uid: uid_t) -> Never {
    helperLog("helper start pid=\(getpid()) euid=\(geteuid()) main=\(mainPid)")
    let path = "/tmp/jellyscreen-imu-\(uid).sock"
    helperFD = socket(AF_UNIX, SOCK_DGRAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutablePointer(to: &addr.sun_path) { p in
        p.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strncpy($0, path, 103) }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let cr = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(helperFD, $0, len) }
    }
    if cr != 0 { helperLog("connect failed errno=\(errno)"); exit(1) }

    func intProp(_ s: io_service_t, _ keys: [String]) -> Int? {
        for k in keys {
            if let v = IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int { return v }
        }
        return nil
    }
    func strProp(_ s: io_service_t, _ key: String) -> String? {
        IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }

    setSPUReporting(true)

    var accelCount = 0, gyroCount = 0
    var it2: io_iterator_t = 0
    if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"), &it2) == KERN_SUCCESS {
        var s = IOIteratorNext(it2)
        while s != 0 {
            let page = intProp(s, ["PrimaryUsagePage", "DeviceUsagePage"])
            let usage = intProp(s, ["PrimaryUsage", "DeviceUsage"])
            let product = strProp(s, "Product")
            helperLog("SPU device page=\(page.map { String($0, radix: 16) } ?? "nil") usage=\(usage ?? -1) product=\(product ?? "nil")")
            var kind = 0
            if page == 0xFF00 && usage == 3 { kind = 1 } else if page == 0xFF00 && usage == 9 { kind = 2 }
            else if product?.lowercased() == "accel" { kind = 1 } else if product?.lowercased() == "gyro" { kind = 2 }
            if kind != 0 {
                if let dev = IOHIDDeviceCreate(kCFAllocatorDefault, s) {
                    let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
                    helperLog("device kind=\(kind) open=\(r)")
                    if r == kIOReturnSuccess {
                        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
                        IOHIDDeviceRegisterInputReportCallback(dev, buf, 4096, imuReportCB,
                                                               UnsafeMutableRawPointer(bitPattern: kind))
                        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
                        if kind == 1 { accelCount += 1 } else { gyroCount += 1 }
                    }
                }
            }
            IOObjectRelease(s)
            s = IOIteratorNext(it2)
        }
        IOObjectRelease(it2)
    }
    helperLog("found accel=\(accelCount) gyro=\(gyroCount)")
    helperSend(98, Float(accelCount), Float(gyroCount), 0)
    if accelCount == 0 && gyroCount == 0 { exit(0) }

    // heartbeat + exit when the main app goes away
    let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
        helperSend(98, Float(accelCount), Float(gyroCount), Float(helperTotal))
        if kill(mainPid, 0) != 0 { setSPUReporting(false); exit(0) }
    }
    RunLoop.current.add(timer, forMode: .default)
    CFRunLoopRun()
    exit(0)
}

// MARK: - Screen capture (ScreenCaptureKit → Metal textures)

/// Kept separate from the renderer so the capture callbacks (on a background queue) never touch
/// main-actor UI objects.
final class FrameSource: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var latest: Captured?
    private var counter = 0
    private var stream: SCStream?
    private var texCache: CVMetalTextureCache?
    private let queue = DispatchQueue(label: "jellyscreen.capture", qos: .userInteractive)
    var onStopped: ((Error) -> Void)?

    init(device: MTLDevice) {
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &texCache)
    }

    var frame: Captured? { lock.lock(); defer { lock.unlock() }; return latest }
    var framesReceived: Int { lock.lock(); defer { lock.unlock() }; return counter }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return stream != nil }

    func clear() { lock.lock(); latest = nil; lock.unlock() }

    func start(pid: pid_t, displayID: CGDirectDisplayID, pixelW: Int, pixelH: Int, ownWindows: [CGWindowID]) async throws {
        await stop()

        // Our overlay MUST be excluded, or the capture sees our own output (black at first) and
        // feeds it back forever. The app/window list can lag behind a window just ordered in, so
        // retry until we can see ourselves. Prefer excluding the whole app (covers new windows too).
        var filter: SCContentFilter?
        for attempt in 0..<20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw NSError(domain: appName, code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
            }
            let mine = content.applications.filter { $0.processID == pid }
            if !mine.isEmpty {
                filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
                if debugMode { print("[\(appName)] excluding own app (attempt \(attempt))") }
                break
            }
            let wins = content.windows.filter { ownWindows.contains($0.windowID) || $0.owningApplication?.processID == pid }
            if wins.contains(where: { ownWindows.contains($0.windowID) }) {
                filter = SCContentFilter(display: display, excludingWindows: wins)
                if debugMode { print("[\(appName)] excluding \(wins.count) own windows (attempt \(attempt))") }
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let f = filter else {
            throw NSError(domain: appName, code: 2, userInfo: [NSLocalizedDescriptionKey:
                "Couldn't find JellyScreen's own window to exclude from the capture"])
        }

        let cfg = SCStreamConfiguration()
        cfg.width = pixelW
        cfg.height = pixelH
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.displayP3
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 6           // we hold ~4 frames (latest + in-flight GPU work)
        cfg.showsCursor = false
        let s = SCStream(filter: f, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        lock.withLock { stream = s }
    }

    func stop() async {
        let s: SCStream? = lock.withLock {
            let old = stream; stream = nil; latest = nil
            return old
        }
        if let s = s { try? await s.stopCapture() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid else { return }
        // Only use complete frames. Idle frames have no new image, and blank/suspended frames
        // can be black; if one of those were kept on a static screen the overlay would stay black.
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = arr.first,
              let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw), status == .complete else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sb), let cache = texCache else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cv: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard r == kCVReturnSuccess, let cvt = cv, let tex = CVMetalTextureGetTexture(cvt) else { return }
        lock.lock()
        counter += 1
        latest = Captured(cv: cvt, tex: tex, id: counter)
        let n = counter
        lock.unlock()
        if n % 120 == 0 { CVMetalTextureCacheFlush(cache, 0) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); if self.stream === stream { self.stream = nil; latest = nil }; lock.unlock()
        print("Capture stopped: \(error.localizedDescription)")
        DispatchQueue.main.async { self.onStopped?(error) }
    }
}

// MARK: - Renderer

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let screen: NSScreen
    let imu: IMUReceiver
    let keys: KeyInput
    let haptics: HapticEngine
    let frames: FrameSource
    var topFrac: Float = 0

    var stepPSO: MTLComputePipelineState!
    var clearPSO: MTLComputePipelineState!
    var lumaPSO: MTLComputePipelineState!
    var novPSO: MTLComputePipelineState!
    var flowPSO: MTLComputePipelineState!
    var sumPSO: MTLComputePipelineState!
    var renderPSO: MTLRenderPipelineState!

    var fieldA: MTLTexture!, fieldB: MTLTexture!
    var lumaCur: MTLTexture!, lumaPrev: MTLTexture!       // fine (grid) luminance
    var motA: MTLTexture!, motB: MTLTexture!              // fine novelty state
    var lumaCCur: MTLTexture!, lumaCPrev: MTLTexture!     // coarse luminance
    var cmotA: MTLTexture!, cmotB: MTLTexture!            // coarse flow state
    var cacc: MTLTexture!                                 // coarse acceleration
    var gw = 320, gh = 180, cw = 80, ch = 45

    var needClear = true
    var lumaInit = false
    var lastFrameID = -1
    var framesSinceNew = 0
    var motionEnv: Float = 0

    // GPU → CPU readback (written in command-buffer completion handlers)
    let statLock = NSLock()
    var meanSpeed: Float = 0
    var meanAcc: Float = 0

    var statBufs: [MTLBuffer] = []
    var frameIndex = 0
    let inflight = DispatchSemaphore(value: 3)

    // input state
    var lastMouse = SIMD2<Float>(0.5, 0.5)
    var mvel = SIMD2<Float>(0, 0)
    var lastTime = CACurrentMediaTime()
    var wasDown = false
    var lastSinceKey = Double.infinity
    var fallbackWait = 0
    struct ActiveHit { var start: Double; var dur: Double; var hit: KeyHit; var applied: Bool }
    var activeHits: [ActiveHit] = []
    var lastKeyTime = 0.0
    var keyInterval = 0.3
    var prevSpeed: Float = 0
    var lastHaptic = 0.0
    var lastShakeHaptic = 0.0
    var lastDebug = 0.0
    var peakSpeed: Float = 0, peakDelta: Float = 0, peakAcc: Float = 0

    init?(screen: NSScreen, imu: IMUReceiver, keys: KeyInput, haptics: HapticEngine) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else { return nil }
        device = dev; queue = q; self.screen = screen; self.imu = imu; self.keys = keys; self.haptics = haptics
        frames = FrameSource(device: dev)
        super.init()

        do {
            let opts = MTLCompileOptions()
            opts.languageVersion = .version2_4
            let lib = try dev.makeLibrary(source: shaderSrc, options: opts)
            func fn(_ n: String) throws -> MTLFunction {
                guard let f = lib.makeFunction(name: n) else {
                    throw NSError(domain: appName, code: 3, userInfo: [NSLocalizedDescriptionKey: "missing shader \(n)"])
                }
                return f
            }
            func pso(_ n: String) throws -> MTLComputePipelineState {
                try dev.makeComputePipelineState(function: try fn(n))
            }
            stepPSO = try pso("stepK"); clearPSO = try pso("clearK"); lumaPSO = try pso("lumaK")
            novPSO = try pso("novK"); flowPSO = try pso("flowCK"); sumPSO = try pso("sumK")
            let rd = MTLRenderPipelineDescriptor()
            rd.vertexFunction = try fn("vs")
            rd.fragmentFunction = try fn("fs")
            rd.colorAttachments[0].pixelFormat = .bgra8Unorm
            renderPSO = try dev.makeRenderPipelineState(descriptor: rd)
        } catch {
            print("Shader error: \(error)")
            return nil
        }

        let aspect = Double(screen.frame.width / screen.frame.height)
        gh = max(64, Int((Double(gw) / aspect).rounded()))
        cw = max(16, gw / 4); ch = max(16, gh / 4)

        func tex(_ fmt: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return dev.makeTexture(descriptor: d)
        }
        guard let fa = tex(.rgba32Float, gw, gh), let fb = tex(.rgba32Float, gw, gh),
              let ma = tex(.rgba32Float, gw, gh), let mb = tex(.rgba32Float, gw, gh),
              let lc = tex(.r32Float, gw, gh), let lp = tex(.r32Float, gw, gh),
              let lcc = tex(.r32Float, cw, ch), let lcp = tex(.r32Float, cw, ch),
              let ca = tex(.rgba32Float, cw, ch), let cb = tex(.rgba32Float, cw, ch),
              let cc = tex(.rgba32Float, cw, ch) else { print("Texture allocation failed"); return nil }
        fieldA = fa; fieldB = fb; motA = ma; motB = mb
        lumaCur = lc; lumaPrev = lp; lumaCCur = lcc; lumaCPrev = lcp
        cmotA = ca; cmotB = cb; cacc = cc
        for _ in 0..<3 {
            guard let b = dev.makeBuffer(length: 16, options: .storageModeShared) else { return nil }
            statBufs.append(b)
        }
    }

    func resetState() {
        needClear = true; lumaInit = false; lastFrameID = -1; motionEnv = 0; framesSinceNew = 0
        activeHits.removeAll()
        frames.clear()
        statLock.lock(); meanSpeed = 0; meanAcc = 0; statLock.unlock()
    }

    // ---- haptics ----
    func updateHaptics(now: Double, speed: Float, acc: Float, clicked: Bool, shake: Float) {
        let s = Settings.shared
        let delta = speed - prevSpeed
        prevSpeed = speed
        if debugMode {
            peakSpeed = max(peakSpeed, speed); peakDelta = max(peakDelta, delta); peakAcc = max(peakAcc, acc)
            if now - lastDebug > 1 {
                print(String(format: "[%@] frames %d   speed peak %.5f   jump peak %.5f   object-accel peak %.4f",
                             appName, frames.framesReceived, peakSpeed, peakDelta, peakAcc))
                lastDebug = now; peakSpeed = 0; peakDelta = 0; peakAcc = 0
            }
        }
        guard s.hapticsOn, s.haptics > 0.02 else { return }
        let sens = Float(s.haptics)
        let k = 1 / (0.2 + sens)                     // higher sensitivity → lower thresholds

        if clicked && s.mouseOn { haptics.fire(5); lastHaptic = now; return }
        if shake > 0.3 * k && now - lastShakeHaptic > 0.15 {   // laptop knocked / shaken
            haptics.fire(6); lastHaptic = now; lastShakeHaptic = now; return
        }
        guard now - lastHaptic > 0.07 else { return }
        let thr = 0.00045 * k                        // sudden gain in average jelly speed
        let accThr = 0.012 * k                       // a window/object starting or stopping
        if delta > thr * 4 || acc > accThr * 4 {
            haptics.fire(sens > 0.7 ? 6 : 5); lastHaptic = now
        } else if delta > thr || acc > accThr {
            haptics.fire(sens > 0.5 ? 5 : 4); lastHaptic = now
        } else if speed > 0.001 * k && now - lastHaptic > Double(max(0.12, 0.45 - speed * 60)) {
            haptics.fire(4); lastHaptic = now        // light ticks while it wobbles
        }
    }

    // ---- typing ----
    func queueKey(code: Int, isRepeat: Bool, now: Double, gain: Float) {
        let pos = keyMap[code] ?? KeyPos(x: 7.5, row: 3, w: 1)
        let row = pos.row
        // the keyboard is a bit narrower than the screen above it
        let kx = 0.5 + (pos.x / 15.0 - 0.5) * 0.9
        // fast typing: each key is a little softer so a burst doesn't saturate the jelly
        let interval = now - lastKeyTime
        lastKeyTime = now
        keyInterval = keyInterval * 0.7 + min(interval, 1.0) * 0.3
        let rateScale = Float(min(max(keyInterval / 0.18, 0.45), 1.0))
        // rows further from the screen sit further below its bottom edge → weaker, wider, later
        let y: Float = 1.03 + 0.045 * row
        let rad: Float = 0.075 + 0.012 * row
        var strength = 10 * Float(Settings.shared.typing) * gain * (1 - 0.07 * row) * rateScale
        if isRepeat { strength *= 0.45 }
        let delay = Double(row) * 0.012               // distance → a little travel delay
        let dur = 0.045 + 0.006 * Double(row)          // a short punch, softer for far rows
        var xs: [Float] = [kx]
        if pos.w >= 4 { xs = [kx - 0.12, kx, kx + 0.12]; strength *= 0.45 }   // space bar
        else if pos.w >= 2 { xs = [kx - 0.025, kx + 0.025]; strength *= 0.65 }
        for x in xs {
            let hit = KeyHit(pos: SIMD2<Float>(x, y), strength: strength, radius: rad, dir: SIMD2<Float>(0, -1))
            activeHits.append(ActiveHit(start: now + delay, dur: dur, hit: hit, applied: false))
        }
        if activeHits.count > 64 { activeHits.removeFirst(activeHits.count - 64) }
    }

    /// Key hits active this frame, with a smooth punch envelope. Every hit lands at least once.
    func currentHits(now: Double) -> [KeyHit] {
        var out: [KeyHit] = []
        for i in activeHits.indices where activeHits[i].start <= now && out.count < maxKeyHits {
            let t = (now - activeHits[i].start) / activeHits[i].dur
            var h = activeHits[i].hit
            h.strength *= t < 1 ? Float(sin(Double.pi * max(t, 0.15))) : 0.7
            out.append(h)
            activeHits[i].applied = true
        }
        activeHits.removeAll { $0.applied && now >= $0.start + $0.dur }
        return out
    }

    // ---- per-frame ----
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let s = Settings.shared
        guard s.enabled else { return }
        guard inflight.wait(timeout: .now()) == .success else { return }
        guard let cmd = queue.makeCommandBuffer(),
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else { inflight.signal(); return }

        // ---- inputs ----
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastTime, 1.0 / 240.0), 0.1))
        lastTime = now
        let m = NSEvent.mouseLocation
        let f = screen.frame
        let mu = SIMD2<Float>(Float((m.x - f.minX) / f.width), Float(1.0 - (m.y - f.minY) / f.height))
        var raw = (mu - lastMouse) / dt
        let rm = simd_length(raw)
        if rm > 8 { raw *= 8 / rm }                   // e.g. cursor jumping between displays
        mvel = mvel + (raw - mvel) * 0.35
        lastMouse = mu
        let down = (NSEvent.pressedMouseButtons & 1) != 0
        let clicked = down && !wasDown
        wasDown = down

        let j = Float(s.jellyness)
        let gain = 0.45 * powf(4.9, j)                 // = 1.0 at the default 0.5

        // typing: real key codes from the event tap; fallback = timer-detected press at keyboard centre
        var codes = keys.drain()
        if !keys.active {
            let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            if sinceKey < lastSinceKey - 0.0005 { fallbackWait = 2 }
            lastSinceKey = sinceKey
            if fallbackWait > 0 {
                fallbackWait -= 1
                if fallbackWait == 0 { codes.append((code: -1, isRepeat: false)) }
            }
        }
        if s.typingOn { for c in codes { queueKey(code: c.code, isRepeat: c.isRepeat, now: now, gain: gain) } }
        else { activeHits.removeAll() }
        let hits = currentHits(now: now)

        var params = Params()
        params.mouse = mu
        params.mvel = mvel
        params.shock = (s.mouseOn && clicked) ? 1 : 0
        params.pressure = down ? 1 : 0
        params.aspect = Float(f.width / f.height)
        params.kHome = 140 * powf(22.0 / 140.0, j)     // stiff … floppy
        params.damp = 6.0 * powf(0.2, j)               // dead … jiggly
        params.maxD = 0.04 + 0.08 * j
        params.fMouse = s.mouseOn ? 14 * Float(s.mouse) * gain : 0
        params.shockGain = s.mouseOn ? 22 * Float(s.mouse) * gain : 0
        params.fLag = s.motionOn ? 2.0 * Float(s.motion) * gain : 0
        params.fInert = s.motionOn ? 12 * Float(s.motion) * gain : 0
        params.fPop = s.motionOn ? 28 * Float(s.motion) * gain : 0

        var uni = SIMD2<Float>(0, 0)
        var shake: Float = 0
        if s.sensorOn {
            let snap = imu.snapshot()
            if snap.live {
                let sg = Float(s.sensor) * gain
                let sign: Float = s.invertTilt ? -1 : 1
                uni += SIMD2<Float>(snap.tilt.x, -snap.tilt.y) * sign * 10 * sg          // tilt: slides downhill
                uni += SIMD2<Float>(-snap.lin.x, snap.lin.y) * sign * 14 * sg            // shake: jelly lags behind
                uni += SIMD2<Float>(snap.gyro.y, -snap.gyro.x) * sign * 0.02 * sg        // roll/pitch rate: slosh
                params.swirl = snap.gyro.z * sign * 0.06 * sg                            // yaw rate: swirl
                shake = simd_length(snap.lin)
            }
        }
        let um = simd_length(uni)
        if um > 28 { uni *= 28 / um }
        params.uni = uni

        let cap = frames.frame
        statLock.lock(); let speed = meanSpeed; let acc = meanAcc; statLock.unlock()
        updateHaptics(now: now, speed: speed, acc: acc, clicked: clicked, shake: shake)

        // decide whether to process screen motion this frame
        var newFrame = false
        if let c = cap, c.id != lastFrameID { newFrame = true; lastFrameID = c.id }
        // ScreenCaptureKit stops sending frames when the screen is static, so after a few
        // quiet frames feed "no change" through the flow so objects register as having STOPPED.
        let synthetic = !newFrame && framesSinceNew > 3 && framesSinceNew < 45
        framesSinceNew = newFrame ? 0 : framesSinceNew + 1
        let process = (newFrame || synthetic) && cap != nil
        motionEnv = process ? 1 : motionEnv * 0.6
        params.motion = motionEnv
        params.kick = process ? 1 : 0

        let idx = frameIndex % statBufs.count
        frameIndex += 1
        let sbuf = statBufs[idx]
        let sp = sbuf.contents().bindMemory(to: UInt32.self, capacity: 4)
        sp[0] = 0; sp[1] = 0
        let cells = Float(gw * gh), ccells = Float(cw * ch)
        let sema = inflight
        cmd.addCompletedHandler { [weak self] _ in
            _ = cap                                     // keep the captured frame alive until the GPU is done
            if let self = self {
                let p = sbuf.contents().bindMemory(to: UInt32.self, capacity: 4)
                let sp = Float(p[0]) / 1000 / cells
                let ac = process ? Float(p[1]) / 1000 / ccells : 0
                self.statLock.lock(); self.meanSpeed = sp; self.meanAcc = ac; self.statLock.unlock()
            }
            sema.signal()
        }

        let tg = MTLSize(width: 16, height: 16, depth: 1)
        func groups(_ t: MTLTexture) -> MTLSize {
            MTLSize(width: (t.width + 15) / 16, height: (t.height + 15) / 16, depth: 1)
        }

        if let ce = cmd.makeComputeCommandEncoder() {
            if needClear {
                ce.setComputePipelineState(clearPSO)
                for t in [fieldA!, fieldB!, lumaCur!, lumaPrev!, motA!, motB!,
                          lumaCCur!, lumaCPrev!, cmotA!, cmotB!, cacc!] {
                    ce.setTexture(t, index: 0)
                    ce.dispatchThreadgroups(groups(t), threadsPerThreadgroup: tg)
                }
                needClear = false
            }
            if process, let c = cap {
                func luma(_ out: MTLTexture, taps: UInt32) {
                    var t = taps
                    ce.setComputePipelineState(lumaPSO)
                    ce.setTexture(c.tex, index: 0)
                    ce.setTexture(out, index: 1)
                    ce.setBytes(&t, length: 4, index: 0)
                    ce.dispatchThreadgroups(groups(out), threadsPerThreadgroup: tg)
                }
                if newFrame {
                    if !lumaInit {                   // seed "previous" so frame 1 isn't a giant change
                        luma(lumaCur, taps: 4); luma(lumaCCur, taps: 8)
                        lumaInit = true
                    }
                    swap(&lumaCur, &lumaPrev); swap(&lumaCCur, &lumaCPrev)
                    luma(lumaCur, taps: 4); luma(lumaCCur, taps: 8)
                }
                let fPrev: MTLTexture = newFrame ? lumaPrev : lumaCur       // synthetic: no change
                let cPrev: MTLTexture = newFrame ? lumaCPrev : lumaCCur
                // fine novelty
                ce.setComputePipelineState(novPSO)
                ce.setTexture(lumaCur, index: 0); ce.setTexture(fPrev, index: 1)
                ce.setTexture(motA, index: 2);    ce.setTexture(motB, index: 3)
                ce.dispatchThreadgroups(groups(motA), threadsPerThreadgroup: tg)
                swap(&motA, &motB)
                // coarse flow + acceleration
                ce.setComputePipelineState(flowPSO)
                ce.setTexture(lumaCCur, index: 0); ce.setTexture(cPrev, index: 1)
                ce.setTexture(cmotA, index: 2);    ce.setTexture(cmotB, index: 3)
                ce.setTexture(cacc, index: 4)
                ce.dispatchThreadgroups(groups(cmotA), threadsPerThreadgroup: tg)
                swap(&cmotA, &cmotB)
            }
            ce.setComputePipelineState(stepPSO)
            ce.setTexture(motA, index: 2)
            ce.setTexture(cmotA, index: 3)
            ce.setTexture(cacc, index: 4)
            var keyArr = [KeyHit](repeating: KeyHit(), count: maxKeyHits)
            for (i, h) in hits.enumerated() { keyArr[i] = h }
            for i in 0..<2 {            // 2 substeps @ 120Hz physics per 60fps frame
                var p = params
                p.keyCount = Int32(hits.count)
                if i == 1 { p.shock = 0 }
                let (src, dst) = (i == 0) ? (fieldA!, fieldB!) : (fieldB!, fieldA!)
                ce.setTexture(src, index: 0)
                ce.setTexture(dst, index: 1)
                ce.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
                keyArr.withUnsafeBytes { ce.setBytes($0.baseAddress!, length: $0.count, index: 1) }
                ce.dispatchThreadgroups(groups(fieldA), threadsPerThreadgroup: tg)
            }
            // stats for haptics: jelly speed, and (on processed frames) object start/stop accel
            ce.setComputePipelineState(sumPSO)
            ce.setBuffer(sbuf, offset: 0, index: 0)
            var mode0: UInt32 = 0
            ce.setTexture(fieldA, index: 0)
            ce.setBytes(&mode0, length: 4, index: 1)
            ce.dispatchThreadgroups(groups(fieldA), threadsPerThreadgroup: tg)
            if process {
                var mode1: UInt32 = 1
                ce.setTexture(cacc, index: 0)
                ce.setBytes(&mode1, length: 4, index: 1)
                ce.dispatchThreadgroups(groups(cacc), threadsPerThreadgroup: tg)
            }
            ce.endEncoding()
        }

        // Until the first real frame arrives, draw fully transparent so the real desktop shows
        // through (never a black screen).
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let re = cmd.makeRenderCommandEncoder(descriptor: rpd) {
            if let cap = cap {
                var tf = topFrac
                re.setRenderPipelineState(renderPSO)
                re.setFragmentTexture(cap.tex, index: 0)
                re.setFragmentTexture(fieldA, index: 1)
                re.setFragmentBytes(&tf, length: 4, index: 0)
                re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            re.endEncoding()
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

// MARK: - Panel UI

/// One row: [☑ title] [——slider——]; either part optional.
final class SettingRow: NSView {
    private let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let label = NSTextField(labelWithString: "")
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let hasCheck: Bool, hasSlider: Bool
    var onToggle: ((Bool) -> Void)?
    var onSlide: ((Double) -> Void)?

    init(title: String, hasCheck: Bool, hasSlider: Bool = true, min: Double = 0, max: Double = 1) {
        self.hasCheck = hasCheck; self.hasSlider = hasSlider
        super.init(frame: NSRect(x: 0, y: 0, width: 312, height: 26))
        let font = NSFont.systemFont(ofSize: 13)
        if hasCheck {
            check.title = title
            check.font = font
            check.frame = NSRect(x: 14, y: 3, width: hasSlider ? 150 : 284, height: 20)
            check.target = self; check.action = #selector(toggled)
            addSubview(check)
        } else {
            label.stringValue = title
            label.font = hasSlider ? .boldSystemFont(ofSize: 13) : font
            label.frame = NSRect(x: 19, y: 4, width: 140, height: 18)
            addSubview(label)
        }
        if hasSlider {
            slider.minValue = min; slider.maxValue = max
            slider.frame = NSRect(x: 168, y: 3, width: 130, height: 20)
            slider.target = self; slider.action = #selector(slid)
            slider.isContinuous = true
            addSubview(slider)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggled() {
        let on = check.state == .on
        slider.isEnabled = on
        onToggle?(on)
    }
    @objc private func slid() { onSlide?(slider.doubleValue) }

    func set(on: Bool, value: Double = 0) {
        if hasCheck { check.state = on ? .on : .off }
        if hasSlider { slider.isEnabled = on || !hasCheck; slider.doubleValue = value }
    }
}

final class LabelRow: NSView {
    let label = NSTextField(labelWithString: "")
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 312, height: 16))
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 18, y: 0, width: 284, height: 16)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class PopPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var view: MTKView!
    var renderer: Renderer!
    var statusItem: NSStatusItem!
    var panel: PopPanel!
    var panelTimer: Timer?
    var clickMonitor: Any?
    let imu = IMUReceiver()
    let keys = KeyInput()
    let haptics = HapticEngine()
    let settings = Settings.shared
    var captureGen = 0
    var captureError: String?

    var enabledRow: SettingRow!
    var invertRow: SettingRow!
    var captureLabel = LabelRow(), typingLabel = LabelRow(), sensorLabel = LabelRow(), hapticLabel = LabelRow()
    var syncs: [() -> Void] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            print("Screen Recording permission needed: System Settings > Privacy & Security > Screen Recording → enable your terminal, then run ./JellyScreen again.")
        }
        imu.start()
        keys.onHotkey = { [weak self] in self?.togglePanel() }
        if !keys.start() {
            print("Typing: no Input Monitoring permission yet — key positions and the ⌃⌥J shortcut need it (System Settings > Privacy & Security > Input Monitoring → enable your terminal, then run again). Using a centre thump meanwhile.")
        }
        // The built-in display / the one with the menu bar.
        guard let screen = NSScreen.screens.first ?? NSScreen.main,
              let r = Renderer(screen: screen, imu: imu, keys: keys, haptics: haptics) else {
            print("Metal setup failed"); NSApp.terminate(nil); return
        }
        renderer = r
        r.frames.onStopped = { [weak self] _ in self?.captureStopped() }

        // Leave the menu-bar strip uncovered so the 🍮 item stays visible and clickable
        // (our overlay sits at screen-saver level, far above the status bar).
        let strip = max(screen.frame.maxY - screen.visibleFrame.maxY, screen.safeAreaInsets.top, 24)
        r.topFrac = Float(strip / screen.frame.height)
        let wf = NSRect(x: screen.frame.minX, y: screen.frame.minY,
                        width: screen.frame.width, height: screen.frame.height - strip)

        window = NSWindow(contentRect: wf, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        // Transparent until real frames arrive, so a missing capture can never black out the screen.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true          // clicks pass straight through
        window.isReleasedWhenClosed = false
        window.sharingType = .none                // extra guard against capturing ourselves
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.setFrame(wf, display: false)

        view = MTKView(frame: NSRect(origin: .zero, size: wf.size), device: r.device)
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = CGColorSpace(name: CGColorSpace.displayP3)   // matches the capture
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 60
        view.delegate = r
        window.contentView = view

        buildStatusItem()
        buildPanel()
        applyEnabled()
        if settings.sensorOn {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.imu.launchHelper() }
        }
        print("\(appName) running. Settings: click 🍮 in the menu bar, or press ⌃⌥J. Quit: Ctrl-C.")
        if !settings.hasShownPanel {
            settings.hasShownPanel = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.showPanel() }
        }
    }

    // ---- status item + panel ----
    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🍮"
        statusItem.button?.toolTip = appName
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
    }

    func buildPanel() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)

        func add(_ v: NSView, h: CGFloat) {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 312).isActive = true
            v.heightAnchor.constraint(equalToConstant: h).isActive = true
            stack.addArrangedSubview(v)
        }
        func separator() {
            let c = NSView()
            let b = NSBox(frame: NSRect(x: 14, y: 4, width: 284, height: 1))
            b.boxType = .separator
            c.addSubview(b)
            add(c, h: 9)
        }

        enabledRow = SettingRow(title: "\(appName) On", hasCheck: true, hasSlider: false)
        enabledRow.onToggle = { [weak self] on in
            self?.settings.enabled = on; self?.settings.save(); self?.applyEnabled()
        }
        syncs.append { [weak self] in self?.enabledRow.set(on: self?.settings.enabled ?? true) }
        add(enabledRow, h: 26)

        let master = SettingRow(title: "Jellyness", hasCheck: false)
        master.onSlide = { [weak self] v in self?.settings.jellyness = v; self?.settings.save() }
        syncs.append { [weak self] in master.set(on: true, value: self?.settings.jellyness ?? 0.5) }
        add(master, h: 26)
        separator()

        func row(_ title: String, max: Double,
                 on: @escaping (Settings) -> Bool, setOn: @escaping (Settings, Bool) -> Void,
                 val: @escaping (Settings) -> Double, setVal: @escaping (Settings, Double) -> Void,
                 afterToggle: ((Bool) -> Void)? = nil) {
            let r = SettingRow(title: title, hasCheck: true, min: 0, max: max)
            r.onToggle = { [weak self] v in
                guard let s = self?.settings else { return }
                setOn(s, v); s.save(); afterToggle?(v)
            }
            r.onSlide = { [weak self] v in
                guard let s = self?.settings else { return }
                setVal(s, v); s.save()
            }
            syncs.append { [weak self] in
                guard let s = self?.settings else { return }
                r.set(on: on(s), value: val(s))
            }
            add(r, h: 26)
        }
        row("Mouse", max: 2, on: { $0.mouseOn }, setOn: { $0.mouseOn = $1 }, val: { $0.mouse }, setVal: { $0.mouse = $1 })
        row("Screen motion", max: 2, on: { $0.motionOn }, setOn: { $0.motionOn = $1 }, val: { $0.motion }, setVal: { $0.motion = $1 })
        row("Typing", max: 2, on: { $0.typingOn }, setOn: { $0.typingOn = $1 }, val: { $0.typing }, setVal: { $0.typing = $1 })
        row("Motion sensor", max: 2, on: { $0.sensorOn }, setOn: { $0.sensorOn = $1 }, val: { $0.sensor }, setVal: { $0.sensor = $1 },
            afterToggle: { [weak self] on in if on { self?.imu.launchHelper() } })
        row("Haptics", max: 1, on: { $0.hapticsOn }, setOn: { $0.hapticsOn = $1 }, val: { $0.haptics }, setVal: { $0.haptics = $1 })

        invertRow = SettingRow(title: "Invert tilt direction", hasCheck: true, hasSlider: false)
        invertRow.onToggle = { [weak self] on in self?.settings.invertTilt = on; self?.settings.save() }
        syncs.append { [weak self] in self?.invertRow.set(on: self?.settings.invertTilt ?? false) }
        add(invertRow, h: 24)
        separator()

        add(captureLabel, h: 16)
        add(typingLabel, h: 16)
        add(sensorLabel, h: 16)
        add(hapticLabel, h: 16)

        let btns = NSView()
        func button(_ title: String, _ x: CGFloat, _ w: CGFloat, _ sel: Selector) {
            let b = NSButton(title: title, target: self, action: sel)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.frame = NSRect(x: x, y: 3, width: w, height: 22)
            btns.addSubview(b)
        }
        button("Reset", 14, 70, #selector(resetDefaults))
        button("Test haptics", 92, 100, #selector(testHaptics))
        button("Connect sensor", 200, 100, #selector(connectSensor))
        add(btns, h: 28)

        let quitRow = NSView()
        let q = NSButton(title: "Quit \(appName)", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        q.bezelStyle = .rounded
        q.controlSize = .small
        q.frame = NSRect(x: 14, y: 3, width: 286, height: 22)
        quitRow.addSubview(q)
        add(quitRow, h: 28)

        let fx = NSVisualEffectView()
        fx.material = .menu
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        fx.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: fx.topAnchor),
            stack.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
        ])
        stack.layoutSubtreeIfNeeded()
        let size = stack.fittingSize

        panel = PopPanel(contentRect: NSRect(origin: .zero, size: NSSize(width: 312, height: size.height)),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)   // above the overlay
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = fx
        syncUI()
    }

    func refreshStatus() {
        if !settings.enabled {
            captureLabel.label.stringValue = "Capture: off"
        } else if let e = captureError {
            captureLabel.label.stringValue = "Capture: \(e)"
        } else if renderer.frames.framesReceived > 0 {
            captureLabel.label.stringValue = "Capture: live"
        } else {
            captureLabel.label.stringValue = "Capture: waiting for frames (Screen Recording?)"
        }
        typingLabel.label.stringValue = keys.active
            ? "Typing: key positions on · ⌃⌥J toggles this panel"
            : "Typing: centre thump (grant Input Monitoring for key positions)"
        sensorLabel.label.stringValue = imu.statusText
        hapticLabel.label.stringValue = haptics.status
    }

    func syncUI() {
        for s in syncs { s() }
        refreshStatus()
    }

    @objc func togglePanel() {
        if panel.isVisible { hidePanel() } else { showPanel() }
    }

    func showPanel() {
        if !keys.active { keys.start() }
        syncUI()
        let size = panel.frame.size
        var origin: NSPoint
        if let bw = statusItem.button?.window, let screen = bw.screen ?? NSScreen.screens.first, bw.frame.width > 0 {
            var x = bw.frame.midX - size.width / 2
            x = min(max(x, screen.frame.minX + 6), screen.frame.maxX - size.width - 6)
            origin = NSPoint(x: x, y: bw.frame.minY - size.height - 4)
        } else {
            // icon hidden (e.g. behind the notch): top-right corner below the menu bar
            let sf = (NSScreen.screens.first ?? NSScreen.main!).visibleFrame
            origin = NSPoint(x: sf.maxX - size.width - 10, y: sf.maxY - size.height - 6)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        panelTimer?.invalidate()
        panelTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self = self else { return }
                let p = NSEvent.mouseLocation
                if self.panel.frame.contains(p) { return }
                if let bf = self.statusItem.button?.window?.frame, bf.contains(p) { return }
                self.hidePanel()
            }
        }
    }

    func hidePanel() {
        panel.orderOut(nil)
        panelTimer?.invalidate(); panelTimer = nil
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    // ---- actions ----
    @objc func testHaptics() { haptics.test() }
    @objc func connectSensor() {
        settings.sensorOn = true; settings.save(); syncUI()
        imu.launchHelper()
    }
    @objc func resetDefaults() {
        let wasEnabled = settings.enabled
        settings.reset()
        if settings.enabled != wasEnabled { applyEnabled() }
        syncUI()
    }

    func applyEnabled() {
        captureGen += 1
        let gen = captureGen
        captureError = nil
        if settings.enabled {
            renderer.resetState()
            window.orderFrontRegardless()     // transparent until frames arrive
            view.isPaused = false
            let screen = renderer.screen
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let scale = screen.backingScaleFactor
            let pw = Int((screen.frame.width * scale).rounded()), ph = Int((screen.frame.height * scale).rounded())
            let own = [CGWindowID(window.windowNumber), CGWindowID(panel.windowNumber)]
            let frames = renderer.frames
            let pid = getpid()
            Task {
                do {
                    try await frames.start(pid: pid, displayID: displayID, pixelW: pw, pixelH: ph, ownWindows: own)
                    await MainActor.run {
                        if gen != self.captureGen || !self.settings.enabled { Task { await frames.stop() } }
                    }
                } catch {
                    await MainActor.run {
                        guard gen == self.captureGen else { return }
                        self.captureError = error.localizedDescription
                        print("Capture failed: \(error.localizedDescription)\nGrant Screen Recording permission to your terminal (System Settings > Privacy & Security > Screen Recording) and relaunch.")
                        self.window.orderOut(nil)
                        self.view.isPaused = true
                    }
                }
            }
        } else {
            view.isPaused = true
            window.orderOut(nil)
            let frames = renderer.frames
            Task { await frames.stop() }
        }
    }

    /// The system stopped the stream (display sleep, permission change…): retry shortly.
    func captureStopped() {
        guard settings.enabled else { return }
        let gen = captureGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self, self.settings.enabled, gen == self.captureGen,
                  !self.renderer.frames.isRunning else { return }
            self.applyEnabled()
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        imu.stop()
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--imu-helper"), args.count >= i + 3,
   let pid = Int32(args[i + 1]), let uid = UInt32(args[i + 2]) {
    runIMUHelper(mainPid: pid, uid: uid)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
