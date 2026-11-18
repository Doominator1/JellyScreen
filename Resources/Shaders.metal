// Shaders.metal — all of JellyScreen's GPU code. Compiled at launch from the app bundle.
//
// Conventions (see DESIGN.md):
//   • uv: (0,0) = top-left of the display, (1,1) = bottom-right. y grows DOWN.
//   • Jelly field texel: xy = displacement (uv), zw = velocity (uv/s).
//   • Every output pixel shows the screen at (uv − displacement).
//   • Struct layouts must match Sources/Engine/GPUTypes.swift exactly (checked at launch).
//
// Pipeline per display frame:
//   screen-motion analysis (only when a new frame arrived, or while things settle):
//     lumaK → flowK (two scales) → mergeK → motionK → spreadK      (motion)
//     colorK → popK → popSpreadK                                   (new content popping in)
//   physics: stepK × N substeps (120 Hz), then prepK (per-cell render data)
//   stats:   sumK / maxK (haptics, idle detection)
//   display: vs + fs
// Frames where nothing changed are skipped entirely on the CPU side.

#include <metal_stdlib>
using namespace metal;

struct SimParams {
    float2 mouse;          // uv
    float2 mouseVel;       // uv/s
    float2 uniformForce;   // tilt / shake, applied everywhere
    float  aspect;         // width / height
    float  kHome;          // pull back to rest
    float  damp;
    float  maxD;           // displacement clamp (uv)
    float  mouseDrag;
    float  press;          // trackpad press dent strength (0 when not pressed)
    float  swirl;          // gyro yaw rate
    float  inertGain;      // screen motion: acceleration → inertia (lurch on start, fling on stop)
    float  carryGain;      // screen motion: moving things drag the jelly with them
    float  pad0;
    float  dt;             // physics substep (s)
    int    impulseCount;
};

// A short push. force = gaussian(radius) · strength · (radial · outwardDir + dir)
struct Impulse {
    float2 pos;            // uv (may lie off-screen, e.g. a key below the display)
    float2 dir;
    float  strength;
    float  radius;         // in height units
    float  radial;         // +1 pushes outward, −1 sucks inward
    float  pad;
};

struct MotionParams {
    float dt;              // seconds since the previous analysed frame
    float habitRate;       // 1/s — how fast constant activity is tuned out
    int   synthetic;       // 1 = no new image: the screen held still
    float pad;
};

struct CompositeParams {
    float2 cursorPos;      // uv of the cursor image's top-left
    float2 cursorSize;     // uv
    float  shine;          // specular highlight intensity
    float  fringe;         // colour dispersion
    int    cursorOn;
    float  lensRadius;     // the soft lens that always sits under the cursor (height units)
    float2 mouse;          // uv
    float  lensStrength;   // 0 = off
    float  popStrength;    // pop-in bulge around newly appeared content (0 = off)
    float2 uvOrigin;       // the part of the display this drawable covers:
    float2 uvScale;        //   the full overlay is (0,0)+(1,1); the lens window a small square
};

constant float GRID_K       = 5000.0;   // neighbour coupling (wave speed). Stable below ~6000 at 120 Hz.
constant float VISCOSITY    = 4.0;      // internal friction: neighbours move together, like one body.
                                        // Explicit-step stability (with GRID_K at 120 Hz) needs < ~9.
constant float MOUSE_RADIUS = 0.10;
constant float PRESS_RADIUS = 0.07;

// Manual bilinear filtering: float32 textures are only ever read, never hardware-filtered,
// so this works on every GPU.
static float4 bilerp(texture2d<float, access::read> t, float2 uv) {
    float2 sz = float2(t.get_width(), t.get_height());
    float2 p  = uv * sz - 0.5;
    float2 f  = fract(p);
    int2   i0 = int2(floor(p));
    int2   mx = int2(sz) - 1;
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

// MARK: - Screen-motion analysis

// Box-average the live screen into a small luminance image.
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
            acc += dot(scr.sample(s, uv, level(0)).rgb, float3(0.299, 0.587, 0.114));
        }
    }
    out.write(float4(acc / float(taps * taps), 0, 0, 1), gid);
}

// Lucas-Kanade flow over a 5×5 window, plus a test of whether that flow actually EXPLAINS the
// change. Change the flow explains is motion (a window being dragged, a page scrolling); change
// it can't explain is fresh content (a window opening, a scene cut, text appearing).
// out: xy = flow (cells/frame, trusted part only), z = texture confidence, w = unexplained change
kernel void flowK(texture2d<float, access::read>  cur  [[texture(0)]],
                  texture2d<float, access::read>  prev [[texture(1)]],
                  texture2d<float, access::write> out  [[texture(2)]],
                  uint2 gid [[thread_position_in_grid]]) {
    int w = int(cur.get_width()), h = int(cur.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    if (int(gid.x) < 3 || int(gid.y) < 3 || int(gid.x) > w - 4 || int(gid.y) > h - 4) {
        out.write(float4(0), gid);
        return;
    }
    float sxx = 0, sxy = 0, syy = 0, sxt = 0, syt = 0, stt = 0, sat = 0;
    for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
            uint2 q = uint2(int2(gid) + int2(dx, dy));
            float ix = 0.5 * (cur.read(q + uint2(1, 0)).x - cur.read(q - uint2(1, 0)).x);
            float iy = 0.5 * (cur.read(q + uint2(0, 1)).x - cur.read(q - uint2(0, 1)).x);
            float it = cur.read(q).x - prev.read(q).x;
            sxx += ix * ix; sxy += ix * iy; syy += iy * iy;
            sxt += ix * it; syt += iy * it; stt += it * it;
            sat += fabs(it);
        }
    }
    float meanChange = sat / 25.0;
    float lam = 0.002;
    float a = sxx + lam, d = syy + lam;
    float det = a * d - sxy * sxy;
    float2 b = float2(-sxt, -syt);
    float2 f = float2(d * b.x - sxy * b.y, -sxy * b.x + a * b.y) / det;
    float fm = length(f);
    if (fm > 2.0) f *= 2.0 / fm;

    // squared residual of the brightness-constancy equation under flow f (closed form)
    float res2 = f.x * f.x * sxx + 2.0 * f.x * f.y * sxy + f.y * f.y * syy
               + 2.0 * f.x * sxt + 2.0 * f.y * syt + stt;
    float explained = saturate(1.0 - sqrt(max(res2, 0.0) / (stt + 1e-6)));
    float conf   = saturate((sxx + syy) * 12.0);             // texture to track
    float active = saturate((meanChange - 0.002) * 80.0);    // something changed
    float trust  = conf * active * smoothstep(0.1, 0.45, explained);
    float novel  = meanChange * (1.0 - explained * conf) * active;
    out.write(float4(f * trust, conf, novel), gid);
}

// Combine the fine and coarse flow levels: the coarse level catches fast moves the fine level
// can't follow.
kernel void mergeK(texture2d<float, access::read>  fine   [[texture(0)]],
                   texture2d<float, access::read>  coarse [[texture(1)]],
                   texture2d<float, access::write> out    [[texture(2)]],
                   uint2 gid [[thread_position_in_grid]]) {
    uint w = fine.get_width(), h = fine.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float4 f1 = fine.read(gid);
    float4 f2 = bilerp(coarse, uv);
    float2 ratio = float2(w, h) / float2(coarse.get_width(), coarse.get_height());
    float2 c = f2.xy * ratio;                                  // coarse cells → fine cells
    float wc = saturate((length(c) - 0.7) / 0.6) * step(0.15, f2.z);
    out.write(float4(mix(f1.xy, c, wc), 0, max(f1.w, f2.w)), gid);
}

// Per-cell motion state. state: xy = velocity (uv/s), zw = acceleration (uv/s²).
// habit: x = fresh-content level (held, decaying), y = change baseline, z = long-term busyness.
kernel void motionK(texture2d<float, access::read>  flow     [[texture(0)]],
                    texture2d<float, access::read>  stateIn  [[texture(1)]],
                    texture2d<float, access::write> stateOut [[texture(2)]],
                    texture2d<float, access::read>  habitIn  [[texture(3)]],
                    texture2d<float, access::write> habitOut [[texture(4)]],
                    constant MotionParams& mp [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    uint w = flow.get_width(), h = flow.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float4 f = mp.synthetic != 0 ? float4(0) : flow.read(gid);
    float2 vRaw = f.xy / float2(w, h) / mp.dt;                 // cells/frame → uv/s
    float vm = length(vRaw);
    if (vm > 4.0) vRaw *= 4.0 / vm;

    float4 s = stateIn.read(gid), hb = habitIn.read(gid);
    float2 v = mix(s.xy, vRaw, 0.55);
    float2 a = mix(s.zw, (v - s.xy) / mp.dt, 0.6);
    float am = length(a);
    if (am > 40.0) a *= 40.0 / am;
    if (length(v) < 0.004) v = float2(0);
    if (am < 0.05) a = float2(0);

    float k = 1.0 - exp(-mp.dt * mp.habitRate);
    float busy = mix(hb.z, length(a), k * 0.5);                // always-moving regions (video)
    float base = mix(hb.y, f.w, k);                            // always-changing regions
    float fresh = max(0.0, f.w - base * 1.5 - 0.003);
    float held = max(fresh, hb.x * exp(-mp.dt / 0.18));
    stateOut.write(float4(v, a), gid);
    habitOut.write(float4(held, base, busy, 0), gid);
}

// Wide gaussian spread → smooth, body-sized forces instead of fine ripples. Busy regions are
// gated down so video and animations don't keep the jelly sloshing.
// forces: xy = acceleration, zw = velocity.
kernel void spreadK(texture2d<float, access::read>  state  [[texture(0)]],
                    texture2d<float, access::read>  habit  [[texture(1)]],
                    texture2d<float, access::write> forces [[texture(2)]],
                    texture2d<float, access::write> fresh  [[texture(3)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = int(state.get_width()), h = int(state.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float4 acc = float4(0);
    float wsum = 0, fsum = 0, fw = 0;
    for (int dy = -4; dy <= 4; dy++) {
        for (int dx = -4; dx <= 4; dx++) {
            uint2 q = uint2(clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1)));
            float wt = exp(-float(dx * dx + dy * dy) / (2.0 * 2.2 * 2.2));
            float4 s = state.read(q), hb = habit.read(q);
            float gate = 1.0 / (1.0 + pow(hb.z * 0.15, 2.0));
            acc += float4(s.zw, s.xy) * gate * wt;
            wsum += wt;
            if (abs(dx) <= 1 && abs(dy) <= 1) {          // fresh content stays local: a letter, not a region
                float fwt = (dx == 0 && dy == 0) ? 2.0 : 1.0;
                // only genuinely new, isolated content — busy regions (video) are already habituated
                fsum += hb.x * gate * fwt;
                fw += fwt;
            }
        }
    }
    forces.write(acc / wsum, gid);
    fresh.write(float4(fsum / fw, 0, 0, 0), gid);
}

// MARK: - New content popping in
//
// A separate fine map (≈4 pt cells, full colour) of where something APPEARED — as opposed to
// moved. A cell whose colour changes, where the motion analysis sees no movement, gets a burst of
// "pop" energy with two envelopes (fast and slow); their difference rises instantly, dips slightly
// negative and settles, which the display turns into a bulge-out / slight-overshoot / settle around
// the new content. Cells that keep changing (a blinking caret, video) raise their baseline and stop
// popping.

// Average colour per pop cell.
kernel void colorK(texture2d<float, access::sample> scr [[texture(0)]],
                   texture2d<float, access::write>  out [[texture(1)]],
                   uint2 gid [[thread_position_in_grid]]) {
    uint w = out.get_width(), h = out.get_height();
    if (gid.x >= w || gid.y >= h) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 cell = 1.0 / float2(w, h);
    float2 uv0 = float2(gid) * cell;
    float3 acc = float3(0);
    for (uint i = 0; i < 3; i++)
        for (uint j = 0; j < 3; j++)
            acc += scr.sample(s, uv0 + (float2(i, j) + 0.5) / 3.0 * cell, level(0)).rgb;
    out.write(float4(acc / 9.0, 1), gid);
}

// state: x = fast envelope, y = slow envelope, z = change baseline, w = busyness (how often this cell
// changed over the last ~second: spinners, progress bars and video are busy and stop popping).
kernel void popK(texture2d<float, access::read>  cur      [[texture(0)]],
                 texture2d<float, access::read>  prev     [[texture(1)]],
                 texture2d<float, access::read>  stateIn  [[texture(2)]],
                 texture2d<float, access::write> stateOut [[texture(3)]],
                 texture2d<float, access::read>  forces   [[texture(4)]],   // motion grid: zw = velocity
                 texture2d<float, access::read>  flowNow  [[texture(5)]],   // motion grid: xy = this frame's flow
                 constant MotionParams& mp [[buffer(0)]],
                 uint2 gid [[thread_position_in_grid]]) {
    uint w = cur.get_width(), h = cur.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float4 s = stateIn.read(gid);
    float change = 0.0;
    if (mp.synthetic == 0) {
        float3 dc = fabs(cur.read(gid).rgb - prev.read(gid).rgb);
        change = max(dc.r, max(dc.g, dc.b));
    }
    float novel = max(0.0, change - s.z * 1.5 - 0.006);
    float k = 1.0 - exp(-mp.dt * mp.habitRate * 2.0);
    float base = mp.synthetic != 0 ? s.z : s.z + (change - s.z) * k;

    // motion explains it? (smoothed motion, plus this very frame's flow) → no pop
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float2 fsz = float2(flowNow.get_width(), flowNow.get_height());
    float speed = max(length(bilerp(forces, uv).zw), length(bilerp(flowNow, uv).xy / fsz) / mp.dt);
    float stillness = 1.0 / (1.0 + pow(speed / 0.04, 2.0));
    float kb = 1.0 - exp(-mp.dt / 1.0);
    float busy = mix(s.w, change > 0.01 ? 1.0 : 0.0, kb);
    float kick = saturate(novel * 6.0) * stillness / (1.0 + busy * busy * 40.0);

    float e1 = max(s.x * exp(-mp.dt / 0.10), kick);
    float e2 = max(s.y * exp(-mp.dt / 0.28), kick);
    stateOut.write(float4(e1, e2, base, busy), gid);
}

// Pop energy → a smooth displacement field: minus the gradient of the gaussian-blurred energy
// (derivative-of-gaussian), so content right around a new appearance bulges out from it.
// out: xy = displacement per unit strength.
kernel void popSpreadK(texture2d<float, access::read>  state [[texture(0)]],
                       texture2d<float, access::write> out   [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(state.get_width()), h = int(state.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    const float sigma = 1.3;
    float2 g = float2(0);
    float wsum = 0;
    for (int dy = -3; dy <= 3; dy++) {
        for (int dx = -3; dx <= 3; dx++) {
            uint2 q = uint2(clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1)));
            float wt = exp(-float(dx * dx + dy * dy) / (2.0 * sigma * sigma));
            float4 s = state.read(q);
            float energy = 1.6 * s.x - 0.6 * s.y;      // pop, slight overshoot, settle
            g += energy * wt * float2(dx, dy);
            wsum += wt;
        }
    }
    out.write(float4(-g / (wsum * sigma * sigma), 0, 0), gid);
}

// MARK: - Physics

kernel void stepK(texture2d<float, access::read>  src    [[texture(0)]],
                  texture2d<float, access::write> dst    [[texture(1)]],
                  texture2d<float, access::read>  forces [[texture(2)]],
                  constant SimParams& p [[buffer(0)]],
                  constant Impulse* imps [[buffer(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width(), h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;
    if (gid.x == 0 || gid.y == 0 || gid.x == w - 1 || gid.y == h - 1) {
        dst.write(float4(0), gid);   // edges pinned to the screen frame
        return;
    }
    float4 c = src.read(gid);
    float2 d = c.xy, v = c.zw;
    float4 nsum = src.read(gid + uint2(1, 0)) + src.read(gid - uint2(1, 0))
                + src.read(gid + uint2(0, 1)) + src.read(gid - uint2(0, 1));
    float2 lap  = nsum.xy - 4.0 * d;
    float2 vlap = nsum.zw - 4.0 * v;

    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float2 asp = float2(p.aspect, 1.0);
    float2 force = GRID_K * lap + VISCOSITY * vlap - p.kHome * d - p.damp * v;

    // mouse: drags the jelly along; a trackpad press dents it toward the finger
    float2 dm = uv - p.mouse;
    float2 q = dm * asp;
    float r2 = dot(q, q);
    force += p.mouseVel * exp(-r2 / (2.0 * MOUSE_RADIUS * MOUSE_RADIUS)) * p.mouseDrag;
    force += -dm / PRESS_RADIUS * exp(-r2 / (2.0 * PRESS_RADIUS * PRESS_RADIUS)) * p.press;

    // motion sensor
    force += p.uniformForce;
    float2 qc = (uv - 0.5) * asp;
    force += float2(-qc.y, qc.x) * p.swirl;

    // impulses: clicks, key presses, the switch-on wobble
    for (int i = 0; i < p.impulseCount; i++) {
        float2 qi = (uv - imps[i].pos) * asp;
        float rr = imps[i].radius;
        float g = exp(-dot(qi, qi) / (2.0 * rr * rr));
        float2 outward = normalize(qi + float2(1e-6));
        force += g * imps[i].strength * (outward * imps[i].radial + imps[i].dir);
    }

    // screen motion, driven only by measured movement: moving things drag the jelly along with
    // them (like a finger through jelly); a sudden start lurches it back, a sudden stop flings it
    // on past the stopping point, and the springs then wobble it home
    float4 m = bilerp(forces, uv);
    force += m.zw * p.carryGain - m.xy * p.inertGain;

    v += force * p.dt;
    d += v * p.dt;
    // soft limit: big hits squash progressively instead of hitting a wall (which creased the jelly)
    float dl = length(d);
    if (dl > 0.5 * p.maxD) {
        float soft = 0.5 * p.maxD + 0.5 * p.maxD * tanh((dl - 0.5 * p.maxD) / (0.5 * p.maxD));
        d *= soft / dl;
        v *= mix(1.0, 0.92, saturate((dl - soft) / p.maxD));
    }
    dst.write(float4(d, v), gid);
}

// Per-cell render data, so the display shader does ONE filtered lookup per pixel instead of five
// manual bilinear reads: xy = displacement, z = divergence over a 2.5-cell footprint.
kernel void prepK(texture2d<float, access::read>  fld [[texture(0)]],
                  texture2d<float, access::write> out [[texture(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    uint w = fld.get_width(), h = fld.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float2 px = 2.5 / float2(w, h);
    float2 dxp = bilerp(fld, uv + float2(px.x, 0)).xy, dxm = bilerp(fld, uv - float2(px.x, 0)).xy;
    float2 dyp = bilerp(fld, uv + float2(0, px.y)).xy, dym = bilerp(fld, uv - float2(0, px.y)).xy;
    float div = (dxp.x - dxm.x) + (dyp.y - dym.y);
    out.write(float4(fld.read(gid).xy, div, 0), gid);
}

// Max magnitude over a texture into acc[sel.x], ×1e6 — lets the CPU tell when things are at rest.
// sel.y: 0 = |xy|, 1 = |zw|, 2 = max(|xy|, |zw|).
kernel void maxK(texture2d<float, access::read> t [[texture(0)]],
                 device atomic_uint* acc [[buffer(0)]],
                 constant uint2& sel [[buffer(1)]],
                 uint2 gid [[thread_position_in_grid]],
                 uint lane [[thread_index_in_simdgroup]]) {
    float e = 0.0;
    if (gid.x < t.get_width() && gid.y < t.get_height()) {
        float4 v = t.read(gid);
        e = sel.y == 0 ? length(v.xy) : sel.y == 1 ? length(v.zw) : max(length(v.xy), length(v.zw));
    }
    float m = simd_max(e);
    if (lane == 0) atomic_fetch_max_explicit(&acc[sel.x], uint(min(m * 1e6, 4e9)), memory_order_relaxed);
}

// Sum of |xy| (sel.y = 0) or |zw| (sel.y = 1) over a texture into acc[sel.x], fixed point ×1000.
// Every thread reaches simd_sum.
kernel void sumK(texture2d<float, access::read> t [[texture(0)]],
                 device atomic_uint* acc [[buffer(0)]],
                 constant uint2& sel [[buffer(1)]],
                 uint2 gid [[thread_position_in_grid]],
                 uint lane [[thread_index_in_simdgroup]]) {
    float e = 0.0;
    if (gid.x < t.get_width() && gid.y < t.get_height()) {
        float4 v = t.read(gid);
        e = sel.y == 0 ? length(v.xy) : length(v.zw);
    }
    float s = simd_sum(e);
    if (lane == 0) atomic_fetch_add_explicit(&acc[sel.x], uint(s * 1000.0), memory_order_relaxed);
}

// MARK: - Display

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut vs(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv  = float2(p.x, 1.0 - p.y);
    return o;
}

fragment float4 fs(VOut in [[stage_in]],
                   texture2d<float, access::sample> scr    [[texture(0)]],
                   texture2d<float, access::sample> rfield [[texture(1)]],   // prepK: xy = displacement, z = divergence
                   texture2d<float, access::sample> cursor [[texture(2)]],
                   texture2d<float, access::sample> pop    [[texture(3)]],   // popSpreadK: xy = displacement
                   constant CompositeParams& cp [[buffer(0)]]) {
    constexpr sampler ss(filter::linear, address::clamp_to_edge);
    float2 uv = cp.uvOrigin + in.uv * cp.uvScale;

    // a soft lens always rides under the cursor: content gently magnifies toward its centre
    if (cp.lensStrength > 0.0) {
        float aspect = float(scr.get_width()) / float(scr.get_height());
        float2 q = (uv - cp.mouse) * float2(aspect, 1.0);
        float r = length(q) / cp.lensRadius;
        if (r < 1.0) {
            float k = cp.lensStrength * (1.0 - r * r) * (1.0 - r * r);
            uv = cp.mouse + (uv - cp.mouse) * (1.0 - k);
        }
    }

    float4 rf = rfield.sample(ss, uv);
    float2 d = rf.xy;
    float div = rf.z;                                  // > 0 stretched (thin), < 0 squashed (thick)

    // new content bulges out of its surroundings for a moment
    if (cp.popStrength > 0.0) {
        float2 pd = pop.sample(ss, uv).xy * cp.popStrength;
        float pl = length(pd);
        if (pl > 0.006) pd *= 0.006 / pl;
        d += pd;
    }

    // resting jelly (most pixels, most of the time): it's just the screen
    if (length(d) < 1e-6 && fabs(div) < 1e-6 && cp.cursorOn == 0) {
        return float4(scr.sample(ss, uv).rgb, 1.0);
    }

    // refraction through the jelly, with dispersion that grows with the offset
    float ca = cp.fringe;
    float3 col;
    col.r = scr.sample(ss, uv - d * (1.0 + ca)).r;
    col.g = scr.sample(ss, uv - d).g;
    col.b = scr.sample(ss, uv - d * (1.0 - ca)).b;

    // the cursor lives inside the jelly too (optional)
    if (cp.cursorOn != 0) {
        float2 cuv = (uv - d - cp.cursorPos) / cp.cursorSize;
        if (all(cuv >= 0.0) && all(cuv <= 1.0)) {
            float4 k = cursor.sample(ss, cuv);         // premultiplied
            col = col * (1.0 - k.a) + k.rgb;
        }
    }

    // thickness shading: squashed regions darken a touch, stretched regions brighten
    col *= 1.0 + 0.18 * tanh(div * 2.0);

    // the refraction offset is proportional to the surface slope, so it doubles as the normal;
    // resting (flat) jelly has no highlight at all
    float3 n = normalize(float3(-d * 14.0, 1.0));
    float3 L = normalize(float3(-0.45, -0.6, 0.66));
    float spec = pow(saturate(dot(reflect(-L, n), float3(0, 0, 1))), 48.0);
    col += spec * cp.shine;

    return float4(saturate(col), 1.0);
}
