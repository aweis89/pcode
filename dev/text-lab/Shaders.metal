// Text Lab shaders, compiled at launch by Renderer.swift.
//
// Colours are blended in display (sRGB-encoded) space, like CoreGraphics text, so a settled
// glyph looks the same here as in the app. Every scene pass writes two targets: the picture,
// and an "emissive" picture that only the bloom pass reads. That lets a glyph glow while it
// is hot without the rest of the page glowing with it.
#include <metal_stdlib>
using namespace metal;

// Keep in step with `Uniforms` in Renderer.swift.
struct Uniforms {
    float4 view;     // width px, height px, time, backing scale
    float4 reveal;   // kind, duration, travel px, blur px
    float4 look;     // heat, glow, aurora, wave px
    float4 mouse;    // x px, y px, repel, lens
    float4 accent;
    float4 accent2;
    float4 bg;
    float4 text;
    float4 screen;   // scanlines, curvature, chroma, grain
    float4 screen2;  // vignette, bloom, is light, backdrop
    float4 misc;     // spotlight, atlas size, scroll px, cooling rate
    float4 ripple[4]; // x px, y px, age, strength
};

struct Glyph {
    float4 rect;   // x, y, w, h in px
    float4 cell;   // x, y, w, h in atlas texels
    float4 color;
    float4 anim;   // age, seed, exit age (< 0 while alive), unused
};

struct Shape {
    float4 rect;   // centre x, centre y, w, h in px
    float4 color;
    float4 par;    // corner radius, softness px, rotation, emissive
    float4 par2;   // ring thickness (0 = filled)
};

struct SceneOut {
    float4 color [[color(0)]];
    float4 emissive [[color(1)]];
};

// Reveal kinds, in the order of `Reveal` in Styles.swift.
enum { kInstant, kFade, kRise, kFocus, kInk, kDecode, kDrop, kDust, kBurn, kPhosphor, kGlitch, kFlap };

// MARK: Noise

static float hash1(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

static float2 hash2(float2 p) { return float2(hash1(p), hash1(p + 71.7)); }

static float noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    return mix(mix(hash1(i), hash1(i + float2(1, 0)), f.x),
               mix(hash1(i + float2(0, 1)), hash1(i + float2(1, 1)), f.x), f.y);
}

static float fbm(float2 p) {
    float v = 0, a = 0.5;
    for (int i = 0; i < 4; i++) { v += a * noise(p); p = p * 2.03 + 17.1; a *= 0.5; }
    return v;
}

static float4 premul(float3 rgb, float a) { return float4(rgb * a, a); }

// MARK: Glyphs

struct GlyphVary {
    float4 position [[position]];
    float2 q;                    // position inside the cell, texels (may fall outside)
    float2 home;                 // resting page position, px
    float4 cell [[flat]];
    float4 color [[flat]];
    float p [[flat]];            // reveal progress 0...1
    float age [[flat]];
    float seed [[flat]];
    float shade [[flat]];
};

/// Overshooting settle: 0 at t = 0, rings a little past 1, ends on 1.
static float springOut(float t) { return 1 - exp(-6 * t) * cos(11 * t) * (1 - t); }

static float2 disturbance(float2 c, constant Uniforms& u) {
    float s = u.view.w;
    float2 off = 0;
    if (u.mouse.z > 0) {
        float2 d = c - u.mouse.xy;
        float r = length(d) + 1e-3;
        off += d / r * u.mouse.z * 34 * s * exp(-r * r / (6400 * s * s));
    }
    for (int i = 0; i < 4; i++) {
        float4 w = u.ripple[i];
        if (w.w <= 0) continue;
        float2 d = c - w.xy;
        float r = length(d) + 1e-3;
        float x = (r - w.z * 760 * s) / (46 * s);
        off += d / r * exp(-x * x) * exp(-w.z * 2.4) * w.w * 24 * s;
    }
    return off;
}

vertex GlyphVary glyphVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                             const device Glyph* glyphs [[buffer(0)]],
                             constant Uniforms& u [[buffer(1)]]) {
    Glyph g = glyphs[iid];
    int kind = int(u.reveal.x);
    float s = u.view.w;
    float t = saturate(g.anim.x / max(u.reveal.y, 1e-3));
    if (g.anim.z >= 0) t = 1 - saturate(g.anim.z / max(u.reveal.y * 0.7, 1e-3));
    if (kind == kInstant && g.anim.z < 0) t = 1;
    float ease = 1 - pow(1 - t, 3);

    // Room for blur, scatter and slices to spill past the glyph's own box.
    float pad = t < 1 ? ceil(max(u.reveal.w * 2, 3 * s)) + (kind == kDust || kind == kGlitch ? 14 * s : 0) : 1;
    float2 corner = float2(vid & 1, vid >> 1);
    float2 size = g.rect.zw + 2 * pad;
    float2 local = (corner - 0.5) * size;
    float2 center = g.rect.xy + g.rect.zw * 0.5;

    float2 offset = 0;
    float scale = 1, angle = 0, shade = 1;
    float travel = u.reveal.z;
    if (kind == kRise) {
        offset.y = travel * (1 - ease);
    } else if (kind == kFocus) {
        scale = 1 + 0.12 * (1 - ease);
        offset.y = travel * (1 - ease);
    } else if (kind == kDrop) {
        float b = springOut(t);
        offset.y = -travel * 4 * (1 - b);
        angle = (g.anim.y - 0.5) * 2.4 * (1 - b);
    } else if (kind == kDust) {
        offset = (hash2(float2(g.anim.y * 91, 3)) - 0.5) * travel * 3 * (1 - ease) * float2(1, 1.6);
    } else if (kind == kFlap) {
        float b = springOut(t);
        local.y *= max(0.02, b);
        shade = mix(0.35, 1, saturate(b));
    } else if (kind == kBurn) {
        offset.y = travel * (1 - ease);
    }

    float wave = u.look.w;
    if (wave > 0) {
        float ph = u.view.z * 1.8 + (center.x + center.y * 0.6) / (70 * s);
        offset += float2(cos(ph * 0.8) * 0.35, sin(ph)) * wave;
    }
    offset += disturbance(center, u);
    if (u.mouse.w > 0) {
        float2 d = center - u.mouse.xy;
        float k = exp(-dot(d, d) / (5200 * s * s)) * u.mouse.w;
        scale *= 1 + 0.7 * k;
        offset += d * 0.42 * k;
    }

    float ca = cos(angle), sa = sin(angle);
    float2 rotated = float2(ca * local.x - sa * local.y, sa * local.x + ca * local.y) * scale;
    float2 pos = center + offset + rotated;

    GlyphVary out;
    out.position = float4(pos / u.view.xy * float2(2, -2) + float2(-1, 1), 0, 1);
    out.q = corner * size - pad;
    out.home = center + local + float2(0, u.misc.z);
    out.cell = g.cell;
    out.color = g.color;
    out.p = t;
    out.age = g.anim.x;
    out.seed = g.anim.y;
    out.shade = shade;
    return out;
}

static float coverage(texture2d<float> atlas, float2 q, float4 cell, float atlasSize) {
    if (any(q < 0) || any(q > cell.zw)) return 0;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return atlas.sample(s, (cell.xy + q) / atlasSize).r;
}

/// Golden-spiral disc blur, `r` in texels.
static float blurred(texture2d<float> atlas, float2 q, float4 cell, float atlasSize, float r) {
    if (r < 0.35) return coverage(atlas, q, cell, atlasSize);
    float sum = 0, weight = 0;
    for (int i = 0; i < 28; i++) {
        float d = sqrt((i + 0.5) / 28.0);
        float a = i * 2.39996;
        float w = exp(-2 * d * d);
        sum += w * coverage(atlas, q + float2(cos(a), sin(a)) * d * r * 1.6, cell, atlasSize);
        weight += w;
    }
    return sum / weight;
}

fragment SceneOut glyphFragment(GlyphVary in [[stage_in]],
                                constant Uniforms& u [[buffer(1)]],
                                texture2d<float> atlas [[texture(0)]]) {
    int kind = int(u.reveal.x);
    float A = u.misc.y, s = u.view.w, p = in.p;
    float ease = 1 - pow(1 - p, 3);
    float2 q = in.q;
    float3 color = in.color.rgb * in.shade;
    float3 hot = float3(0);        // emissive colour from the reveal itself
    float cov;
    float3 split = float3(-1);     // per-channel coverage, when a reveal separates colours

    if (p >= 1 || kind == kInstant) {
        cov = coverage(atlas, q, in.cell, A) * (kind == kInstant ? p : 1);
    } else if (kind == kFocus) {
        cov = blurred(atlas, q, in.cell, A, u.reveal.w * (1 - ease)) * smoothstep(0, 0.6, p);
    } else if (kind == kInk) {
        float soft = blurred(atlas, q, in.cell, A, mix(u.reveal.w, 0.8, ease));
        float edge = (noise(q / (1.6 * s) + in.seed * 90) - 0.5) * 0.4 * (1 - p);
        float cut = mix(0.62, 0.3, ease);
        float bled = smoothstep(cut - 0.2, cut + 0.2, soft + edge);
        float halo = soft * 0.28 * (1 - p);
        cov = mix(max(bled, halo), coverage(atlas, q, in.cell, A), smoothstep(0.55, 1, p));
    } else if (kind == kDust) {
        float2 grain = floor(q / s);
        float2 h = hash2(grain + in.seed * 311);
        float loose = pow(1 - p, 1.6);
        cov = coverage(atlas, q + (h - 0.5) * 30 * s * loose, in.cell, A);
        cov *= step(h.y * 0.9, p * 1.15);
        hot = mix(u.accent.rgb, u.accent2.rgb, h.x) * loose * 1.4;
        color = mix(color, mix(u.accent.rgb, u.accent2.rgb, h.x), loose);
    } else if (kind == kBurn) {
        float n = noise(q / (3.2 * s) + in.seed * 57) * 0.75 + noise(q / (1.1 * s) + in.seed * 13) * 0.25;
        float front = p * 1.25 - 0.1;
        cov = coverage(atlas, q, in.cell, A) * smoothstep(n - 0.04, n + 0.04, front);
        float rim = 1 - smoothstep(0, 0.32, front - n);
        float3 flame = mix(u.accent.rgb, u.accent2.rgb, rim);
        color = mix(color, flame, rim);
        hot = flame * rim * 1.6;
    } else if (kind == kGlitch) {
        float tick = floor(u.view.z * 26);
        float strip = floor(q.y / (3 * s));
        float jump = (hash1(float2(strip + in.seed * 40, tick)) - 0.5) * u.reveal.z * 3 * (1 - ease);
        float fringe = (1 - ease) * 3.5 * s;
        split = float3(coverage(atlas, q + float2(jump - fringe, 0), in.cell, A),
                       coverage(atlas, q + float2(jump, 0), in.cell, A),
                       coverage(atlas, q + float2(jump + fringe, 0), in.cell, A)) * smoothstep(0, 0.25, p);
        cov = max3(split.r, split.g, split.b);
        hot = u.accent.rgb * (1 - p) * 0.7;
    } else {
        cov = coverage(atlas, q, in.cell, A);
        if (kind != kDecode && kind != kPhosphor && kind != kFlap) cov *= ease;
        if (kind == kPhosphor) {
            float flash = pow(1 - p, 2);
            color = mix(color, mix(u.accent2.rgb, float3(1), 0.4), flash);
            hot = u.accent2.rgb * flash * 1.8;
        }
    }

    // Flowing gradient. Follows page position, so it streams through words, not per letter.
    if (u.look.z > 0) {
        float2 w = in.home / (420 * s);
        float f = fbm(w * float2(1.1, 1.8) + float2(u.view.z * 0.10, -u.view.z * 0.06));
        float band = 0.5 + 0.5 * sin(f * 9 + w.x * 3 - u.view.z * 0.5);
        float3 flow = mix(u.accent.rgb, u.accent2.rgb, band);
        flow = mix(flow, u.text.rgb, 0.18);
        color = mix(color, flow, u.look.z);
        hot += flow * u.look.z * 0.12;
    }

    // Fresh text comes out hot and cools to its own colour.
    if (u.look.x > 0) {
        float heat = exp(-in.age * u.misc.w) * u.look.x;
        float3 ramp = mix(u.accent.rgb, u.accent2.rgb, saturate(heat * 1.3 - 0.2));
        ramp = u.screen2.z > 0.5 ? ramp : mix(ramp, float3(1), smoothstep(0.8, 1.0, heat) * 0.7);
        color = mix(color, ramp, saturate(heat * 1.15));
        hot += ramp * heat;
    }
    hot += color * u.look.y * 0.55;

    float alpha = in.color.a;
    if (u.misc.x > 0) {
        float2 d = in.position.xy - u.mouse.xy;
        alpha *= mix(1, mix(0.16, 1, exp(-dot(d, d) / (30000 * s * s))), u.misc.x);
    }

    SceneOut out;
    if (split.x >= 0) {
        // Light pages need the missing channel, not the present one, or the fringe vanishes.
        out.color = float4(color * split * alpha, (u.screen2.z > 0.5 ? dot(split, float3(0.333)) : cov) * alpha);
    } else {
        out.color = premul(color, cov * alpha);
    }
    out.emissive = float4(hot * cov * alpha, 0);
    return out;
}

// MARK: Shapes (code backgrounds, pills, particles, rings)

struct ShapeVary {
    float4 position [[position]];
    float2 p;
    float2 half_ [[flat]];
    float4 color [[flat]];
    float4 par [[flat]];
    float ring [[flat]];
};

vertex ShapeVary shapeVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                             const device Shape* shapes [[buffer(0)]],
                             constant Uniforms& u [[buffer(1)]]) {
    Shape sh = shapes[iid];
    float2 corner = float2(vid & 1, vid >> 1) * 2 - 1;
    float2 h = sh.rect.zw * 0.5;
    float2 p = corner * (h + sh.par.y + 1);
    float c = cos(sh.par.z), s = sin(sh.par.z);
    float2 pos = sh.rect.xy + float2(c * p.x - s * p.y, s * p.x + c * p.y);
    ShapeVary out;
    out.position = float4(pos / u.view.xy * float2(2, -2) + float2(-1, 1), 0, 1);
    out.p = p;
    out.half_ = h;
    out.color = sh.color;
    out.par = sh.par;
    out.ring = sh.par2.x;
    return out;
}

fragment SceneOut shapeFragment(ShapeVary in [[stage_in]]) {
    float r = min(in.par.x, min(in.half_.x, in.half_.y));
    float2 d = abs(in.p) - in.half_ + r;
    float dist = length(max(d, 0)) + min(max(d.x, d.y), 0.0) - r;
    if (in.ring > 0) dist = abs(dist + in.ring * 0.5) - in.ring * 0.5;
    float a = (1 - smoothstep(-0.5 - in.par.y, 0.5 + in.par.y, dist)) * in.color.a;
    SceneOut out;
    out.color = premul(in.color.rgb, a);
    out.emissive = float4(in.color.rgb * a * in.par.w, 0);
    return out;
}

// MARK: Cursor (four independently sprung corners)

struct CursorVary { float4 position [[position]]; float4 color [[flat]]; };

vertex CursorVary cursorVertex(uint vid [[vertex_id]],
                               constant float4* data [[buffer(0)]],
                               constant Uniforms& u [[buffer(1)]]) {
    float2 pos = vid < 2 ? (vid == 0 ? data[0].xy : data[0].zw) : (vid == 2 ? data[1].xy : data[1].zw);
    CursorVary out;
    out.position = float4(pos / u.view.xy * float2(2, -2) + float2(-1, 1), 0, 1);
    out.color = data[2];
    return out;
}

fragment SceneOut cursorFragment(CursorVary in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
    SceneOut out;
    out.color = premul(in.color.rgb, in.color.a);
    out.emissive = float4(in.color.rgb * in.color.a * (0.35 + u.look.y), 0);
    return out;
}

// MARK: Full-screen passes

struct Full { float4 position [[position]]; float2 uv; };

vertex Full fullVertex(uint vid [[vertex_id]]) {
    float2 uv = float2((vid << 1) & 2, vid & 2);
    Full out;
    out.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
    out.uv = uv;
    return out;
}

fragment SceneOut backdropFragment(Full in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
    float3 c = u.bg.rgb;
    float amount = u.screen2.w;
    if (amount > 0) {
        float2 p = in.uv * float2(u.view.x / u.view.y, 1) * 1.4;
        float t = u.view.z * 0.05;
        float a = fbm(p + float2(t, -t * 0.7) + fbm(p * 1.3 - t) * 1.2);
        float b = fbm(p * 0.8 + 9 + float2(-t, t));
        float3 tint = mix(u.accent.rgb, u.accent2.rgb, smoothstep(0.3, 0.7, b));
        c = mix(c, tint, smoothstep(0.35, 0.9, a) * amount * (u.screen2.z > 0.5 ? 0.35 : 0.42));
    }
    SceneOut out;
    out.color = float4(c, 1);
    out.emissive = float4(0);
    return out;
}

fragment float4 copyFragment(Full in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return src.sample(s, in.uv);
}

fragment float4 finishFragment(Full in [[stage_in]],
                               constant Uniforms& u [[buffer(1)]],
                               texture2d<float> scene [[texture(0)]],
                               texture2d<float> tight [[texture(1)]],
                               texture2d<float> wide [[texture(2)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = in.uv, c = uv * 2 - 1;
    float curve = u.screen.y, edge = 1;
    if (curve > 0) {
        c *= 1 + curve * 0.09 * (c.yx * c.yx);
        uv = c * 0.5 + 0.5;
        float2 px = (1 - abs(c)) * u.view.xy * 0.5;
        edge = smoothstep(0, 3 * u.view.w, min(px.x, px.y));
    }
    float3 col;
    float ch = u.screen.z;
    if (ch > 0) {
        float2 d = c * dot(c, c) * ch * 5 * u.view.w / u.view.xy + float2(ch * 0.9 * u.view.w / u.view.x, 0);
        col = float3(scene.sample(s, uv + d).r, scene.sample(s, uv).g, scene.sample(s, uv - d).b);
    } else {
        col = scene.sample(s, uv).rgb;
    }

    float3 glow = (tight.sample(s, uv).rgb * 0.9 + wide.sample(s, uv).rgb * 1.5) * u.screen2.y;
    if (u.screen2.z > 0.5) {
        // Light can't be added to a white page, so glow tints it instead.
        float g = saturate(max3(glow.r, glow.g, glow.b));
        col = mix(col, col * (glow / max(g, 1e-3)), g * 0.7);
    } else {
        col += glow * (1 - col * 0.5);
    }

    if (u.screen.x > 0) {
        float line = 0.5 + 0.5 * cos(uv.y * u.view.y / (3 * u.view.w) * 6.28318);
        col *= 1 - u.screen.x * 0.42 * line;
        float roll = fract(uv.y * 0.7 - u.view.z * 0.11);
        col *= 1 + u.screen.x * 0.07 * smoothstep(0.9, 1.0, roll);
    }
    if (u.screen.w > 0) {
        // Paper fibre stays put on light pages; film grain moves on dark ones.
        float moving = u.screen2.z > 0.5 ? 0 : floor(u.view.z * 24);
        float g = hash1(floor(in.position.xy / u.view.w * 1.5) + moving * 13.7) - 0.5;
        float fibre = u.screen2.z > 0.5 ? (fbm(in.position.xy / (5 * u.view.w)) - 0.5) * 0.9 : 0;
        col += (g + fibre) * 0.075 * u.screen.w;
    }
    float v = u.screen2.x;
    if (v > 0) col *= 1 - v * 0.65 * smoothstep(0.35, 1.5, dot(c, c));
    return float4(saturate(col) * edge, 1);
}
