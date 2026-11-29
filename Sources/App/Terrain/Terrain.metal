#include <metal_stdlib>
using namespace metal;

// Terrain field (compute) and shading (render) for the watershed map.
// Ported from the approved WebGL prototype; the field is now built on the GPU.
// Stage coordinates: 1440 × 1080, y down. The field is stored at half resolution
// and covers a margin around the stage, so the terrain continues past the map.
constant float2 FIELD_ORIGIN = float2(-1440, -1080);
// The sea's circle (COUPLED with BasinLayout.sea; buildField gets it as a parameter).
constant float2 SEA_C = float2(1500, 1140);
constant float SEA_R = 760;

// ------------------------------------------------------------------ noise ----
static float hash2(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
static float grad(float2 c, float2 d) { float a = hash2(c) * 6.2831853; return cos(a) * d.x + sin(a) * d.y; }
static float gnoise(float2 p) {
    float2 i = floor(p), f = p - i;
    float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float n00 = grad(i, f), n10 = grad(i + float2(1, 0), f - float2(1, 0)), n01 = grad(i + float2(0, 1), f - float2(0, 1)), n11 = grad(i + float2(1, 1), f - float2(1, 1));
    float a = mix(n00, n10, u.x), b = mix(n01, n11, u.x);
    return mix(a, b, u.y);
}
static float fbmG(float2 p, int o) { float s = 0, a = 0.5, f = 1; for (int i = 0; i < o; i++) { s += a * gnoise(p * f); a *= 0.5; f *= 2.02; } return s; }
static float warped(float2 p) { float2 q = float2(fbmG(p, 4), fbmG(p + float2(5.2, 1.3), 4)); return fbmG(p + 1.6 * q, 6); }
static float ridgedMF(float2 p) {
    float s = 0, w = 1, f = 1, a = 1, n = 0;
    for (int i = 0; i < 6; i++) { float sig = max(0.0, 0.9 - abs(gnoise(p * f)) * 1.6); sig *= sig * w; w = clamp(sig * 1.8, 0.0, 1.0); s += sig * a; n += a; a *= 0.52; f *= 2.05; }
    return s / n;
}
static float vhash(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
static float vnoise(float2 p) { float2 i = floor(p), f = fract(p), u = f * f * (3.0 - 2.0 * f);
    return mix(mix(vhash(i), vhash(i + float2(1, 0)), u.x), mix(vhash(i + float2(0, 1)), vhash(i + float2(1, 1)), u.x), u.y); }
static float fbm(float2 p) { float s = 0, a = 0.5; for (int i = 0; i < 4; i++) { s += a * vnoise(p); p *= 2.03; a *= 0.5; } return s / 0.9375; }
// Cellular noise: x = distance to the nearest cell point, y = distance to the
// cell edge (F2 − F1). The points drift with time, for foam lace and caustics.
static float2 voronoi(float2 p, float t) {
    float2 i = floor(p), f = fract(p); float d1 = 8, d2 = 8;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        float2 g = float2(x, y), c = i + g;
        float2 o = .5 + .45 * sin(t + 6.2831853 * float2(vhash(c), vhash(c + 17.3)));
        float d = length(g + o - f);
        if (d < d1) { d2 = d1; d1 = d; } else if (d < d2) { d2 = d; }
    }
    return float2(d1, d2 - d1);
}

// ------------------------------------------------------------- the coast ----
// One wave clock drives the whole coast, so what is seen is one causal chain:
// a crest forms offshore, steepens and breaks in the surf zone, its white water
// runs up the beach as swash, drains back, and leaves wet sand that dries over
// a few seconds. Waves come in sets (groups of larger ones), and each wave's
// height is shared by its breaker and its swash. Everything is a closed-form
// function of time and depth, with no state, so any frame can be drawn on its
// own. With Reduce Motion, time and tide are 0 and the coast is still.
constant float WAVE_K = 1000.0;    // depth units → radians: crests 2π/K of depth apart
constant float WAVE_W = 0.95;      // rad/s: a wave every ~6.6 s
constant float TIDE_W = 0.105;     // rad/s: a tide every ~60 s
constant float UPRUSH = 0.16;      // share of a wave cycle spent running up the beach

// Height of wave n (0.3…1.3): sets of about seven, random within a set, and
// patchy along the shore so one stretch catches a wave another misses.
static float waveAmp(float n, float2 p) {
    float set = .55 + .45 * sin(n * .9);
    return set * (.75 + .5 * vhash(float2(n, 1.7))) * (.8 + .4 * fbm(p * .006 + n * .37));
}
// Swash level through one cycle, in units of the wave's run-up: the bore rushes
// up fast and decelerates, then the backwash drains, accelerating, to below the
// still-water line where the next bore meets it.
static float swashShape(float f, float prevAmp, float amp) {
    if (f < UPRUSH) { float u = f / UPRUSH; return mix(-.35 * prevAmp, amp, 1 - (1 - u) * (1 - u)); }
    float b = (f - UPRUSH) / (1 - UPRUSH);
    return amp * (1 - 1.35 * pow(b, 1.6));
}

// ------------------------------------------------------------ field kernel ----
// The landform before rivers are carved: the coastal shelf and basin around
// the sea, and hills inland. A function of position only, so the erosion
// filter can take its slope by finite differences.
static float baseHeight(float2 p, float2 sea, float seaR, thread float& d) {
    float2 seaC = sea;
    float d0 = length(p - seaC) / seaR;
    float2 bend = float2(fbmG(p * .0019 + float2(3.1, 7.7), 4), fbmG(p * .0019 + float2(9.4, 2.2), 4)) * .50
                + float2(fbmG(p * .0060 + float2(1.3, 4.4), 3), fbmG(p * .0060 + float2(6.6, 0.8), 3)) * .08;
    d = length(p + bend * seaR * smoothstep(1.02, 0.90, d0) - seaC) / seaR;
    float e = d < 1 ? 0.30 - (1 - d) * 0.15 : 0.30 + (d - 1) * 0.26;
    // COUPLED with BasinLayout.seaLevel (BasinLayout.swift), with no call between
    // them: the sea level falls to 0.2325 on an empty disk (it once fell to 0.12),
    // and the shelf above only reaches 0.15 at the centre, so a lower sea would
    // drain away and rivers (RiverGeometry.toDeepWater) would have no water to reach. The basin
    // floor therefore deepens to 0.01 near the centre, deep enough that the
    // bent shelf above (up to ~0.25 of the radius off centre) still holds water.
    // The tidal-flat shelf (d > 0.55) is unchanged. If seaLevel's range changes,
    // keep this floor below its lowest value, with margin for the noise added
    // next (~0.035).
    e -= smoothstep(0.55, 0.0, d) * 0.14;
    e += warped(p * 0.0042) * (0.035 + 0.10 * smoothstep(1.0, 1.6, d));
    float2 w = float2(fbmG(p * 0.002 + float2(9.1, 0), 3), fbmG(p * 0.002 + float2(0, 4.7), 3)) * 0.6;
    e += ridgedMF(p * 0.0032 + w + float2(2.3, 7.9)) * 0.26 * smoothstep(1.3, 2.25, d);
    e += fbmG(p * 0.035, 3) * 0.008;

    return e;
}

// T-021: erosion, written from a published prose description of the
// technique (no code from it, or from any shader-sharing site, was used).
// Gullies are stripes running downhill: at each point, several jittered
// cells each lay a cosine stripe pattern across the local downhill direction;
// the cells blend smoothly so no seams show, and each octave is finer and
// fainter. Stripes cut into the slope (deeper where it is steeper), giving
// branching gullies and sharp spurs on the hills. Only inland hills are
// eroded; the shelf and coast (and so the sea level contract) are untouched.
static float erode(float2 p, float2 grad, float hills) {
    float slope = length(grad);
    if (hills < .01 || slope < 1e-6) return 0;
    float2 down = -grad / slope, across = float2(-down.y, down.x);
    // Three octaves, the finest stripes still several field texels apart
    // (finer ones alias into regular combs on the 2-unit field grid).
    float total = 0, amp = 1, size = 52, norm = 0;
    for (int o = 0; o < 3; o++) {
        float2 cell = floor(p / size);
        float acc = 0, wsum = 0;
        for (int y = 0; y <= 1; y++) for (int x = 0; x <= 1; x++) {
            float2 c = cell + float2(x, y);
            float2 centre = (c + .5 + (float2(vhash(c), vhash(c + 31.7)) - .5) * .8) * size;
            float2 r = (p - centre) / size;
            float w = max(0.0, 1 - dot(r, r) * .6); w *= w;
            float phase = vhash(c + 7.1) * 6.2831853;
            // A stripe across the slope; a slight bend along it so gullies meander.
            float freq = 1.1 + vhash(c + 3.3) * .9;            // each cell its own spacing: no regular combs
            float t = dot(p - centre, across) / size * 6.2831853 * freq + sin(dot(p - centre, down) / size * 2.3 + phase) * .9 + phase;
            acc += w * (1 - abs(cos(t * .5))) ;      // sharp-bottomed gullies, rounded spurs
            wsum += w;
        }
        total += amp * (acc / max(wsum, 1e-4) - .5);
        norm += amp;
        amp *= .5; size *= .5;
    }
    return (total / norm) * hills * smoothstep(0.0, .004, slope);
}


// threeD (ADR-0003): rivers carve real valleys down to their water level.
// COUPLED: TerrainRenderer.buildField writes these 24 bytes in this order.
struct FieldParams { uint segmentCount; uint lakeCount; float seaCX; float seaCY; float seaR; uint threeD; };

// A river's water level at a point (3D map): it falls with distance toward
// the sea, so every river descends from its spring to its mouth and two
// rivers meeting are at the same level where they join. Below the full-disk
// shore (d < 1) rivers cross the flats as before. COUPLED: buildField carves
// to it and riverVertex floats the water at it; change both together.
static float riverLevel(float2 p, float2 seaC, float seaR) {
    float d = length(p - seaC) / seaR;
    return 0.30 + clamp((d - 1.0) * 0.17, 0.0, 0.22);
}
// Clearings in the 3D woods: big meadows on gentle ground, small glades in
// the woods, thinner stands at their edges. COUPLED: surface() (close-up
// canopy) and placeTrees use this one function, so trees and ground agree.
static float woodsCover(float2 p, float slope) {
    float meadow = smoothstep(.54, .64, fbm(p * .009 + 31.0)) * (1 - smoothstep(.5, 1.2, slope));
    float glade = smoothstep(.64, .72, fbm(p * .045 + 51.0));
    float thin = mix(.55, 1.0, smoothstep(.30, .60, fbm(p * .03 + 12.0)));
    return (1 - meadow) * (1 - glade) * thin;
}

// Small relief on the 3D map's ground, close up only: lumps and outcrops a
// few stage units across, stronger on steep and high ground, none near water
// (so banks and the waterline keep their shape). The vertex shader displaces
// by it and surface() lights by its slope, so they agree.
static float groundDetail(float2 p, float rough) {
    return ((fbmG(p * .085, 3) * .7 + fbmG(p * .26 + 7.3, 2) * .3)) * .010 * rough;
}
static float fallStep(float2 p, float4 f0, float4 f1);
static float smin(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0) / k;
    return min(a, b) - h * h * k * .25;
}

// ---------------------------------------------------------- the waterfall ----
// One waterfall, on the largest item's river (Waterfall.swift). A band of
// harder rock crosses the valley there; the river has cut back into it, so the
// lip is a shallow horseshoe, bowed upstream in the middle and ragged where
// blocks have broken away. The same lip is used by the field (the step in the
// ground) and by shade() (the rock face, the curtain and the pool), so they
// cannot disagree. u runs downstream from the lip's centre, v across, both in
// stage units; W is the curtain's width.
static float fallLipU(float v, float W) {
    return -(v * v) / (W * 2.4) * .55 + (fbmG(float2(v * .11, 3.7), 3)) * W * .16;
}
// The waterfall's step in the ground and in the water level: lifted above
// the lip, lowered below it, each fading back over a few curtain widths.
// f0 = (lip x, y, dir x, y), f1 = (drop H, width W, throw T, pool radius R);
// H = 0 means no waterfall. COUPLED: buildField (the ground and the valley it
// carves) and riverLevelAt (the water) both use it, so the water steps down
// exactly where the rock does.
static float fallStep(float2 p, float4 f0, float4 f1) {
    if (f1.x <= 0) return 0;
    float2 L = f0.xy, D = f0.zw, N = float2(-D.y, D.x);
    float H = f1.x, W = f1.y, T = f1.z, R = f1.w;
    float u = dot(p - L, D), v = dot(p - L, N);
    // An escarpment across the land, not a dome: wide across the valley,
    // the whole drop made by raising the ground above the lip (lowering it
    // below could put it under the sea near the coast, which flooded round
    // the cliff and left it standing as an island).
    // The cliff line runs on across the land for a long way each side
    // (ragged, stepping back and forth), and the high ground behind it
    // reaches far upstream: a tableland with the fall at its edge.
    float wander = (fbmG(float2(v * .012, 3.3), 3)) * W * 4.0;
    float lateral = 1 - smoothstep(W * 14, W * 24, abs(v));
    float above = smoothstep(fallLipU(v, W) + wander * smoothstep(W * 2, W * 6, abs(v)) + .6, fallLipU(v, W) + wander * smoothstep(W * 2, W * 6, abs(v)) - .8, u);
    return H * lateral * above * smoothstep(-W * 60, -W * 25, u);
}

// The field, in three textures (T-017: 56 MB at 2160×1620 instead of 112).
// COUPLED, texture contract: TerrainRenderer.buildField allocates these
// formats and binds them in this order; shade() below reads them back.
// outH (r32Float): height. Kept 32-bit: shading and the waterline compare
//   heights to a few ten-thousandths.
// outA (rgba16Float): distance to the nearest river (capped at 64), lake basin
//   factor, distance along that river in stage units, river half width. The
//   first three are filtered linearly; the half width is read nearest.
// outB (rg16Float): river and lake index packed as (river + 1) + 64·(lake + 1)
//   (rivers < 40, lakes < 6: exact in half precision), and the distance along
//   the river 0..1. Read nearest.
kernel void buildField(texture2d<float, access::write> outH [[texture(0)]],
                       texture2d<float, access::write> outA [[texture(1)]],
                       texture2d<float, access::write> outB [[texture(2)]],
                       constant FieldParams& P [[buffer(0)]],
                       const device float4* seg [[buffer(1)]],
                       const device float4* meta [[buffer(2)]],
                       const device float* totals [[buffer(3)]],
                       const device float4* lakes [[buffer(4)]],
                       const device float4* fallP [[buffer(5)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outH.get_width() || gid.y >= outH.get_height()) return;
    float2 p = FIELD_ORIGIN + float2(gid) * 2.0 + 1.0;
    // The shelf below the full-disk shore (d < 1) is bent by slow noise into
    // bays, headlands and the odd islet; a plain distance from one centre drew
    // the waterline as a perfect circle. The bend fades out by d = 1.02, so the
    // full-disk coastline, and every lake, spring and label placed on land
    // around it (BasinLayout), stays where it was.
    float2 seaC = float2(P.seaCX, P.seaCY);
    float d;
    float e = baseHeight(p, seaC, P.seaR, d);
    // T-021: erode the hills (before carving, so the rivers' channels win).
    {
        float dx, dy;
        float ex = baseHeight(p + float2(2, 0), seaC, P.seaR, dx) - baseHeight(p - float2(2, 0), seaC, P.seaR, dx);
        float ey = baseHeight(p + float2(0, 2), seaC, P.seaR, dy) - baseHeight(p - float2(0, 2), seaC, P.seaR, dy);
        float2 g = float2(ex, ey) / 4;
        float hills = smoothstep(1.2, 1.7, d) * smoothstep(.33, .45, e);
        e += erode(p, g, hills) * .045;
        // Detail that smooths out on steep ground (derivative-damped), so
        // slopes keep their gullies and flats keep their texture.
        e += fbmG(p * .07, 3) * .006 / (1 + dot(g, g) * 4e4);
    }
    // The waterfall's step (COUPLED: buffer 5, Waterfall.fieldParams). The
    // ground above the lip is lifted and the ground below lowered, each fading
    // back to the hills' own slope over a few curtain widths, so the river
    // runs on as before above and below and drops at the lip. A plunge pool is
    // scoured where the water lands.
    if (fallP[1].x > 0) {
        float2 L = fallP[0].xy, D = fallP[0].zw, N = float2(-D.y, D.x);
        float H = fallP[1].x, W = fallP[1].y, T = fallP[1].z, R = fallP[1].w;
        (void)N; (void)W;
        e += fallStep(p, fallP[0], fallP[1]);                             // the rock band across the valley
        float pd = length(p - (L + D * (T + R * .55))) / R;
    }

    float valley = 0, channel = 0, best = 1e9, bestDist = 1e9, rid = -1, rt = 0, rhw = 0, along = 0;
    for (uint k = 0; k < P.segmentCount; k++) {
        float2 a = seg[k].xy, b = seg[k].zw, ab = b - a;
        float t = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-4), 0.0, 1.0);
        float dd = length(a + ab * t - p);
        float hw = meta[k].w;
        if (dd > hw * 8 + 14) continue;
        // Valleys and channels are unioned across every river, so confluences blend instead of seaming.
        valley = max(valley, (1 - smoothstep(0.0, hw * 8 + 14, dd)) * 0.03 * (0.5 + min(hw / 10, 1.0)) * smoothstep(0.95, 1.35, d));
        channel = max(channel, (1 - smoothstep(0.0, hw * 1.5 + 1, dd)) * 0.012);
        if (dd - hw < best) { best = dd - hw; bestDist = dd; rid = meta[k].x; rhw = hw; along = meta[k].y + meta[k].z * t; rt = along / totals[uint(meta[k].x)]; }
    }
    // Channels fade out across the seabed, so a river reads as an estuary where
    // it meets the sea instead of a groove drawn to the deep.
    float onLand = P.threeD != 0 ? smoothstep(1.0, 1.06, d) : 0.0;
    e -= (valley + channel * mix(0.3, 1.0, smoothstep(0.30, 0.85, d))) * (1 - onLand);
    // 3D: on land each river cuts its valley down to its water level: a
    // channel a little below the water, banks just above it, and walls that
    // rise steeply in the mountains and gently in the lowlands. Unioned with a
    // smooth minimum across rivers, so valleys meet in one floor at a join.
    if (onLand > 0) {
        float carved = e;
        for (uint k = 0; k < P.segmentCount; k++) {
            float2 a = seg[k].xy, b = seg[k].zw, ab = b - a;
            float t = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-4), 0.0, 1.0);
            float2 c = a + ab * t;
            float dd = length(c - p), hw = meta[k].w;
            if (dd > hw * 4 + 80) continue;
            float dc = length(c - seaC) / P.seaR;
            float land = smoothstep(1.0, 1.06, dc);
            if (land <= 0) continue;
            // The waterfall's step is taken where this point is, not where the
            // river's nearest piece is: otherwise the pieces just below the
            // lip carve the ground above it down to their lower level, and
            // the cliff becomes a long ramp (measured: no step at the lip).
            float lvl = riverLevel(c, seaC, P.seaR) + fallStep(p, fallP[0], fallP[1]);
            float hills = smoothstep(1.15, 1.6, dc);
            float depth = .005 + hw * .0007;
            // The valley's side: steep just above the river where it has cut
            // down, rounding off into the hillside higher up (rise grows fast,
            // then slowly), with small gullies running down it. Narrow enough
            // that the land between rivers keeps its height and its forest.
            float w = max(dd - hw * 1.35, 0.0);
            // Lowland rivers run nearly level with a wide floodplain; only in
            // the hills do they cut steep-sided valleys.
            float steep = mix(.0006, .0042, hills) * (.8 + .5 * fbmG(c * .012 + 4.1, 2));
            float rise = steep * 16.0 * (1 - exp(-w / 16.0)) + mix(.0005, .0024, hills) * w;
            float gully = fbmG(float2(dot(p - c, normalize(ab)) * .09, w * .05) + c * .01, 3) * .016 * smoothstep(2.0, 18.0, w) * mix(.3, 1.0, hills);
            float prof = lvl - depth + depth * 1.45 * smoothstep(hw * .5, hw * 1.35, dd) + rise + gully;
            carved = smin(carved, mix(e, prof, land), .006);
        }
        e = mix(e, carved, onLand);
    }

    float bf = 0, lid = -1;
    for (uint i = 0; i < P.lakeCount; i++) {
        float2 c = lakes[i].xy; float r = lakes[i].z, seed = lakes[i].w;
        float wob = 1 + fbmG(p * 0.028 + float2(seed * 17.3, seed * 3.1), 4) * 1.1;
        float dl = length(float2((p.x - c.x) / 1.2, p.y - c.y)) / (r * wob);
        float b = 1 - smoothstep(0.0, 1.0, dl);
        if (b > bf) { bf = b; lid = float(i); }
        e -= b * 0.03;
    }
    // The plunge pool (after the valleys, so their carving cannot cover it):
    // a wide basin under the fall, a little oval along the flow, cut down
    // below the water's level so the pool's water reaches across it, its
    // floor deepest where the water lands, and its sides rising gently into
    // the outflow. COUPLED: Waterfall.poolCentre/poolRadius place it, and
    // TerrainRenderer.buildRiverWater widens the river's water to match.
    if (fallP[1].x > 0) {
        float2 L = fallP[0].xy, D = fallP[0].zw, N = float2(-D.y, D.x);
        float T = fallP[1].z, R = fallP[1].w;
        float2 pc = L + D * (T + R * .55);
        float pu = dot(p - pc, D), pv = dot(p - pc, N);
        // Longer downstream, where it drains into the river.
        // Upstream it runs back under the foot of the cliff, so the water
        // meets the rock wall (hidden in spray), never a clean curved rim.
        float stretch = pu > 0 ? 1.6 : 1.7;
        float pd = length(float2(pu / (R * stretch), pv / R));
        // An irregular rocky shore: bays and points, not an oval.
        float ang = atan2(pv, pu);
        pd *= 1 + (fbmG(float2(cos(ang), sin(ang)) * 1.6 + pc * .01, 3)) * .38 + fbmG(p * .12, 3) * .16 + fbmG(p * .35, 2) * .07;
        float level = riverLevel(pc, seaC, P.seaR);
        float floorH = level - .010 - .012 * (1 - smoothstep(0.0, .9, pd));
        float basin = 1 - smoothstep(.85, 1.25, pd);
        e = mix(e, min(e, floorH), basin);
    }
    outH.write(float4(e, 0, 0, 0), gid);
    outA.write(float4(min(bestDist, 64.0), bf, along, rhw), gid);
    outB.write(float4((rid + 1) + 64 * (lid + 1), rt, 0, 0), gid);
}

// ----------------------------------------------------------------- render ----
struct VOut { float4 position [[position]]; float2 uv; };

vertex VOut fullscreen(uint vid [[vertex_id]]) {
    float2 pos = float2((vid << 1) & 2, vid & 2);
    VOut o; o.position = float4(pos * 2.0 - 1.0, 0, 1); o.uv = float2(pos.x, 1.0 - pos.y); return o;
}


// ------------------------------------------------------------ lighting ----
// T-022: the sun never moves, so its light is baked once per layout (after
// the field, so after erosion and carving) into a quarter-resolution
// rgba8 texture covering the field's area:
//   R  sun shadow, soft (a march toward the sun with a k·h/t penumbra)
//   G  ambient occlusion from the horizon in 8 directions
//   B  curvature, 0.5 flat, above 0.5 a hollow, below a crest
//   A  slope
// COUPLED, texture contract: written only here, read by shade() below;
// TerrainRenderer.buildField allocates it (rgba8Unorm, quarter size) and runs
// this right after buildField in the same command buffer.
constant float2 SUN_XY = float2(-0.6750, -0.7363);     // toward the sun, unit (from L in shade())
constant float SUN_RISE = 0.00544;                      // ray rise per field texel, in height units (tan 37° · 2 / 280)
constant float V_SCALE = 280.0;                         // stage units per height unit (matches the normal's ×70 per 4 units)

kernel void bakeLighting(texture2d<float, access::write> lit [[texture(0)]],
                         texture2d<float> f0 [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= lit.get_width() || gid.y >= lit.get_height()) return;
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    float2 tp = float2(gid) * 2.0 + 1.0;
    float h0 = f0.sample(lin, tp).x;
    // Soft shadow toward the sun.
    float res = 1;
    for (int i = 1; i <= 28; i++) {
        float t = float(i) * 1.4 + float(i * i) * .12;
        float hh = f0.sample(lin, tp + SUN_XY * t).x;
        float clear = (h0 + t * SUN_RISE - hh) * V_SCALE / (t * 2);   // tangent above the terrain, as seen from here
        res = min(res, clamp(clear * 9.0 + .5, 0.0, 1.0));
    }
    // Horizon occlusion.
    float occ = 0;
    for (int a = 0; a < 8; a++) {
        float an = float(a) * .7853982 + .39;
        float2 dir = float2(cos(an), sin(an));
        float m = 0;
        for (int k = 0; k < 4; k++) {
            float t = 3.0 + float(k * k) * 4.0;
            m = max(m, (f0.sample(lin, tp + dir * t).x - h0) * V_SCALE / (t * 2));
        }
        occ += m / sqrt(1 + m * m);       // sine of the horizon angle
    }
    float ao = 1 - .75 * occ / 8;
    float hx = f0.sample(lin, tp + float2(2, 0)).x, hw = f0.sample(lin, tp - float2(2, 0)).x;
    float hy = f0.sample(lin, tp + float2(0, 2)).x, hn = f0.sample(lin, tp - float2(0, 2)).x;
    float lap = hx + hw + hy + hn - 4 * h0;
    float curv = clamp(.5 + lap * V_SCALE * .15, 0.0, 1.0);
    float slope = clamp(length(float2(hx - hw, hy - hn)) * V_SCALE / 8 * .5, 0.0, 1.0);
    lit.write(float4(res, ao, curv, slope), gid);
}


// ------------------------------------------------------------ wetness ----
// T-020: where water has been. A quarter-resolution r8 texture covering the
// same area as the field (one texel per 4 stage units). Each frame while the
// map is changing: wet = max(wet · e^(−dt/τ), covered now), where covered is
// the still sea (not the swash, which shade() wets on its own), a flowing
// river and a lake's water. Ground the water has just left therefore stays
// wet and dries over τ: the tide's flats, a drained river's bed, a lake's
// rings.
// COUPLED, no visible seam: written only here, read by shade() (darker,
// glossier sand, beds and mud) and kept alive by TerrainRenderer, which
// dispatches this while data animations run and for a capped time after, and
// reports that as animating to RenderPacing (so drying is not cut short, and
// stops costing GPU time within 30 s). The masks below mirror shade()'s water
// tests; change them together.
struct WetParams {
    float sea, dt, tau, pad;
    float rf[40]; float rs[40]; float rk[40];
    float ll[6]; float lk[6];
};

kernel void updateWetness(texture2d<float, access::read_write> wet [[texture(0)]],
                          texture2d<float> f0 [[texture(1)]], texture2d<float> fA [[texture(2)]], texture2d<float> fB [[texture(3)]],
                          constant WetParams& W [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= wet.get_width() || gid.y >= wet.get_height()) return;
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    constexpr sampler nea(filter::nearest, address::clamp_to_edge, coord::pixel);
    float2 tp = float2(gid) * 2.0 + 1.0;                 // field texel coordinates (field is half resolution)
    float h = f0.sample(lin, tp).x;
    float4 a = fA.sample(lin, tp);
    float dist = a.x, bf = a.y, rhw = fA.sample(nea, tp).w;
    float4 b = fB.sample(nea, tp);
    int code = int(round(b.x)), rid = code % 64 - 1, lid = code / 64 - 1;
    float covered = h < W.sea ? 1.0 : 0.0;
    if (rid >= 0 && rid < 40 && W.rk[rid] < 1.5 && b.y >= W.rf[rid] && dist < rhw * W.rs[rid]) covered = 1;
    if (lid >= 0 && lid < 6 && W.ll[lid] > .001 && bf > .16 + (1 - W.ll[lid]) * .84) covered = 1;
    float now = wet.read(gid).x * exp(-W.dt / W.tau);
    wet.write(float4(max(now, covered)), gid);
}

struct Uniforms {
    float2 viewSize;      // drawable size in pixels
    float2 origin;        // stage point at the drawable's top-left
    float scale;          // stage units per drawable pixel
    float time, sea, seaFull, tide;
    float detail;         // RenderPacing detail level: 0 full, 1 no caustics or glints, 2 still
    // Where the sea would stand if macOS purged what it can (T-012): always at
    // or below `sea`. Seabed between the two shows as a paler sandbar under the
    // water. COUPLED: TerrainRenderer.draw writes these fields in this exact
    // order into a flat float array; add a field there in the same place.
    float purge;
    // Cloud shadows (T-023): 0 off, 1 on. Decided on the CPU from pacing and
    // Reduce Motion (CloudShadows.strength); the shader never sees the policy.
    float clouds;
    float rf[40];         // per river: drying front 0..1 (from the spring down)
    float rs[40];         // per river: width scale 0..1
    float rk[40];         // per river: 0 clear, 1 silty (review), 2 dry (protected outlet)
    float ll[6];          // per lake: level 0..1
    float lk[6];          // per lake: 0 safe, 1 review, 2 protected
    float rn[40];         // per river: how far a NEW river's water has run, 0..1 (T-028); 1 for every other river
    float rq[40];         // per river: surface speed, stage units/s (T-018, RiverGeometry.speed)
    float rc[40];         // per river: 1 if it begins at a confluence (white water where streams meet)
    float ra[40];         // per river: age overlay, 0 fresh … 1 untouched half a year (T-041); 0 when off
    // The land's season (Season.swift, SeasonLook.packed): grass1 rgb, grass2
    // rgb, forest rgb, snow line, autumn, dry, frost, wet, two spare.
    float season[16];
    // The waterfall (Waterfall.swift; TerrainRenderer.draw writes it last):
    // lip x y, downstream direction x y, curtain width, throw, drop, where on
    // its river (0..1, for the drying front), river index, visibility (0 in the
    // overview … 1 close up), two spare. Width 0: no waterfall.
    float fall[12];
    // mode[0]: 1 on the 3D map (ADR-0003), where rivers on land are water
    // surfaces (riverFragment), not painted on the ground. mode[1]: how much
    // close-up relief the ground gets (0 in the overview … 1 close up).
    // mode[2]: how much the 3D trees show (the painted canopy fades out). One spare.
    float mode[4];
};

// The rivers' water level on the 3D map, including the waterfall's step.
static float4 fallF0(constant Uniforms& U) { return float4(U.fall[0], U.fall[1], U.fall[2], U.fall[3]); }
static float4 fallF1(constant Uniforms& U) { return float4(U.fall[6], U.fall[4], U.fall[5], U.fall[11]); }
static float riverLevelAt(float2 p, constant Uniforms& U) { return riverLevel(p, SEA_C, SEA_R) + fallStep(p, fallF0(U), fallF1(U)); }
// How much water goes over the waterfall: all of it until the river's drying
// front reaches the lip, then a thin trickle that lingers while the front runs
// on (like the trickle behind any drying river) and stops.
static float fallVolume(constant Uniforms& U) {
    int rid = int(U.fall[8] + .5);
    if (U.fall[4] <= 0 || rid < 0 || rid >= 40) return 0;
    float behind = U.rf[rid] - U.fall[7];
    return max(smoothstep(.015, -.015, behind), behind > 0 ? smoothstep(.16, 0.0, behind) * .12 : 0.0);
}

// The waterfall's foam texture: blobs of white with dark gaps that open as
// bubbles burst, in a cellular pattern that churns with time.
static float fallFoam(float2 q, float t) {
    float2 c = voronoi(q, t);
    return smoothstep(.62, .18, c.x) * (.65 + .35 * smoothstep(.0, .25, c.y));
}

// The ground's colour at stage point p: land, season, rock, wet ground, river
// beds and water, lakes and the coast, lit. Shared by the top-down map
// (shade) and the 3D map (shade3D, ADR-0003); pxScale is how many stage
// units one pixel covers there (for detail that fades in close up).
static float3 surface(float2 p, float pxScale, constant Uniforms& U,
                      texture2d<float> f0, texture2d<float> fA, texture2d<float> fB,
                      texture2d<float> wetTex, texture2d<float> litTex) {
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    constexpr sampler nea(filter::nearest, address::clamp_to_edge, coord::pixel);
    float2 tp = (p - FIELD_ORIGIN) * 0.5;                   // field texel coordinates
    // The field's three textures (see buildField for the contract).
    float h = f0.sample(lin, tp).x;
    float4 a = fA.sample(lin, tp);
    float dist = a.x, bf = a.y, along = a.z;
    float hx = f0.sample(lin, tp + float2(1, 0)).x - f0.sample(lin, tp - float2(1, 0)).x;
    float hy = f0.sample(lin, tp + float2(0, 1)).x - f0.sample(lin, tp - float2(0, 1)).x;
    // 3D close up: light the small relief the vertex shader adds (groundDetail).
    if (U.mode[0] > .5) {
        float rough = U.mode[1] * smoothstep(.31, .36, h) * smoothstep(4.0, 14.0, a.x);
        if (rough > 0) {
            hx += groundDetail(p + float2(2, 0), rough) - groundDetail(p - float2(2, 0), rough);
            hy += groundDetail(p + float2(0, 2), rough) - groundDetail(p - float2(0, 2), rough);
        }
    }
    // The 3D map's hills are drawn steeper (MapCamera.verticalScale 470 world
    // units a height unit, against the top-down map's 280), so light them by
    // their true slope there; with the flat map's factor cliffs were lit as
    // gentle slopes and looked flat.
    float nScale = U.mode[0] > .5 ? 117.5 : 70.0;
    float3 n = normalize(float3(-hx * nScale, -hy * nScale, 1)), L = normalize(float3(-0.55, -0.6, 0.62));
    float sh = clamp(dot(n, L), 0.0, 1.0);
    // Baked light (T-022): soft cast shadows and occlusion from the horizon.
    float4 bake = litTex.sample(lin, (p - FIELD_ORIGIN) * 0.25);
    sh *= mix(.30, 1.0, bake.x);
    float4 b = fB.sample(nea, tp);
    int code = int(round(b.x));
    int rid = code % 64 - 1, lid = code / 64 - 1;
    float rt = b.y, rhw = fA.sample(nea, tp).w;
    float det = fbm(p * 0.07);
    // Where water was until recently (T-020): still wet, drying over τ.
    float mem = wetTex.sample(lin, (p - FIELD_ORIGIN) * 0.25).x;
    // The waterline follows a smoothed height (hc) so it reads as one lobed
    // shoreline instead of tracing every bump of the flats, and its widths are
    // set in stage units (distance = height difference / slope), so a foam line
    // is as thin on a gentle flat as on a steep beach.
    float cE = f0.sample(lin, tp + float2(3, 0)).x, cW = f0.sample(lin, tp - float2(3, 0)).x;
    float cS = f0.sample(lin, tp + float2(0, 3)).x, cN = f0.sample(lin, tp - float2(0, 3)).x;
    float hc = (2 * f0.sample(lin, tp).x + cE + cW + cS + cN) / 6;
    float invG = 12.0 / max(length(float2(cE - cW, cS - cN)), 1e-5);   // stage units per height unit

    // The coast (see "the coast" above). warp bends the wave fronts so they meet
    // the shore at an angle and different stretches are at different points of
    // the cycle; crests and swash share it, so each bore arrives where it broke.
    float tideAmp = U.tide * .55, swAmp = U.tide * 1.1;
    float tideLevel = U.sea + tideAmp * sin(U.time * TIDE_W);
    float warp = fbm(p * .008) * 6.0 + dot(p, float2(.004, .003));
    float cyc = (U.time * WAVE_W + warp) / 6.2831853;
    float wn = floor(cyc), wf = cyc - wn;
    float period = 6.2831853 / WAVE_W;
    float ampNow = waveAmp(wn, p), ampPrev = waveAmp(wn - 1, p);
    float seaT = tideLevel + swAmp * swashShape(wf, ampPrev, ampNow);
    // Wet sand: how long since water last covered this height. Swash: the last
    // three run-ups, each drying over ~4.5 s. Tide: the exact time since the
    // falling tide passed this height, drying over ~25 s. A thin line of foam
    // marks the last run-up's reach and fades as its bubbles burst.
    float wet = 0, mark = 0;
    for (int k = 0; k < 3; k++) {
        float age = (wf - UPRUSH + k) * period;
        if (age < 0) continue;
        float reach = tideLevel + swAmp * waveAmp(wn - k, p);
        wet = max(wet, smoothstep(-1.5, 1.5, (reach - hc) * invG) * exp(-age / 4.5));
        mark = max(mark, smoothstep(1.4, 0.0, abs(reach - hc) * invG) * exp(-age / 2.2));
    }
    if (tideAmp > 0) {
        float x = (hc - U.sea) / tideAmp;
        if (x > -1 && x < 1) {
            float th = fmod(U.time * TIDE_W, 6.2831853), fell = 3.14159265 - asin(x);
            wet = max(wet, exp(-fmod(th - fell + 6.2831853, 6.2831853) / TIDE_W / 25.0) * .85);
        }
    }

    // The land follows the season (Season.swift). Water, the sea and the
    // exposed flats below do not: they carry data.
    float3 gl1 = float3(U.season[0], U.season[1], U.season[2]);
    float3 gl2 = float3(U.season[3], U.season[4], U.season[5]);
    float3 fo = float3(U.season[6], U.season[7], U.season[8]);
    float snowLo = U.season[9], autumn = U.season[10], dry = U.season[11], frost = U.season[12], wetS = U.season[13];
    float3 sand = float3(.78, .71, .56), ro = float3(.47, .45, .42), sn = float3(.90, .90, .89);
    float slope = length(float2(hx, hy)) * 70;
    // Parched ground: the lowlands and sunny, gentle slopes dry out first.
    float parch = dry * smoothstep(.52, .33, h) * (.6 + .4 * fbm(p * .045 + 3.1));
    gl1 = mix(gl1, float3(.72, .63, .43), parch);
    gl2 = mix(gl2, float3(.60, .55, .36), parch * .7);
    // Autumn colours forests in patches, as different stands turn at different times.
    // Large, soft stands (not speckle), in muted golds and russets.
    float stand = fbm(p * .022 + 11.0);
    float3 turned = mix(float3(.58, .42, .19), float3(.50, .27, .13), smoothstep(.35, .7, fbm(p * .035 + 2.0)));
    fo = mix(fo, turned, autumn * smoothstep(.4, .6, stand));
    float3 col = sand;
    col = mix(col, gl1, smoothstep(.301, .309, h));
    col = mix(col, gl2, smoothstep(.35, .43, h) * (.7 + .3 * det));
    // Close up in 3D the woods run down the valley sides (the valleys are cut
    // below the overview's forest line); the overview keeps its forest line.
    float wood = U.mode[0] > .5 ? U.mode[2] : 0.0;
    float forest = smoothstep(mix(.40, .335, wood), mix(.50, .43, wood), h) * smoothstep(.15, .65, det + .25);
    // COUPLED with placeTrees: the same clearings and thin stands close up.
    forest *= mix(1.0, woodsCover(p, length(float2(hx, hy)) * 70), wood);
    col = mix(col, fo, forest);
    // T-022: a canopy, not a tint. Jittered crowns a few units across, lit on
    // the sun side, with gaps between them and a short shadow cast away from
    // the sun. Static (no time), so it costs nothing to animate.
    // 3D close up the forest is real trees (treeFragment): under them the
    // ground is dark forest floor instead of a painted canopy.
    float treesUp = U.mode[0] > .5 ? U.mode[2] : 0.0;
    if (forest > .05 && treesUp > 0) col = mix(col, mix(fo * .62, float3(.20, .24, .13), .30) * (.85 + .3 * fbm(p * .8)), forest * treesUp);
    if (forest > .05 && treesUp < 1) {
        float c0 = voronoi(p * .30, 0).x, cs = voronoi((p + SUN_XY * 1.6) * .30, 0).x, cl = voronoi((p - SUN_XY * .9) * .30, 0).x;
        float crown = smoothstep(.62, .34, c0);
        float lit = smoothstep(.62, .30, cl) - crown * .5;      // the half of a crown facing the sun
        float cast = smoothstep(.55, .30, cs) * (1 - crown);    // shadow of the crown sunward of this point
        float3 canopy = fo * mix(.62, 1.0 + .25 * clamp(lit, 0.0, 1.0), crown) * (1 - .38 * cast);
        col = mix(col, canopy, forest * .9 * (1 - treesUp));
    }
    // Hollows collect fine sediment; crests and steep faces stay bare (the
    // rock mix below handles steepness).
    col = mix(col, float3(.50, .45, .35), smoothstep(.56, .74, bake.z) * smoothstep(.31, .33, h) * (1 - smoothstep(snowLo - .05, snowLo, h)) * .30);
    col = mix(col, ro, clamp(smoothstep(snowLo - .14, snowLo - .02, h) * .8 + smoothstep(mix(.5, 1.1, wood), mix(1.1, 2.2, wood), slope) * .6, 0.0, 1.0));
    // Snow lies on gentle ground above the snow line, thinning on steep faces.
    col = mix(col, sn, smoothstep(snowLo, snowLo + .08, h + det * .04) * (1 - smoothstep(.9, 1.6, slope) * .6));
    // Frost and a dusting of snow on open lowland in a temperate winter.
    float dust = frost * smoothstep(.5, .8, fbm(p * .09 + 5.0)) * (1 - smoothstep(.7, 1.4, slope)) * smoothstep(.305, .33, h);
    col = mix(col, float3(.84, .85, .86), dust * .75);
    // Rain: darker soil and deeper, more saturated greens.
    float luma = dot(col, float3(.3, .59, .11));
    col = mix(float3(luma), col, 1 + .3 * wetS) * (1 - .1 * wetS);
    col *= .93 + .12 * det;
    float wetSand = 0;
    if (h < U.seaFull) {   // exposed seabed: free space
        float damp = smoothstep(U.sea + .016, U.sea, h);
        float3 fl = mix(float3(.74, .67, .52), float3(.50, .45, .35), damp) * (.96 + .05 * fbm(p * .06));
        wetSand = wet * step(seaT, hc);
        col = mix(fl, float3(.36, .33, .27), wetSand * .75);
    }
    // Ground the water has just left: darker and a little glossy, drying in
    // irregular patches (the edges dry first).
    float memWet = smoothstep(.05, .6, mem * (.75 + .5 * fbm(p * .08 + 7.0)));
    col = mix(col, col * .72 + float3(.0, .008, .015), memWet);
    float ao = (.88 + .12 * smoothstep(-.004, .004, h - f0.sample(lin, tp + float2(-3, -3)).x)) * mix(.70, 1.05, bake.y);
    col *= (.42 + .72 * sh) * ao;
    // Close up, the ground keeps its grain instead of turning smooth: fine
    // texture fades in as a stage unit grows to several pixels (zoom).
    float closeness = smoothstep(.45, .15, pxScale);
    if (closeness > 0) {
        col *= 1 + (fbm(p * .9) - .5) * .14 * closeness + (fbm(p * 2.3 + 4.0) - .5) * .07 * closeness;
        // Meadows: tufts and drier patches of grass, only on open grassland.
        float grass = smoothstep(.305, .33, h) * (1 - forest) * (1 - smoothstep(.5, 1.0, slope));
        float tuft = fbm(p * 3.1 + 2.0), dryP = smoothstep(.55, .75, fbm(p * .21 + 9.0));
        col = mix(col, col * (.80 + .40 * tuft), grass * closeness * .8);
        col = mix(col, col * float3(1.10, 1.05, .78), grass * dryP * closeness * .35);
    }

    // The waterfall's rock (see fallLipU): its geometry is in the field at
    // every zoom, so the rock face, the wet stone and the moss are drawn at
    // every zoom too; only the moving water fades in close up (below).
    bool hasFall = U.fall[4] > 0;
    float2 FL = float2(U.fall[0], U.fall[1]), FD = float2(U.fall[2], U.fall[3]), FN = float2(-FD.y, FD.x);
    float FW = U.fall[4], FT = U.fall[5];
    float2 frel = p - FL;
    float fu = dot(frel, FD), fv = dot(frel, FN);
    float fx = fu - (hasFall ? fallLipU(fv, FW) : 0.0);             // 0 at the lip, + downstream
    int friv = int(U.fall[8]);
    // How much water goes over: the river's drying front passing the lip
    // (T-025) and, for a new river, its water arriving (T-028).
    float fvol = 0;
    if (hasFall && friv >= 0 && friv < 40) {
        fvol = smoothstep(.015, -.015, U.rf[friv] - U.fall[7]) * smoothstep(U.fall[7] - .02, U.fall[7] + .02, U.rn[friv]);
    }
    float2 poolC = FL + FD * (FT + FW * .62 * .55);
    float poolR = FW * .62;
    if (hasFall && length(frel) < FW * 7 + FT) {
        float lateral = exp(-(fv * fv) / (FW * FW * 20.0));
        // The face: bare rock in ledges parallel to the lip, darker in the cracks.
        float face = smoothstep(-1.2, .2, fx) * smoothstep(FT * .8, FT * .35, fx) * smoothstep(.15, .5, lateral);
        float ledges = .5 + .5 * sin(fx * 2.1 + fbm(float2(fv * .09, fx * .3)) * 5.0);
        float3 rock = float3(.40, .38, .35) * (.55 + .35 * ledges) * (.85 + .3 * fbm(p * .6));
        // Dark wet streaks where water runs down the stone.
        float streaks = smoothstep(.55, .75, fbm(float2(fv * .55, fx * .08) + 2.0));
        rock *= 1 - .35 * streaks * fvol;
        col = mix(col, rock * (.55 + .55 * sh), face * (U.mode[0] > .5 ? .95 : .85));
        // Spray keeps the stone around the pool dark and wet, and moss grows
        // where it is wet all year; both fade as the river dries (fvol).
        float spray = exp(-length(p - poolC) / (poolR * 2.4)) * lateral;
        float moss = spray * smoothstep(.40, .70, fbm(p * .25 + 13.0)) * (1 - face * .6);
        col = mix(col, float3(.17, .25, .12) * (.55 + .5 * sh), moss * .65 * fvol);
        col *= 1 - .32 * spray * fvol;
    }

    if (rid >= 0 && rid < 40 && hc >= seaT) {
        float front = U.rf[rid], scale = U.rs[rid], kind = U.rk[rid];
        float hw = rhw * scale;
        float bed = smoothstep(rhw * 1.1 + .6, rhw * 1.1 - .6, dist);
        // T-025: the drying front runs down from the spring (rt grows toward
        // the mouth). Ahead of it the river flows; just behind it a thin
        // trickle lingers and fades; puddles stay in the deeper hollows of the
        // bed while the ground is still wet (mem), then dry with it.
        bool river = kind < 1.5 && hw > .3;
        float behind = front - rt;                                   // > 0: the front has passed here
        float main = river ? smoothstep(.015, -.015, behind) : 0.0;
        bool flowing = main > .5;
        float trickle = river ? smoothstep(.16, 0.0, behind) * step(0.0, behind) : 0.0;
        float tw = max(.6, hw * .22);
        // T-028: a new river's water runs from its source to the mouth, its
        // leading edge a little lighter and frothy.
        float fill = U.rn[rid];
        main *= fill >= 1 ? 1.0 : smoothstep(.015, -.015, rt - fill);
        float water = main * smoothstep(hw + .7, hw - .7, dist) + (1 - main) * trickle * smoothstep(tw + .5, tw - .5, dist);
        // 3D: on land the river's water is its own surface (riverFragment);
        // here only its bed shows, under that water.
        float ribbon = U.mode[0] > .5 ? smoothstep(1.0, 1.06, length(p - SEA_C) / SEA_R) : 0.0;
        water *= 1 - ribbon;
        // 3D banks: damp soil at the water's edge, then grass and moss, not bare rock.
        if (ribbon > 0) {
            float wetBand = smoothstep(rhw * 2.2, rhw * 1.3, dist);
            float green = smoothstep(rhw * 4.0, rhw * 1.6, dist) * (1 - wetBand);
            col = mix(col, float3(.20, .27, .13) * (.55 + .55 * sh) * (.85 + .3 * fbm(p * .7)), green * ribbon * .65);
            col = mix(col, col * .62 + float3(.0, .01, .01), wetBand * ribbon * .8);
        }
        float leading = fill < 1 ? smoothstep(.05, 0.0, abs(rt - fill)) * main : 0.0;
        if (river && front > 0) {
            float hollow = smoothstep(.60, .70, fbm(p * .11 + float(rid) * 3.7));
            float puddle = hollow * smoothstep(.35, .75, mem) * step(0.0, behind) * smoothstep(hw * .75, hw * .25, dist);
            water = max(water, puddle * .9);
        }
        float bank = flowing ? smoothstep(hw + 3, hw, dist) * (1 - water) : 0.0;
        col *= 1 - bank * .28;
        if (!flowing || hw < rhw * .98) { float3 gravel = float3(.55, .52, .45) * (.72 + .3 * sh) * (.88 + .22 * fbm(p * .35)); gravel = mix(gravel, gravel * .55, memWet); col = mix(col, gravel, bed * (1 - water) * .7); }
        float3 wc = kind > .5 ? float3(.31, .30, .19) : float3(.07, .20, .25);
        // Flow: ripples stretched along the current travel downstream in stage
        // units per second, faster in mid-channel than at the banks, a little
        // faster in wider rivers. Measured in stage units (not 0..1 along the
        // river) so every river flows at the same visual speed. With Reduce
        // Motion, U.time stays 0 and the water is still.
        float across = clamp(dist / max(hw, .5), 0.0, 1.0);
        float spd = U.rq[rid] * (1 - .45 * across * across);
        float s = along - U.time * spd;
        float r1 = fbm(float2(s * .045, dist * .30 + float(rid) * 7.1));
        float r2 = fbm(float2(s * .12 + 3.0, dist * .55 + float(rid) * 3.3));
        float flw = r1 * .65 + r2 * .35;
        float streak = smoothstep(.56, .82, flw) * (1 - smoothstep(.45, 1.0, across));
        float sheen = smoothstep(.35, .8, fbm(p * .02 + float2(U.time * .03, 0)));
        wc = mix(wc, kind > .5 ? float3(.52, .52, .42) : float3(.40, .55, .60), sheen * .35 * (1 - smoothstep(0.0, hw, dist) * .6));
        wc *= .84 + .30 * flw;
        wc += (kind > .5 ? float3(.30, .29, .22) : float3(.32, .44, .48)) * streak * .45;
        wc = mix(wc, float3(.80, .86, .86), leading * .55 * smoothstep(.3, .7, fbm(p * .2 + U.time)));
        // T-019: clear water over its bed absorbs red first, then green
        // (Beer–Lambert): gravel shows through at the shallow edges and the
        // middle deepens to the water's own colour. Silty water stays opaque.
        if (kind < .5) {
            float depth = (1 - across * across * .8) * clamp(hw * .012, .032, .10);
            float3 tr = exp(-float3(90, 40, 28) * depth);
            float3 bedLit = float3(.50, .47, .40) * (.70 + .30 * sh) * (.9 + .2 * fbm(p * .3));
            wc = bedLit * tr + wc * (1 - tr);
        }
        // T-041 age overlay: water nothing has touched for months turns still
        // and weedy, and reeds close in at the banks.
        float age = U.ra[rid];
        if (age > 0) {
            wc = mix(wc, float3(.20, .25, .15) * (.9 + .2 * fbm(p * .25)), age * .55);
            col = mix(col, float3(.28, .36, .18) * (.6 + .4 * sh), bank * age * .8);
        }
        // T-018: white water where streams meet and where the bed steepens
        // (rapids). The flow direction is the gradient of the distance along
        // the river; the foam is cellular lace carried downstream with the
        // ripples, so it drifts with the current instead of sitting like a decal.
        if (water > .1) {
            float2 ga = float2(fA.sample(lin, tp + float2(1, 0)).z - fA.sample(lin, tp - float2(1, 0)).z,
                               fA.sample(lin, tp + float2(0, 1)).z - fA.sample(lin, tp - float2(0, 1)).z);
            float2 tang = length(ga) > 1e-4 ? normalize(ga) : float2(0);
            float drop = -dot(float2(hx, hy), tang) * 140;              // height lost per unit downstream
            float rapids = smoothstep(.45, 1.1, drop);
            float meet = U.rc[rid] * smoothstep(.05, 0.0, rt);
            // Soft lace, not specks: wide cells, blurred edges, patchy along the reach.
            float lace = smoothstep(.30, .05, voronoi(float2(s * .035, dist * .16 + float(rid) * 5.3), U.time * .4).y);
            float froth = clamp(rapids + meet, 0.0, 1.0) * lace * (1 - .7 * across) * smoothstep(.35, .7, fbm(float2(s * .03, dist * .1)));
            wc = mix(wc, float3(.80, .85, .85), froth * .42);
        }
        col = mix(col, wc, water);
    }
    // The waterfall's water, close up (U.fall[9]): the approach speeding up and
    // turning glassy, the curtain of jets breaking into white as they fall,
    // the curtain's shadow, and the plunge pool's foam pushed out from where
    // the water lands and drifting away downstream. Everything thins as the
    // river dries (fvol). With Reduce Motion, U.time is 0 and it is still.
    float fvis = U.mode[0] > .5 ? 0.0 : U.fall[9];     // the 3D map draws its own (fallVertex, mistVertex)
    if (hasFall && fvis > 0 && fvol > 0 && length(frel) < FW * 5 + FT + 30) {
        float t = U.time;
        float3 white = float3(.93, .955, .96);
        float3 wcol = col;
        float halfW = FW * .5 * (.45 + .55 * fvol);
        float ragged = (fbm(float2(fv * .21, 2.0 + t * .15)) - .5) * FW * .10;
        float acrossC = abs(fv + ragged) / max(halfW, .5);
        float spd = friv >= 0 && friv < 40 ? U.rq[friv] : 20.0;
        // 1. The approach: the river spreads to the lip's width and speeds up;
        // its ripples stretch out and the surface turns smooth and glassy, with
        // a bright band where it bends over the edge.
        if (fx < .4 && fx > -FW * 3) {
            float k = smoothstep(-FW * 3, 0.0, fx);
            float wA = mix(FW * .30, halfW, k * k);
            float s2 = fu - t * spd * (1 + 2.2 * k);
            float glass = fbm(float2(fv * .30, s2 * mix(.06, .025, k)));
            float3 wa = float3(.06, .20, .24) * (.80 + .35 * glass);
            wa += float3(.30, .42, .46) * smoothstep(.52, .80, glass) * (.15 + .35 * k);
            wa += float3(.55, .64, .66) * smoothstep(-2.6, -.4, fx) * smoothstep(.4, -.6, fx) * (.55 + .45 * glass) * .55;
            float m = smoothstep(wA + .6, wA - .6, abs(fv + ragged * k)) * smoothstep(.4, -.2, fx);
            wcol = mix(wcol, wa, m);
        }
        // 2. The curtain. Water falls freely (distance grows with the square of
        // time), so its texture runs faster toward the bottom. Jets separate
        // and fill with air as they fall: darker, glassier water at the top,
        // white water lower down, with ragged edges and spray off the sides.
        if (fx > -.4 && fx < FT + 1.5) {
            float ft = sqrt(max(fx, 0.0) / FT);
            float sc = ft * 2.6 - t * 1.15;
            float jets = fbm(float2(fv * .50 + 3.1, sc * 2.0));
            float fine = fbm(float2(fv * 1.5 + 7.0, sc * 4.6 + 9.0));
            float aer = smoothstep(.05, .95, ft);
            float dens = smoothstep(.28 - .22 * aer, .62, jets * .65 + fine * .35 + aer * .28);
            float3 cc = mix(float3(.42, .55, .58), white, .40 + .55 * aer) * (.86 + .2 * fine);
            cc *= .88 + .2 * smoothstep(.3, -.2, dot(FN, SUN_XY) * sign(fv));   // the arc's sunlit side
            float sheet = smoothstep(1.0, .80, acrossC) * smoothstep(-.4, .5, fx) * smoothstep(FT + 1.5, FT - .5, fx);
            float m = sheet * mix(.80, 1.0, dens) * mix(.75, 1.0, aer);
            m = max(m, smoothstep(1.45, 1.0, acrossC) * aer * fine * .45 * smoothstep(FT + 1.5, FT * .4, fx));
            wcol = mix(wcol, cc, m * fvol);
        }
        // 3. The plunge pool, wider than the river, dark where it is deep.
        // Foam is advected by a flow out from the impact plus the current
        // downstream, with two offset phases blended (a flow map), so it
        // spreads continuously without resetting.
        float2 pr = p - poolC;
        float rr = length(pr);
        float pool = smoothstep(1.05, .88, rr / poolR + (fbm(p * .14) - .5) * .30) * smoothstep(-.5, .5, fx - FT * .6);
        if (pool > 0 || rr < poolR * 2.6) {
            float3 deepC = float3(.035, .13, .16) * (.9 + .2 * fbm(p * .2 + t * .2));
            float2 vel = (pr / max(rr, .5)) * 3.2 * exp(-rr / (poolR * .9)) + FD * 1.6;
            float ph1 = fract(t * .22), ph2 = fract(t * .22 + .5), wgt = 1 - abs(2 * ph1 - 1);
            float fo = mix(fallFoam((p - vel * ph2 * 5.0) * .32, t * .9), fallFoam((p - vel * ph1 * 5.0) * .32 + 7.3, t * .9), wgt);
            float core = exp(-rr / (poolR * .42));                          // the boil where the water lands
            float rings = fo * exp(-rr / (poolR * 1.25));
            float boil = smoothstep(.35, .75, fbm(p * .45 - float2(0, t * 1.4)));
            float cover = clamp(core * (.75 + .35 * boil) + rings * .85, 0.0, 1.0) * fvol;
            // The curtain's shadow falls on the pool away from the sun.
            float2 sp = p + SUN_XY * FT * .9;
            float su = dot(sp - FL, FD), sv = dot(sp - FL, FN);
            float shadowed = smoothstep(1.0, .7, abs(sv) / max(halfW, .5)) * smoothstep(-.5, .8, su - fallLipU(sv, FW)) * smoothstep(FT + 1, FT - .5, su - fallLipU(sv, FW));
            float3 pc = mix(deepC, white * (.88 + .1 * boil), cover) * (1 - .30 * shadowed);
            // Foam carried out of the pool stays on the river below it.
            float inRiver = smoothstep(rhw * 1.4 + 1, rhw * 1.4 - 1, dist) * (rid == friv ? 1.0 : 0.0);
            float drift = cover * inRiver * smoothstep(poolR * 2.6, poolR * 1.2, rr);
            wcol = mix(wcol, pc, max(pool, drift) * fvol);
        }
        col = mix(col, wcol, fvis);
    }
    col += float3(.55, .62, .66) * wetSand * pow(max(dot(reflect(-L, normalize(float3(n.xy * .25, 1))), float3(0, 0, 1)), 0.0), 18.0) * .35;

    if (lid >= 0 && lid < 6 && bf > .05) {
        float lev = U.ll[lid], lk = U.lk[lid];
        float thr = .16 + (1 - lev) * .84;
        float wa = lev > .001 ? smoothstep(thr - .005, thr + .005, bf) : 0.0;
        float exposed = smoothstep(.15, .17, bf) * (1 - wa);
        float c = abs(fract(fbm(p * .05) * 5) - .5);
        float3 mud = mix(float3(.40, .36, .29), float3(.60, .55, .45), smoothstep(.02, .09, c)) * (.6 + .5 * sh);
        mud = mix(mud, mud * .6, memWet);   // rings left as the level fell, drying (T-027)
        col = mix(col, mud, exposed);
        float dp = bf - thr;
        float3 shal = (lk > .5 && lk < 1.5) ? float3(.42, .40, .27) : float3(.18, .38, .40);
        float3 deep = lk > 1.5 ? float3(.06, .15, .22) : (lk > .5 ? float3(.27, .27, .17) : float3(.06, .19, .27));
        float3 lc = mix(shal, deep, smoothstep(0.0, .14, dp));
        // T-019: clear lakes absorb with depth over their muddy bed, so the
        // shallows show the bottom and the middle turns deep blue without a
        // drawn ramp. Silty (review) lakes stay opaque.
        if (lk < .5 || lk > 1.5) {
            float3 tr = exp(-float3(90, 40, 28) * max(dp, 0.0) * .55);
            lc = mud * 1.05 * tr + deep * (1 - tr);
        }
        float wv = fbm(p * .04 + float2(U.time * .10, U.time * .06));
        lc = lc * (.95 + .1 * wv) + float3(.75, .8, .85) * pow(max(wv - .6, 0.0), 2.0) * .7;
        col = mix(col, lc, wa);
    }
    if (hc < seaT) {
        float dp = max(seaT - h, 0.0), shore = (seaT - hc) * invG;   // depth; distance from the waterline
        // Water over the seabed absorbs red first, then green: the sand shows
        // through turquoise shallows and fades into blue depth (Beer–Lambert).
        // col is the lit seabed at this point, so the shallows keep its relief.
        float3 trans = exp(-float3(90, 40, 28) * dp);
        float3 deepCol = float3(.03, .16, .28);
        // Caustics: light focused by the moving surface, only in the shallows.
        // A warped cellular net, so its lines curve like real caustics.
        // Computed only where it can show (shallows) and at full detail.
        float caus = 0;
        if (U.detail < .5 && dp < .03) {
            float2 cw = (float2(fbm(p * .03 + U.time * .05), fbm(p * .03 + 4.7 - U.time * .04)) - .5) * 2.5;
            caus = smoothstep(.10, 0.0, voronoi(p * .085 + cw, U.time * .7).y) * .7;
        }
        float3 bed = col * (1 + caus * .35 * exp(-dp * 160));
        // Purgeable space (an estimate): the seabed the sea would uncover if
        // macOS purged it reads as a paler sandbar under shallow water.
        bed *= 1 + .22 * smoothstep(U.purge - .002, U.purge + .002, h) * step(U.purge, U.sea - .0005);
        float3 sc = bed * trans + deepCol * (1 - trans);
        float2 q = p * .02;
        float w1 = fbm(q + float2(U.time * .09, U.time * .035)), w2 = fbm(q * 1.9 - float2(U.time * .06, -U.time * .08));

        // Surf: crests move shoreward through depth below the tide line. Each
        // crest steepens on its shoreward face, breaks where the water is about
        // as shallow as the wave is high, and leaves white water behind it that
        // thins out. Crest n has the same height as swash n.
        // Crests take their shape from a broadly smoothed depth: swell bends
        // gradually over the seabed rather than outlining every shoal. Near the
        // shore the local depth takes over, so each crest lands on the waterline.
        // Whether a wave breaks leans on the local depth, so shoals still break,
        // with some of the smoothed depth so broken water has clean edges.
        float dT = max(tideLevel - hc, 0.0);
        float hL = 0;
        for (int i = 0; i < 8; i++) { float a8 = i * .7853982; hL += f0.sample(lin, tp + 14 * float2(cos(a8), sin(a8))).x; }
        float dS = max(tideLevel - hL / 8, 0.0);
        float ph = (mix(dT, dS, smoothstep(.002, .009, dT)) * WAVE_K + U.time * WAVE_W + warp) / 6.2831853;
        float crest = floor(ph), fr = ph - crest;
        // Every term is continuous across a crest (fr wraps 1 → 0 there): the
        // height blends into the next wave's ahead of it, and the profiles below
        // reach the same value from both sides, so crests have no stepped edges.
        float ahead = smoothstep(.8, 1.0, fr);
        float amp = mix(waveAmp(crest, p), waveAmp(crest + 1, p), ahead);
        float breakD = .028 * amp, dB = mix(dT, dS, .6);
        float crestLine = max(exp(-fr * 7.0), smoothstep(.88, 1.0, fr));   // the crest, steep on its shoreward face
        float trail = max(exp(-fr * 2.2), smoothstep(.93, 1.0, fr));       // white water left behind it
        float swell = smoothstep(breakD * 2.6, breakD, dB);           // waves grow as they feel the bottom
        float broken = smoothstep(breakD * 1.1, breakD * .7, dB);    // seaward edge of the surf zone
        // Foam from above is a sheet with round holes that open as bubbles burst:
        // cells of a warped cellular noise, so no straight cell edges show.
        float2 fw = (float2(fbm(p * .05), fbm(p * .05 + 9.1)) - .5) * 3.0;
        float lace = smoothstep(.18, .55, voronoi(p * .11 + fw + float2(0, U.time * .15), U.time * .5).x);
        float patch = mix(smoothstep(.3, .7, fbm(p * .025 + float2(crest * 3.1, crest * 1.7))),
                          smoothstep(.3, .7, fbm(p * .025 + float2((crest + 1) * 3.1, (crest + 1) * 1.7))), ahead);
        float white = broken * amp * (crestLine * mix(.55, 1.0, patch) + trail * .45 * lace * patch);
        // Unbroken swell: a smooth peaked profile, lit on the face and shaded on
        // the back, no foam yet.
        float swellSlope = -sin(6.2831853 * fr) * (.5 + .5 * cos(6.2831853 * fr)) * swell * (1 - broken) * amp;
        float3 wn3 = normalize(float3((w1 - .5) * .6, (w2 - .5) * .6 + swellSlope * .8, 1));
        sc *= 1 + swellSlope * .12;
        if (U.detail < .5) sc += pow(max(dot(reflect(-L, wn3), float3(0, 0, 1)), 0.0), 60.0) * .32;   // sun glint
        sc += float3(.50, .60, .70) * .05 * smoothstep(.0, .03, dp);                // sky
        sc *= .93 + .10 * w1;

        // Swash: the sheet of water on the beach is thin and clear; its leading
        // edge is frothy while it runs up and breaks into lace as it drains.
        float uprush = 1 - smoothstep(UPRUSH * .7, UPRUSH * 1.4, wf);
        float edge = smoothstep(7.0, 0.0, shore);
        float froth = edge * mix(lace * .7, 1.0, uprush) * smoothstep(.25, .6, fbm(p * .12 + float2(U.time * .4, 0)));
        float foam = clamp(white + froth * .9, 0.0, 1.0);
        float3 foamCol = float3(.93, .96, .96) * (.92 + .08 * w2);
        sc = mix(sc, foamCol, foam * .78);
        col = mix(col, sc, smoothstep(0.0, .8, shore));
    } else {
        // The last run-up's line of foam on the sand.
        col = mix(col, float3(.90, .92, .90), mark * .55 * smoothstep(.2, .6, fbm(p * .2)));
    }
    // The waterfall's mist: spray rising off the pool and carried away
    // downstream by a light breeze, billowing (two drifting layers, warped)
    // and thinning with distance. Close up only, and only with water falling.
    if (hasFall && fvis > 0 && fvol > 0) {
        float t = U.time;
        float2 mr = p - (poolC + FD * FW * .25);
        float mAlong = dot(mr, FD), mAcross = dot(mr, FN);
        float sA = FW * .85, sDown = FW * 2.6, sUp = FW * .7;
        float env = exp(-(mAcross * mAcross) / (sA * sA) - (mAlong > 0 ? mAlong * mAlong / (sDown * sDown) : mAlong * mAlong / (sUp * sUp)));
        if (env > .01) {
            float2 wind = FD * 3.4 + FN * 1.1;
            float2 warpM = float2(fbm(p * .04 + t * .07), fbm(p * .04 + 5.2 - t * .05)) - .5;
            float b1 = fbm((p - wind * t) * .085 + warpM * 2.2);
            float b2 = fbm((p - wind * t * 1.7) * .19 + 3.3);
            float billow = smoothstep(.30, .78, b1 * .65 + b2 * .35);
            float mist = env * billow * .52 * fvol * fvis;
            col = mix(col, float3(.90, .93, .95) * (.82 + .2 * sh), mist);
        }
    }
    // T-023: shadows of high, sparse clouds drifting slowly across land and
    // water (about 1% of the map's width a second). Offset toward the sun,
    // as a cloud's shadow falls away from it. Soft-edged and light, so they
    // read as weather and never hide what is underneath.
    if (U.clouds > 0) {
        float2 q = (p + SUN_XY * 60) * .0021 + float2(U.time * .022, U.time * .006);
        float cover = fbm(q) * .65 + fbm(q * 2.3 + 7.1) * .35;
        col *= 1 - U.clouds * .20 * smoothstep(.56, .78, cover);
    }
    return col;
}

fragment float4 shade(VOut in [[stage_in]], constant Uniforms& U [[buffer(0)]],
                      texture2d<float> f0 [[texture(0)]], texture2d<float> fA [[texture(1)]], texture2d<float> fB [[texture(2)]],
                      texture2d<float> wetTex [[texture(3)]], texture2d<float> litTex [[texture(4)]]) {
    float2 p = U.origin + in.position.xy * U.scale;        // stage coordinates
    float3 col = surface(p, U.scale, U, f0, fA, fB, wetTex, litTex);
    float2 uv = p / float2(1440, 1080);
    col *= .86 + .16 * smoothstep(1.25, .35, length(uv - float2(.42, .45)));
    return float4(pow(col, float3(.96)), 1);
}

// ------------------------------------------------------------- the 3D map ----
// ADR-0003. The ground is a grid displaced by the baked height, seen through a
// perspective camera (MapCamera.swift). Its colour is surface() above, so the
// 3D map and the top-down one agree on everything the ground shows.
// COUPLED: Camera3D is written by TerrainRenderer.draw3D as a flat struct in
// exactly this layout (MapCamera.gpu).
struct Camera3D {
    float4x4 viewProj;
    float4 eye;           // camera position; w = world units per height unit
    float4 grid;          // centre (stage x, y), reach, power: see MapCamera.gridReach
    uint gridW, gridH;
    float fog;            // aerial perspective: haze per world unit
    float pad;
    // The sun's view of the trees, for their shadows (TerrainRenderer.drawTrees):
    // world → shadow map, and x: strength (0 none), y: one texel in the map's uv.
    float4x4 sunViewProj;
    float4 shadow;
};
// Soft shadow of the trees at a world point: 0 lit … 1 fully shaded. A few
// taps around the point (percentage closer filtering) so edges are soft.
static float treeShadow(float3 w, constant Camera3D& C, depth2d<float> sm) {
    if (C.shadow.x <= 0) return 0;
    constexpr sampler cmp(coord::normalized, filter::linear, address::clamp_to_edge, compare_func::less);
    float4 l = C.sunViewProj * float4(w, 1);
    float3 s = l.xyz / l.w;
    float2 uv = float2(s.x * .5 + .5, .5 - s.y * .5);
    if (any(uv < 0) || any(uv > 1)) return 0;
    // Four filtered taps (each already blends 2×2): soft edges at a third of the cost of nine.
    float lit = 0, k = C.shadow.y * 1.2;
    for (int i = 0; i < 4; i++) lit += sm.sample_compare(cmp, uv + float2((i & 1) ? k : -k, (i & 2) ? k : -k), s.z - .0015);
    return (1 - lit / 4) * C.shadow.x;
}
struct V3Out { float4 position [[position]]; float2 p; float3 world; };

// The water stands level: ground below the sea is drawn at the sea's surface,
// so the sea is a plane meeting the shore, not a hollow.
vertex V3Out terrainVertex(uint vid [[vertex_id]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]],
                           texture2d<float> f0 [[texture(0)]], texture2d<float> fA [[texture(1)]], texture2d<float> fB [[texture(2)]]) {
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    uint i = vid % C.gridW, j = vid / C.gridW;
    float2 g = float2(i, j) / float2(C.gridW - 1, C.gridH - 1) * 2 - 1;      // -1 … 1
    float2 p = C.grid.xy + C.grid.z * sign(g) * pow(abs(g), C.grid.w);
    // Lock each point to a fixed lattice on the ground, as fine as the grid
    // is there (a power of two, so neighbours agree): as the camera moves the
    // points stay where they are instead of sliding over the hills, which made
    // outlines wobble while zooming.
    float2 local = C.grid.z * C.grid.w * pow(max(abs(g), float2(1.0 / float(C.gridW))), C.grid.w - 1) * 2 / float(C.gridW - 1);
    float2 snap = exp2(ceil(log2(max(local, float2(.25)))));
    p = round(p / snap) * snap;
    float2 tp = (p - FIELD_ORIGIN) * .5;
    float h = f0.sample(lin, tp, level(0)).x;
    // Where the ground is very steep, average it a little: a sheer step
    // sampled by the grid otherwise makes spikes (the waterfall's cliff is its
    // own geometry; this only rounds the gorge walls).
    float e1 = f0.sample(lin, tp + float2(1.5, 0), level(0)).x, e2 = f0.sample(lin, tp - float2(1.5, 0), level(0)).x;
    float e3 = f0.sample(lin, tp + float2(0, 1.5), level(0)).x, e4 = f0.sample(lin, tp - float2(0, 1.5), level(0)).x;
    float steepV = smoothstep(.02, .06, max(abs(e1 - e2), abs(e3 - e4)));
    h = mix(h, (h * 2 + e1 + e2 + e3 + e4) / 6, steepV);
    float4 fa = fA.sample(lin, tp, level(0));
    float riverDist = fa.x;
    float rough = U.mode[1] * smoothstep(.31, .36, h) * smoothstep(4.0, 14.0, riverDist) * (1 - steepV);
    // A lake's water lies level: where the lake covers the ground, the surface
    // is drawn at the height of its shore (the basin is cut b·0.03 deep in
    // buildField, and the shore is where b reaches the level's threshold), so
    // the water is flat instead of following the bowl of its bed. It drops
    // with the lake's level as it drains.
    {
        constexpr sampler nea(filter::nearest, address::clamp_to_edge, coord::pixel);
        int code = int(round(fB.sample(nea, tp, level(0)).x)), lid = code / 64 - 1;
        if (lid >= 0 && lid < 6 && U.ll[lid] > .001) {
            float thr = .16 + (1 - U.ll[lid]) * .84, bf = fa.y;
            if (bf > thr) { h += (bf - thr) * .03; rough = 0; }
        }
    }
    if (rough > 0 && h > U.sea) h += groundDetail(p, rough);
    V3Out o;
    o.world = float3(p.x, (max(h, U.sea) - .30) * C.eye.w, p.y);
    o.position = C.viewProj * float4(o.world, 1);
    o.p = p;
    return o;
}

// Distant ground fades into the air's blue-grey (aerial perspective), so
// the land reads as deep without a drawn horizon line.
constant float3 HAZE = float3(.66, .74, .82);

fragment float4 shade3D(V3Out in [[stage_in]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]],
                        texture2d<float> f0 [[texture(0)]], texture2d<float> fA [[texture(1)]], texture2d<float> fB [[texture(2)]],
                        texture2d<float> wetTex [[texture(3)]], texture2d<float> litTex [[texture(4)]], depth2d<float> sm [[texture(5)]]) {
    float px = max(length(fwidth(in.p)), 1e-3);
    float3 col = surface(in.p, px, U, f0, fA, fB, wetTex, litTex);
    // Steep faces are rock, textured on the face itself (not stretched down it
    // from above): layers along the height, cracks, ledges, darker where wet
    // and moss on the ledges, lit by the face's true direction so cliffs and
    // gorge walls have depth.
    float3 ng = normalize(cross(dfdy(in.world), dfdx(in.world)));
    if (ng.y < 0) ng = -ng;
    float steep = smoothstep(.62, .30, ng.y);
    if (steep > 0) {
        float2 hdir = normalize(float2(ng.z, -ng.x) + float2(1e-4, 0));
        float along = dot(in.world.xz, hdir), up = in.world.y;
        float strata = .5 + .5 * sin(up * .85 + fbm(float2(along * .07, up * .05)) * 4.0);
        float cracks = smoothstep(.66, .86, fbm(float2(along * .32, up * .10)));
        float grain = fbm(float2(along * .55, up * .55));
        float3 rock = float3(.43, .41, .38) * (.62 + .30 * strata) * (1 - .45 * cracks) * (.82 + .32 * grain);
        float3 Lw = normalize(float3(-0.55, 0.62, -0.6));
        // Sunlit where it faces the sun; in shade still clearly seen by the
        // sky's light (a shaded cliff is grey, not black).
        rock *= .58 + .62 * clamp(dot(ng, Lw), 0.0, 1.0) + .10 * (1 - ng.y);
        // Ledges catch moss; damp streaks run down where water seeps.
        float ledge = smoothstep(.75, .95, strata) * smoothstep(.45, .7, fbm(float2(along * .2, up * .3) + 5.0));
        rock = mix(rock, float3(.16, .24, .11) * (.5 + .6 * clamp(dot(ng, Lw), 0.0, 1.0)), ledge * .6);
        rock *= 1 - .30 * smoothstep(.55, .78, fbm(float2(along * .5, up * .03) + 9.0));
        // The waterfall's face stays stained dark and wet where the water ran,
        // and darker still while it runs.
        if (U.fall[4] > 0) {
            float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]);
            float fv = dot(in.p - L, float2(-D.y, D.x)), fu = dot(in.p - L, D);
            float stain = smoothstep(U.fall[10] * 2.2, U.fall[10] * 1.1, abs(fv)) * smoothstep(-2.0, 1.0, fu) * smoothstep(U.fall[5] + 3.0, U.fall[5], fu);
            rock *= 1 - stain * mix(.30, .45, fallVolume(U)) * (.8 + .4 * fbm(float2(fv * .4, in.world.y * .1)));
        }
        col = mix(col, rock, steep * .9);
    }
    // The waterfall's cliff reads by contrast, wet or dry: the lip's edge
    // catches the light, the foot of the face and the pool's basin lie in deep
    // shade under it, and the dry bed above is paler than the damp face.
    if (U.fall[4] > 0) {
        float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]);
        float fv = dot(in.p - L, float2(-D.y, D.x)), fu = dot(in.p - L, D) - fallLipU(fv, U.fall[4]);
        float band = smoothstep(U.fall[4] * 2.6, U.fall[4] * 1.4, abs(fv));
        float T = U.fall[5], R = U.fall[11];
        float lipEdge = smoothstep(-2.5, -.6, fu) * smoothstep(.8, -.1, fu);
        float foot = smoothstep(T * .25, T * .75, fu) * smoothstep(T + R * .9, T * .9, fu);
        col *= 1 + .28 * lipEdge * band;
        col *= 1 - .42 * foot * band;
        col = mix(col, col * float3(1.10, 1.08, 1.02), smoothstep(-1.0, -6.0, fu) * smoothstep(-14.0, -6.0, fu) * band * (1 - fallVolume(U)));
    }
    // Trees' shadows on the ground: cooler and darker, not black (skylight fills them).
    col *= mix(float3(1), float3(.52, .56, .64), treeShadow(in.world, C, sm));
    // Seen at a slant the land gets more skylight than from straight above:
    // a little brighter and warmer, so close views are not dull.
    col = col * float3(1.12, 1.11, 1.04) + float3(.012, .012, .008);
    float d = length(in.world - C.eye.xyz);
    col = mix(col, HAZE, 1 - exp(-d * C.fog));
    return float4(pow(col, float3(.96)), 1);
}

// The sky behind the land: haze at the horizon deepening to blue overhead.
fragment float4 sky3D(VOut in [[stage_in]]) {
    float up = clamp(1 - in.uv.y * 1.6, 0.0, 1.0);
    float3 c = mix(HAZE, float3(.36, .52, .72), smoothstep(.0, 1.0, 1 - in.uv.y));
    return float4(pow(c, float3(.96)), 1) * (.98 + .02 * up);
}

// ------------------------------------------------------- 3D river water ----
// ADR-0003. Each river on land is a strip of water at its level
// (riverLevel), a little wider than its channel, so the shoreline is wherever
// the water meets the banks (the depth test). Clear over shallow gravel at the
// edges, deepening in the middle; its surface reflects the sky more at a
// slant (Fresnel) and catches the sun; ripples run downstream at the river's
// speed. It follows the data like the painted river did: the drying front,
// a new river filling, a thinning tributary, silty review water.
// COUPLED: TerrainRenderer.riverVertices writes RibbonIn in this layout.
// pad: the river's own length (where its extension into the next river begins), 0 if none.
struct RibbonIn { float2 p; float river; float rt; float across; float along; float2 tang; float hw; float pad; };
struct ROut { float4 position [[position]]; float2 p; float3 world; float river; float rt; float across; float along; float2 tang; float hw; float pad; };

vertex ROut riverVertex(uint vid [[vertex_id]], const device RibbonIn* v [[buffer(2)]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    RibbonIn r = v[vid];
    ROut o;
    o.world = float3(r.p.x, (riverLevelAt(r.p, U) - .30) * C.eye.w + .12, r.p.y);
    o.position = C.viewProj * float4(o.world, 1);
    o.p = r.p; o.river = r.river; o.rt = r.rt; o.across = r.across; o.along = r.along; o.tang = r.tang; o.hw = r.hw; o.pad = r.pad;
    return o;
}

// The river's surface pattern at an advected point: ripples stretched along
// the current (T), finer chop across it (N).
static float riverH(float2 q, float2 T, float2 N, int rid) {
    float a = dot(q, T), c = dot(q, N);
    // Broad, soft undulations from gradient noise (value noise showed its
    // grid as tiles on calm water); fine detail here reads as marbling.
    return fbmG(float2(a * .035, c * .10) + float(rid) * 3.1, 3) * .85 + fbmG(float2(a * .08, c * .16) + 7.0, 2) * .15;
}
// Long thin lines of foam and bubbles along the current.
static float riverFoamLines(float2 q, float2 T, float2 N, int rid) {
    return smoothstep(.76, .80, fbm(float2(dot(q, N) * .35, dot(q, T) * .014) + float(rid) * 1.7));
}

fragment float4 riverFragment(ROut in [[stage_in]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]],
                              texture2d<float> f0 [[texture(0)]], texture2d<float> litTex [[texture(4)]]) {
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    int rid = int(in.river + .5);
    if (rid < 0 || rid >= 40) discard_fragment();
    float kind = U.rk[rid];
    if (kind > 1.5) discard_fragment();                                       // a protected lake's outlet runs dry
    if (in.rt < U.rf[rid]) discard_fragment();                                // above the drying front
    if (U.rn[rid] < 1 && in.rt > U.rn[rid]) discard_fragment();               // a new river not yet arrived
    float ac = abs(in.across);
    float widthNow = U.rs[rid];
    if (ac > widthNow) discard_fragment();                                    // a tributary thinning as its sources dry
    float dSea = length(in.p - SEA_C) / SEA_R;
    float land = smoothstep(1.0, 1.06, dSea);
    if (land <= 0) discard_fragment();
    float h = f0.sample(lin, (in.p - FIELD_ORIGIN) * .5).x;
    float lvl = riverLevelAt(in.p, U);
    float depthW = lvl - h;
    if (depthW <= 0) discard_fragment();
    float t = U.time;
    float2 T = normalize(in.tang), N = float2(-T.y, T.x);
    float side = in.across >= 0 ? 1.0 : -1.0;
    // The current: fastest mid-stream, slowing toward the banks and curling
    // back a little right at the edge (a back-eddy), a little faster where
    // the river is narrow. Stage units a second.
    float spd = U.rq[rid];
    // Below the waterfall the water leaves the pool fast and churned, and
    // calms over a long stretch downstream.
    float rush = 0;
    if (U.fall[4] > 0 && rid == int(U.fall[8] + .5)) {
        float2 FL = float2(U.fall[0], U.fall[1]), FD = float2(U.fall[2], U.fall[3]);
        float u = dot(in.p - FL, FD) - (U.fall[5] + U.fall[11] * 1.1);
        rush = smoothstep(-U.fall[11] * .6, 0.0, u) * exp(-max(u, 0.0) / 70.0) * fallVolume(U);
        spd *= 1 + 2.0 * rush;
    }
    float2 vel = T * spd * (1 - 1.12 * ac * ac) + N * side * spd * .10 * smoothstep(.7, 1.0, ac) * sin(dot(in.p, T) * .15 + t * .4);
    // Flow map: the surface is a pattern carried by the current. Two copies,
    // half a cycle apart, each drifting with the water and reset in turn while
    // the other shows, so the water moves on forever without stretching. The
    // cycle's start varies over the river, so no pulse shows.
    float cycle = 2.6;
    float off = fbm(in.p * .045) * 2.0;
    float ph1 = fract(t / cycle + off), ph2 = fract(t / cycle + off + .5);
    float wB = abs(2 * ph1 - 1);                      // weight of the second copy
    float2 q1 = in.p - vel * ph1 * cycle, q2 = in.p - vel * ph2 * cycle + 17.3;
    // The surface: ripples stretched along the current, finer chop across it.
    float e = .5;
    float h1 = riverH(q1, T, N, rid), h2 = riverH(q2, T, N, rid);
    float2 g1 = float2(riverH(q1 + float2(e, 0), T, N, rid) - h1, riverH(q1 + float2(0, e), T, N, rid) - h1);
    float2 g2 = float2(riverH(q2 + float2(e, 0), T, N, rid) - h2, riverH(q2 + float2(0, e), T, N, rid) - h2);
    float2 g = mix(g1, g2, wB) / e;
    // Gentle: seen from above a river is mostly its colour with a soft sheen.
    float calm = 1.0, lipStreak = 0;
    if (U.fall[4] > 0 && rid == int(U.fall[8] + .5)) {
        // The last stretch before the waterfall speeds up and goes glassy:
        // ripples flatten, and long bright streaks draw out along the current.
        float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]);
        float u = dot(in.p - L, D);
        float near = smoothstep(-U.fall[4] * 4.0, -1.0, u) * step(u, .5);
        calm = 1 - .8 * near;
        lipStreak = near * smoothstep(.55, .85, fbmG(float2(dot(in.p, float2(-D.y, D.x)) * .9, u * .05 - t * .8), 3));
    }
    float3 n = normalize(float3(-g.x * .12 * calm * (1 + 2.5 * rush), 1, -g.y * .12 * calm * (1 + 2.5 * rush)));
    float3 V = normalize(C.eye.xyz - in.world);
    float3 Lw = normalize(float3(-0.55, 0.62, -0.6));
    // Clear water absorbs red first, then green (Beer–Lambert): gravel at the
    // edges, the water's own colour in the middle. Silty water stays opaque.
    float4 bake = litTex.sample(lin, (in.p - FIELD_ORIGIN) * .25);
    float3 bedC = float3(.50, .47, .40) * (.65 + .35 * bake.x) * (.85 + .25 * fbm(in.p * .35));
    // Deeper than it looks from the banks: only the shallow margins show the bed.
    float3 tr = exp(-float3(90, 40, 28) * depthW * 15.0);
    float3 deepC = kind > .5 ? float3(.31, .30, .19) : float3(.040, .150, .128);
    float3 body = kind > .5 ? mix(deepC, bedC * .8, tr.g * .25) : bedC * tr + deepC * (1 - tr);
    // Reflection of the sky, more at a slant (Fresnel): blue overhead, haze at
    // the horizon, and soft white where a cloud would be reflected.
    float fres = .02 + .98 * pow(1 - max(dot(n, V), 0.0), 5.0);
    float3 R = reflect(-V, n);
    float3 sky = mix(HAZE, float3(.40, .56, .76), smoothstep(.0, .6, R.y));
    float cloud = smoothstep(.55, .85, fbm(R.xz / max(R.y, .15) * .8 + float2(t * .006, 0)));
    sky = mix(sky, float3(.86, .89, .92), cloud * .35);
    // Banks and trees darken what the water reflects near the edges.
    float3 col = mix(body, sky * mix(.80, .45, smoothstep(.55, 1.0, ac)), fres * .38);
    col += float3(1.0, .97, .9) * pow(max(dot(reflect(-Lw, n), V), 0.0), 300.0) * .22;
    col += float3(.20, .26, .26) * lipStreak * .6;
    // Lines of foam and bubbles where the current gathers them: long, thin,
    // following the flow and drifting with it (same two copies).
    // Only where the water runs fast; slow reaches stay smooth.
    float foamLines = mix(riverFoamLines(q1, T, N, rid), riverFoamLines(q2, T, N, rid), wB) * .16 * smoothstep(24.0, 40.0, spd) * (1 - ac * .6);
    // Churned white water and drifting foam where it rushes out of the pool.
    if (rush > .01) {
        float w1 = smoothstep(.50, .78, fbmG(float2(dot(q1, N) * .25, dot(q1, T) * .06), 4) * .5 + .5);
        float w2 = smoothstep(.50, .78, fbmG(float2(dot(q2, N) * .25, dot(q2, T) * .06) + 3.3, 4) * .5 + .5);
        foamLines = max(foamLines, mix(w1, w2, wB) * rush * .75 * (1 - ac * .4));
    }
    // Where streams meet: more of them, patchy, carried away downstream.
    float meet = U.rc[rid] * exp(-in.along / min(in.hw * 2.5, 18.0)) * smoothstep(.9, .2, ac);
    // Soft patches of bubbles, not a net of lines.
    float blobs = mix(smoothstep(.62, .80, fbm(q1 * .22 + 3.0)), smoothstep(.62, .80, fbm(q2 * .22 + 3.0)), wB);
    col = mix(col, float3(.80, .85, .85), clamp(foamLines + meet * blobs * .35, 0.0, 1.0));
    // Below the waterfall: the plunge pool churns white where the water lands,
    // foam spreads out from there on the flow map and drifts off downstream.
    if (U.fall[4] > 0 && rid == int(U.fall[8] + .5)) {
        float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]);
        float R = U.fall[11], T = U.fall[5];
        float vol = smoothstep(.015, -.015, U.rf[rid] - U.fall[7]);
        float2 pc = L + D * (T + R * .55);
        float2 pr = in.p - pc;
        // Ragged, not round: the distance from where the water lands is
        // warped by noise around it (lobes and streams of foam), and slowly
        // churns.
        float pa = atan2(pr.y, pr.x);
        float warpF = fbmG(float2(cos(pa), sin(pa)) * 2.2 + float2(t * .05, 0), 4) * .55 + fbmG(in.p * .18 + t * .1, 3) * .30;
        float rr = length(pr) * (1 + warpF);
        float2 push = pr / max(rr, .5) * 3.0 * exp(-rr / (R * .9)) + D * 1.4;
        float2 a1 = in.p - push * ph1 * cycle, a2 = in.p - push * ph2 * cycle + 7.3;
        // Soft, irregular patches of foam with finer bubbles in them (a
        // cellular noise showed its cells as a honeycomb at this size).
        float fo1 = smoothstep(.48, .72, fbmG(a1 * .16, 4) * .5 + .5) * (.75 + .25 * fbmG(a1 * .9, 2));
        float fo2 = smoothstep(.48, .72, fbmG(a2 * .16 + 3.7, 4) * .5 + .5) * (.75 + .25 * fbmG(a2 * .9 + 1.3, 2));
        float fo = mix(fo1, fo2, wB);
        float boil = smoothstep(.35, .75, fbm(in.p * .45 - float2(0, t * 1.3)));
        float core = exp(-rr / (R * .40));
        float trail = smoothstep(-R, R * .5, dot(pr, D)) * exp(-max(dot(pr, D), 0.0) / (R * 4.0)) * fo * .55;
        // Only below the fall: none of it creeps back up over the lip.
        float below = smoothstep(T * .45, T * .85, dot(in.p - L, D));
        float cover = clamp(core * (.70 + .40 * boil) + fo * exp(-rr / (R * 1.2)) * .85 + trail, 0.0, 1.0) * vol * below;
        col = mix(col, float3(.90, .93, .93) * (.85 + .15 * boil), cover);
    }
    // The waterline: a thin lap of lighter water that comes and goes.
    float lap = smoothstep(.0002, .0006, depthW) * smoothstep(.0015, .0007, depthW);
    col = mix(col, float3(.62, .68, .66), lap * (.15 + .15 * sin(t * 1.6 + dot(in.p, N) * .9 + fbm(in.p * .3) * 6.0)));
    float startFade = 1.0, endFade = 1.0;   // overlaps are drawn once (depth test)
    float alpha = smoothstep(0.0, .0016, depthW) * land * startFade * endFade;
    if (alpha < .02) discard_fragment();
    float d = length(in.world - C.eye.xyz);
    col = mix(col, HAZE, 1 - exp(-d * C.fog));
    return float4(pow(col, float3(.96)), alpha);
}

// ---------------------------------------------------------------- trees ----
// ADR-0003 step 3. Close up, the forest is individual trees. A compute pass
// scatters candidate trees on a jittered grid locked to the ground (so they
// do not swim as the camera moves) around the camera's target and keeps those
// where the ground is forest. Each tree is drawn as leaf clusters: small
// cards spread through the crown's volume in its species' shape, each cut out
// in code as a clump of leaves (or, for conifers, tufts of needles), facing
// the viewer. The crowns are lit as soft volumes, glow a little with the sun
// behind them, and cast real shadows through a shadow map drawn from the sun.
// All procedural; nothing from elsewhere.
// COUPLED: TerrainRenderer (placeTrees params, TREE_CARDS, the shadow pass)
// uses the layouts and counts below.
// clear: the waterfall's lip (x, y) and pool (x, y), and how far trees keep
// back from them (stage units); a radius of 0 means no waterfall.
struct TreeParams { float2 centre; float cell; uint side; float sea; float snowLo; float fade; float clearR; float4 clear; };
struct Tree { float4 posSize; float4 tint; };     // stage x, y, ground height, size (0: none); tone, species/4, lean x, lean y

// Only cells that hold a tree are written, packed at the front of `out`;
// count[1] (the indirect draw's instance count) says how many.
kernel void placeTrees(device Tree* out [[buffer(0)]], constant TreeParams& T [[buffer(1)]], device atomic_uint* count [[buffer(2)]],
                       texture2d<float> f0 [[texture(0)]], texture2d<float> fA [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= T.side || gid.y >= T.side) return;
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    float2 cellId = floor(T.centre / T.cell) + float2(gid) - float(T.side / 2);
    float2 jit = float2(vhash(cellId), vhash(cellId + 19.7)) - .5;
    float2 p = (cellId + .5 + jit * .85) * T.cell;
    float2 tp = (p - FIELD_ORIGIN) * .5;
    float h = f0.sample(lin, tp, level(0)).x;
    float4 a = fA.sample(lin, tp, level(0));
    float hx = f0.sample(lin, tp + float2(1, 0), level(0)).x - f0.sample(lin, tp - float2(1, 0), level(0)).x;
    float hy = f0.sample(lin, tp + float2(0, 1), level(0)).x - f0.sample(lin, tp - float2(0, 1), level(0)).x;
    float slope = length(float2(hx, hy)) * 70;
    float det = fbm(p * 0.07);
    // COUPLED with surface(): the same forest rule as its close-up canopy.
    float forest = smoothstep(.335, .43, h) * smoothstep(.15, .65, det + .25);
    forest *= woodsCover(p, slope);
    forest *= 1 - smoothstep(T.snowLo - .10, T.snowLo - .02, h);
    forest *= 1 - smoothstep(2.6, 3.4, slope);                              // only sheer rock is bare
    float nearWater = a.x - a.w * 1.5;
    float notInWater = a.y < .12 ? 1.0 : 0.0;
    // Forest to the water: valley sides are wooded down to a narrow bank.
    float bankWood = smoothstep(1.2, 3.0, nearWater) * smoothstep(.31, .34, h) * .85;
    forest = max(forest * smoothstep(1.2, 3.0, nearWater), bankWood * smoothstep(.15, .65, det + .35) * woodsCover(p, slope)) * notInWater;
    // Fade by real distance from the view's centre (not the cell index, which
    // stepped as the patch moved and made the edge trees pop).
    float edge = 1 - smoothstep(.62, .92, length(p - T.centre) / (float(T.side) * T.cell * .5));
    float density = smoothstep(.05, .55, forest);
    float clusters = smoothstep(.58, .78, fbm(p * .045 + 21.0));
    float open = smoothstep(.31, .34, h) * (1 - smoothstep(.6, 1.0, slope)) * (1 - forest) * clusters * .30 * notInWater;
    // An open, spray-soaked space round the waterfall: no trees on its face
    // or by its pool, thinning back into the woods.
    if (T.clearR > 0) {
        // The cliff across the valley (from just above the lip to the pool,
        // a few curtain widths each side) and round the pool.
        float2 L = T.clear.xy, P = T.clear.zw, D = normalize(P - L), N = float2(-D.y, D.x);
        float u = dot(p - L, D), v = dot(p - L, N), reach = length(P - L);
        float face = smoothstep(-4.0, -1.0, u) * smoothstep(reach + 2.0, reach - 2.0, u) * smoothstep(T.clearR * 2.4, T.clearR * 1.8, abs(v));
        float pool = 1 - smoothstep(T.clearR * .8, T.clearR * 1.3, length(p - P));
        // The river below the pool runs through open, bouldery ground for a
        // stretch, so the pool can be seen from downstream.
        float du = dot(p - P, D), dv = dot(p - P, N);
        // Long enough to reach a viewer standing well downstream.
        float corridor = smoothstep(-2.0, 4.0, du) * smoothstep(110.0, 70.0, du) * smoothstep(T.clearR * 1.5, T.clearR * .8, abs(dv));
        float clearing = 1 - max(max(face, pool), corridor);
        density *= clearing; open *= clearing;
    }
    float keep = step(vhash(cellId + 3.3), max(density, open)) * edge * T.fade;
    float shrub = density > 0 ? smoothstep(.55, .15, forest) : 1.0;
    // Species grow in stands with mixed edges; conifers higher up; birch and
    // poplar by the water; the odd old giant. 0 broadleaf, 1 columnar,
    // 2 conifer, 3 birch, 4 old giant.
    float r = vhash(cellId + 8.8);
    float stand = fbm(p * .018 + 5.0) * .75 + vhash(cellId + 4.4) * .25;
    float high = smoothstep(.44, .53, h);
    float wet = smoothstep(14.0, 4.0, nearWater);
    float type;
    if (r < .05 && shrub < .5) type = 4;
    else if (vhash(cellId + 1.1) < high * .92 + .06) type = 2;
    else if (wet > .5 && r < .6) type = r < .3 ? 3 : 1;
    else type = stand < .40 ? 3 : (stand < .62 ? 0 : (stand < .72 ? 1 : 0));
    float typeSize = type == 4 ? 1.75 : (type == 0 ? 1.15 : (type == 3 ? .85 : 1.0));
    float size = keep * T.cell * (1.0 + .7 * vhash(cellId + 5.1) * vhash(cellId + 2.2)) * typeSize * mix(1.0, .45, shrub);
    float tone = vhash(cellId + 11.4) * .6 + fbm(p * .05 + 3.0) * .4;
    if (size <= 0) return;
    uint slot = atomic_fetch_add_explicit(&count[1], 1, memory_order_relaxed);
    out[slot] = Tree{ float4(p, max(h, T.sea), size), float4(tone, type / 4, jit.x * .22, jit.y * .22) };
}

constant uint TREE_CARDS = 22;
constant uint TREE_VERTS = TREE_CARDS * 6 + 6;        // the leaf cards, then the trunk

// A tree's crown: its centre height, its half width and half height (in tree
// sizes), and whether its foliage is needles.
struct CrownShape { float centreY; float rx; float ry; bool needles; };
static CrownShape crownShape(int type, float seed) {
    float v = .9 + .2 * fract(seed * .61);
    if (type == 1) return { 1.45 * v, .26, 1.05 * v, false };           // columnar
    if (type == 2) return { 1.15 * v, .40, 1.00 * v, true };            // conifer
    if (type == 3) return { 1.05 * v, .36, .62 * v, false };            // birch
    if (type == 4) return { .95 * v, .82, .62 * v, false };             // old giant
    return { .80 * v, .66, .52 * v, false };                            // broadleaf
}

// One leaf card: where it sits in the crown, its size, and the corner this
// vertex is. Cards face the viewer (or the sun, for the shadow pass), each
// turned to its own angle. Returns the world position.
struct Card { float3 world; float2 uv; float3 crownN; float depthIn; float up; float seed; bool trunk; };
static Card treeCard(uint vid, uint iid, Tree tr, float vscale, float3 facing) {
    Card o;
    float size = tr.posSize.w;
    float seed = tr.tint.x * 37.0 + vhash(floor(tr.posSize.xy * 4.0)) * 17.0;      // the tree's own, whatever its slot
    int type = int(round(tr.tint.y * 4));
    CrownShape cs = crownShape(type, seed);
    float3 base = float3(tr.posSize.x, (tr.posSize.z - .30) * vscale, tr.posSize.y);
    float3 lean = float3(tr.tint.z, 0, tr.tint.w);
    uint card = vid / 6, c = vid % 6;
    float2 corner = (float2[6]){ float2(-1, -1), float2(-1, 1), float2(1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) }[c];
    float3 up = float3(0, 1, 0);
    float3 right = normalize(cross(up, facing)); float3 vup = cross(facing, right);
    if (card == TREE_CARDS) {
        // The trunk: a thin upright card from the ground into the crown.
        float w = size * (type == 4 ? .07 : .045);
        float top = size * cs.centreY * .9;
        o.world = base + right * corner.x * w + up * (corner.y * .5 + .5) * top + lean * top * .5;
        o.uv = corner; o.crownN = -facing; o.depthIn = 1; o.up = 0; o.seed = seed; o.trunk = true;
        return o;
    }
    // Spread through the volume: a Fibonacci sphere, pushed outward (leaves
    // gather at the surface), jittered per tree.
    float k = (float(card) + .5) / float(TREE_CARDS);
    float yy = 1 - 2 * k, rr = sqrt(max(0.0, 1 - yy * yy));
    float th = float(card) * 2.39996 + seed;
    float3 d = float3(cos(th) * rr, yy, sin(th) * rr);
    d += (float3(vhash(float2(seed, card)), vhash(float2(card, seed)), vhash(float2(seed + card, 3.1))) - .5) * .5;
    d = normalize(d);
    float out1 = .55 + .45 * vhash(float2(seed * 1.7, card));
    float3 local;
    if (cs.needles) {
        // Conifer: a cone, wide low and narrow at the top.
        float t = d.y * .5 + .5;
        local = float3(d.x * cs.rx * (1.08 - t) * 1.6, (t * 2 - 1) * cs.ry, d.z * cs.rx * (1.08 - t) * 1.6) * out1;
    } else {
        local = float3(d.x * cs.rx, d.y * cs.ry, d.z * cs.rx) * out1;
        local.xz *= 1 + .18 * sin(th * 3.0 + seed);                     // lobes
    }
    float3 centre = base + float3(0, cs.centreY * size, 0) + lean * cs.centreY * size;
    float cardSize = size * (cs.needles ? .34 : .41) * (.8 + .4 * vhash(float2(card, seed * 2.3)));
    float rot = vhash(float2(seed, card * 1.3)) * 6.2831853;
    float2 rc = float2(corner.x * cos(rot) - corner.y * sin(rot), corner.x * sin(rot) + corner.y * cos(rot));
    o.world = centre + local * size + (right * rc.x + vup * rc.y) * cardSize;
    o.uv = corner;
    o.crownN = normalize(local / float3(cs.rx, cs.ry, cs.rx) + float3(0, .25, 0));
    o.depthIn = out1; o.up = d.y * .5 + .5; o.seed = seed + float(card) * 3.7; o.trunk = false;
    return o;
}

// A clump of leaves on a card, cut out in code: a ragged rounded clump made of
// leaf-sized cells, or for conifers a tuft of fine needles. 0 outside, 1 leaf.
static float leafMask(float2 uv, float seed, bool needles, thread float& vein) {
    float r = length(uv);
    float edge = r + gnoise(uv * 2.2 + seed) * .32 + gnoise(uv * 5.0 + seed * 1.3) * .12;
    float blob = smoothstep(.98, .80, edge);
    if (needles) {
        float a = atan2(uv.y, uv.x), lines = abs(fract(a * 3.2 + r * 1.5 + seed) - .5) * 2;
        vein = lines;
        return blob * smoothstep(.85, .45, lines + r * .25);
    }
    float2 c = voronoi(uv * 3.4 + seed * 5.0, 0);
    vein = c.x;
    return blob * smoothstep(.62, .38, c.x - c.y * .15);
}

struct TOut { float4 position [[position]]; float3 world; float2 uv; float3 crownN; float depthIn; float up; float tone; float type; float seed; float trunk; };

vertex TOut treeVertex(uint vid [[vertex_id]], uint iid [[instance_id]], const device Tree* trees [[buffer(2)]],
                       constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    Tree tr = trees[iid];
    TOut o;
    if (tr.posSize.w <= 0) { o.position = float4(0, 0, 2, 1); return o; }
    float3 approx = float3(tr.posSize.x, (tr.posSize.z - .30) * C.eye.w, tr.posSize.y);
    float3 facing = normalize(C.eye.xyz - approx);
    Card cd = treeCard(vid, iid, tr, C.eye.w, facing);
    o.world = cd.world; o.position = C.viewProj * float4(cd.world, 1);
    o.uv = cd.uv; o.crownN = cd.crownN; o.depthIn = cd.depthIn; o.up = cd.up; o.seed = cd.seed;
    o.tone = tr.tint.x; o.type = tr.tint.y * 4; o.trunk = cd.trunk ? 1 : 0;
    return o;
}

fragment float4 treeFragment(TOut in [[stage_in]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]],
                             depth2d<float> sm [[texture(5)]]) {
    float3 Lw = normalize(float3(-0.55, 0.62, -0.6));
    float3 V = normalize(C.eye.xyz - in.world);
    float sun = 1 - treeShadow(in.world + Lw * .3, C, sm);
    if (in.trunk > .5) {
        if (abs(in.uv.x) > .9) discard_fragment();
        float3 bark = float3(.30, .25, .19) * (.7 + .3 * fbm(in.uv * float2(2, 9) + in.seed)) * (.45 + .45 * sun);
        return float4(pow(mix(bark, HAZE, 1 - exp(-length(in.world - C.eye.xyz) * C.fog)), float3(.96)), 1);
    }
    int type = int(round(in.type));
    float vein;
    float m = leafMask(in.uv, in.seed, type == 2, vein);
    if (m < .5) discard_fragment();
    float3 fo = float3(U.season[6], U.season[7], U.season[8]);
    float autumn = U.season[10];
    float3 leaf = type == 1 ? fo * float3(.86, .95, .68)
                : type == 2 ? fo * float3(.55, .70, .72)
                : type == 3 ? fo * float3(1.30, 1.28, .76)
                : type == 4 ? fo * float3(.88, 1.00, .84)
                :             fo * float3(1.02, 1.05, .90);
    leaf *= .82 + .36 * in.tone;
    float3 fall = type == 3 || type == 1 ? float3(.72, .58, .20) : mix(float3(.58, .40, .17), float3(.50, .25, .12), in.tone);
    leaf = mix(leaf, fall, autumn * (type == 2 ? 0.0 : 1.0) * step(.35, in.tone));
    // Each leaf a little different; edges of leaves catch light.
    leaf *= .82 + .30 * vhash(floor(in.uv * 3.4 + in.seed * 5.0)) + .12 * (1 - smoothstep(.0, .3, vein));
    // Light on the crown as a soft volume (wrapped), darker deep inside and
    // low down, in the trees' own shadows, and glowing a little where the sun
    // shines through toward the viewer.
    float diff = clamp(dot(in.crownN, Lw) * .55 + .5, 0.0, 1.0) * sun;
    float ao = mix(.55, 1.0, in.depthIn) * mix(.65, 1.0, in.up);
    float glow = pow(max(dot(-V, Lw), 0.0), 3.0) * .35 * sun;
    float3 col = leaf * (.30 + 1.05 * diff) * ao + leaf * float3(1.1, 1.2, .6) * glow;
    float d = length(in.world - C.eye.xyz);
    col = mix(col, HAZE, 1 - exp(-d * C.fog));
    return float4(pow(col, float3(.96)), 1);
}

// The shadow map: the same cards seen from the sun, cut out the same way.
struct TSOut { float4 position [[position]]; float2 uv; float seed; float needles; float trunk; };
vertex TSOut treeShadowVertex(uint vid [[vertex_id]], uint iid [[instance_id]], const device Tree* trees [[buffer(2)]],
                              constant Camera3D& C [[buffer(1)]]) {
    Tree tr = trees[iid];
    TSOut o;
    if (tr.posSize.w <= 0) { o.position = float4(0, 0, 2, 1); return o; }
    float3 Lw = normalize(float3(-0.55, 0.62, -0.6));
    Card cd = treeCard(vid, iid, tr, C.eye.w, Lw);
    o.position = C.sunViewProj * float4(cd.world, 1);
    o.uv = cd.uv; o.seed = cd.seed; o.needles = round(tr.tint.y * 4) == 2 ? 1 : 0; o.trunk = cd.trunk ? 1 : 0;
    return o;
}
fragment void treeShadowFragment(TSOut in [[stage_in]]) {
    if (in.trunk > .5) { if (abs(in.uv.x) > .9) discard_fragment(); return; }
    float vein;
    if (leafMask(in.uv, in.seed, in.needles > .5, vein) < .5) discard_fragment();
}

// ------------------------------------------------------- 3D waterfall ----
// ADR-0003 step 4. The water of the largest flowing item's river goes over a
// rock step (fallStep): a sheet that arcs out over the lip and falls, faster
// and faster (horizontal speed steady, the drop growing with the square of
// time), glassy and green at the top, breaking into white jets as air gets
// into it, ragged at its sides. At its foot the pool churns (riverFragment)
// and spray rises and drifts away on the breeze (mistVertex). It thins as the
// river dries. With Reduce Motion, U.time is 0 and it is still.
// COUPLED: TerrainRenderer draws FALL_VERTS of fallVertex and MIST_COUNT
// instances of mistVertex.
constant uint FALL_A = 22, FALL_D = 16;
constant uint FALL_VERTS = (FALL_A - 1) * (FALL_D - 1) * 6;
struct FOut { float4 position [[position]]; float3 world; float across; float down; float halfW; };

vertex FOut fallVertex(uint vid [[vertex_id]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    FOut o;
    float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]), N = float2(-D.y, D.x);
    float W = U.fall[4], T = U.fall[5];
    int rid = int(U.fall[8] + .5);
    float vol = fallVolume(U);
    if (W <= 0 || vol <= 0) { o.position = float4(0, 0, 2, 1); return o; }
    uint q = vid / 6, c = vid % 6;
    uint ia = q % (FALL_A - 1), id = q / (FALL_A - 1);
    uint2 corner = (uint2[6]){ uint2(0, 0), uint2(0, 1), uint2(1, 0), uint2(1, 0), uint2(0, 1), uint2(1, 1) }[c];
    float a = float(ia + corner.x) / float(FALL_A - 1) * 2 - 1;          // -1 … 1 across
    float sd = float(id + corner.y) / float(FALL_D - 1);                 // 0 at the lip … 1 at the pool
    // Fanning out as it falls (twice as wide at the bottom, curving out),
    // and drawn a little wider than the water so its frayed edges have room.
    float halfW = max(U.fall[10] * 1.3, W * .42) * (.45 + .55 * vol) * (1 + 1.5 * sd * sd) * 1.35;
    float v = a * halfW;
    float lipU = fallLipU(v, W);
    float topLevel = riverLevelAt(L + D * (lipU - 1.6) + N * v, U);
    // The bottom sinks just below the pool's surface, inside the foam, so
    // the water has no edge where it lands.
    float poolLevel = riverLevelAt(L + D * (T + U.fall[11] * .55), U) - .004;
    // Arcing out over the lip: steady outward speed, the drop growing as t².
    float2 p = L + N * v + D * (lipU - .4 + T * .85 * sd);
    float y = mix(topLevel, poolLevel, sd * sd);
    o.world = float3(p.x, (y - .30) * C.eye.w + .15, p.y);
    o.position = C.viewProj * float4(o.world, 1);
    o.across = a; o.down = sd; o.halfW = halfW;
    return o;
}

fragment float4 fallFragment(FOut in [[stage_in]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    float t = U.time;
    int rid = int(U.fall[8] + .5);
    float vol = fallVolume(U);
    float xs = in.across * in.halfW;
    // Water falling: its texture runs faster toward the bottom (free fall).
    float phase = sqrt(in.down) * 3.0 - t * 1.25;
    // Strands: many thin vertical ribbons of water across the fall, each with
    // its own brightness, breaking up finer as they fall.
    float strands = fbm(float2(xs * 1.5 + 3.1, phase * 1.4));
    float fine = fbm(float2(xs * 4.2 + 7.0, phase * 4.8 + 9.0));
    float aer = smoothstep(.0, .65, in.down);
    float white = smoothstep(.40, .68, strands * .70 + fine * .30 + aer * .18);
    // At the lip the water is a thin, smooth, glassy band bending over.
    float tongue = smoothstep(.05, .0, in.down) * (.6 + .4 * fine);
    float3 glassy = float3(.07, .20, .19) + float3(.30, .40, .42) * smoothstep(.55, .85, strands) * .6;
    float3 foam = float3(.93, .955, .96) * (.84 + .20 * fine);
    float3 col = mix(glassy, foam, clamp(max(white, aer * .55) * (1 - tongue), 0.0, 1.0));
    // Between the strands the dark wet rock behind shows through.
    // Soft, ragged sides that fray more and more as it falls, with streaks
    // of spray flung off them; the top corners round off (the lip's edges
    // carry less water).
    float ac = abs(in.across) * 1.35;                                         // 1 at the water's edge
    float fray = (fbm(float2(in.down * 3.0 - t * .7, in.across * 2.0)) - .5) * (.25 + .9 * in.down)
               + (fbm(float2(in.down * 7.0 - t * 1.6, in.across * 6.0)) - .5) * .35 * in.down;
    float side = ac + fray + smoothstep(.55, 1.0, ac) * smoothstep(.25, .0, in.down) * .35;
    float edge = mix(.22, .70, in.down);                                     // softer lower down
    float alpha = smoothstep(1.0, 1.0 - edge, side) * mix(.28, 1.0, max(white, tongue)) * vol;
    // Spray streaks flung off the sides, below the top.
    float flung = smoothstep(.62, .82, fbm(float2(in.across * 3.0, in.down * 2.0 - t * 1.1))) * smoothstep(.9, 1.15, ac) * smoothstep(1.35, 1.15, ac) * smoothstep(.2, .6, in.down);
    alpha = max(alpha, flung * .45 * vol);
    alpha *= smoothstep(0.0, .05, in.down + .02);
    // The last stretch dissolves into the spray rising from the pool.
    alpha *= 1 - smoothstep(.80, 1.0, in.down) * (.55 + .45 * fine);
    if (alpha < .02) discard_fragment();
    float d = length(in.world - C.eye.xyz);
    col = mix(col, HAZE, 1 - exp(-d * C.fog));
    return float4(pow(col, float3(.96)), alpha * .95);
}

// Spray and mist: soft puffs born at the pool, rising, swelling and fading
// as a light breeze carries them downstream. Close up only (fall[9]).
constant uint MIST_COUNT = 160, HAZE_VEILS = 14;
struct MOut { float4 position [[position]]; float2 uv; float alpha; float3 world; float seed; };
vertex MOut mistVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    MOut o;
    float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]), N = float2(-D.y, D.x);
    int rid = int(U.fall[8] + .5);
    float vol = fallVolume(U);
    float vis = U.fall[9];
    if (U.fall[4] <= 0 || vol * vis <= 0) { o.position = float4(0, 0, 2, 1); return o; }
    float seed = float(iid) * 1.618;
    float life = fract(U.time * (.07 + .05 * vhash(float2(seed, 1))) + vhash(float2(seed, 2)));
    float R = U.fall[11];
    if (iid >= MIST_COUNT) {
        // Haze: a few wide veils hanging in the gorge around the fall,
        // drifting very slowly, so the air there is soft and wet.
        float k = float(iid - MIST_COUNT);
        float2 at = L + D * (U.fall[5] * .5 + (vhash(float2(k, 7)) - .3) * R * 4.0) + N * (vhash(float2(k, 8)) - .5) * U.fall[4] * 5.0;
        float levelH = riverLevelAt(L + D * (U.fall[5] + R * .55), U);
        float height = (levelH - .30) * C.eye.w + U.fall[6] * C.eye.w * (.15 + .7 * vhash(float2(k, 9)));
        float3 ctr = float3(at.x + sin(U.time * .03 + k) * 4.0, height, at.y);
        float size2 = R * (3.0 + 3.0 * vhash(float2(k, 10)));
        float3 fw = normalize(C.eye.xyz - ctr), rt = normalize(cross(float3(0, 1, 0), fw)), up2 = cross(fw, rt);
        uint c2 = vid % 6;
        float2 cn = (float2[6]){ float2(-1, -1), float2(-1, 1), float2(1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) }[c2];
        o.world = ctr + (rt * cn.x * 1.6 + up2 * cn.y) * size2;
        o.position = C.viewProj * float4(o.world, 1);
        o.uv = cn; o.seed = seed + 40.0;
        o.alpha = .16 * vol * vis;
        return o;
    }
    float2 pc = L + D * (U.fall[5] + R * .55);
    float ang = vhash(float2(seed, 3)) * 6.2831853, rad = sqrt(vhash(float2(seed, 4))) * R * .7;
    float2 born = pc + float2(cos(ang), sin(ang)) * rad;
    float2 drift = (D * 3.2 + N * 1.2) * life * 4.0;
    float level = riverLevelAt(pc, U);
    float3 centre = float3(born.x + drift.x * .6, (level - .30) * C.eye.w + .5 + life * (6.0 + 10.0 * vhash(float2(seed, 5))), born.y + drift.y * .6);
    // Small and dense low down, wide and faint higher up.
    float size = R * (.30 + 1.9 * life * life) * (.6 + .7 * vhash(float2(seed, 6)));
    float3 fwd = normalize(C.eye.xyz - centre), right = normalize(cross(float3(0, 1, 0), fwd)), up = cross(fwd, right);
    uint c = vid % 6;
    float2 corner = (float2[6]){ float2(-1, -1), float2(-1, 1), float2(1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) }[c];
    o.world = centre + (right * corner.x + up * corner.y) * size;
    o.position = C.viewProj * float4(o.world, 1);
    o.uv = corner; o.seed = seed;
    o.alpha = pow(sin(3.14159 * life), 1.4) * mix(.55, .22, life) * vol * vis;
    return o;
}
fragment float4 mistFragment(MOut in [[stage_in]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    // Veils and tendrils, not round puffs: a warped, stretched noise, torn at
    // the edges and slowly turning over.
    float t = U.time;
    float2 q = in.uv * float2(1.0, 1.6);
    float2 w = float2(fbmG(q * 1.3 + in.seed + t * .04, 3), fbmG(q * 1.3 + in.seed * 1.7 - t * .03, 3));
    float veil = fbmG(q * 1.8 + w * 1.6 + in.seed * 2.3, 4) * .5 + .5;
    float r = length(in.uv + w * .25);
    float a = exp(-r * r * 2.2) * smoothstep(.45, .85, veil) * in.alpha;
    if (a < .004) discard_fragment();
    float3 col = float3(.90, .93, .95);
    float d = length(in.world - C.eye.xyz);
    col = mix(col, HAZE, 1 - exp(-d * C.fog));
    return float4(pow(col, float3(.96)), a);
}

// ------------------------------------------------------- the cliff face ----
// The height field (2 stage units a texel) can only make steep slopes, never
// a sheer wall, so the waterfall's cliff is its own geometry: a rock wall
// standing along the lip (fallLipU) across the gorge, from the ground above
// it down to the ground below, slightly undercut at its foot as falls erode
// their cliffs. Rock in layers, a dark wet band where the water runs (and
// ran), moss on the ledges. It stays when the river dries.
// COUPLED: TerrainRenderer draws CLIFF_VERTS of cliffVertex before the water.
constant uint CLIFF_A = 48, CLIFF_D = 12;
constant uint CLIFF_VERTS = (CLIFF_A - 1) * (CLIFF_D - 1) * 6;
struct CLOut { float4 position [[position]]; float3 world; float v; float down; float height; float keep; };

vertex CLOut cliffVertex(uint vid [[vertex_id]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]],
                         texture2d<float> f0 [[texture(0)]]) {
    constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
    CLOut o;
    float W = U.fall[4];
    if (W <= 0) { o.position = float4(0, 0, 2, 1); return o; }
    float2 L = float2(U.fall[0], U.fall[1]), D = float2(U.fall[2], U.fall[3]), N = float2(-D.y, D.x);
    uint q = vid / 6, c = vid % 6;
    uint ia = q % (CLIFF_A - 1), id = q / (CLIFF_A - 1);
    uint2 corner = (uint2[6]){ uint2(0, 0), uint2(0, 1), uint2(1, 0), uint2(1, 0), uint2(0, 1), uint2(1, 1) }[c];
    float a = float(ia + corner.x) / float(CLIFF_A - 1) * 2 - 1;
    float sd = float(id + corner.y) / float(CLIFF_D - 1);                  // 0 top … 1 foot
    float v = a * W * 2.6;
    float lipU = fallLipU(v, W);
    float2 top = L + N * v + D * (lipU - 2.5), foot = L + N * v + D * (lipU + 3.5);
    float hTop = f0.sample(lin, (top - FIELD_ORIGIN) * .5, level(0)).x;
    float hFoot = f0.sample(lin, (foot - FIELD_ORIGIN) * .5, level(0)).x;
    // Only where there is a drop: toward the gorge's sides the wall shrinks to nothing.
    float drop = max(hTop - hFoot, 0.0);
    float y = mix(hTop + .0015, hFoot - .002, sd);
    // Undercut: the foot lies a little behind the top; the rock bulges between.
    float back = -1.6 * sd * sd + .6 * sin(3.14159 * sd) * fbm(float2(v * .2, sd * 2.0));
    float2 p = L + N * v + D * (lipU + .4 + back + (fbm(float2(v * .35, sd * 3.0)) - .5) * 1.2);
    o.world = float3(p.x, (y - .30) * C.eye.w, p.y);
    o.position = C.viewProj * float4(o.world, 1);
    o.v = v / W; o.down = sd; o.height = (y - .30) * C.eye.w;
    o.keep = smoothstep(.006, .02, drop);
    return o;
}

fragment float4 cliffFragment(CLOut in [[stage_in]], constant Uniforms& U [[buffer(0)]], constant Camera3D& C [[buffer(1)]]) {
    if (in.keep < .5) discard_fragment();
    float2 D = float2(U.fall[2], U.fall[3]);
    float vw = in.v * U.fall[4];
    // Rock in irregular blocks (joints, not stripes): a cellular pattern
    // stretched a little along the layers and warped, each block its own
    // shade, dark seams between, a rough grain over all.
    // Joints as a real cliff has them: long ledges along the layers, broken
    // at irregular heights, and vertical cracks of uneven length, rather than
    // a net of cells.
    float2 q = float2(vw * .10, in.height * .075);
    q += float2(fbmG(q * 1.7, 3), fbmG(q * 1.7 + 4.1, 3)) * .45;
    float2 cell = voronoi(q * float2(.45, 2.2), 0);                         // long, flat blocks
    float ledgeLine = smoothstep(.05, .0, abs(fract(in.height * .055 + fbmG(float2(vw * .03, 1.0), 3) * .6) - .5) - .44);
    float vcrack = smoothstep(.70, .88, fbmG(float2(vw * .22, in.height * .012), 3) * .5 + .5) * smoothstep(.3, .7, fbmG(float2(vw * .05, in.height * .03) + 8.0, 2) * .5 + .5);
    float seam = smoothstep(.0, .06, cell.y) * (1 - .7 * ledgeLine) * (1 - .6 * vcrack);
    float blockTone = vhash(floor(q * float2(1.0, 1.7) * 1.0 + .5));
    float grain = fbm(float2(vw * .7, in.height * .7));
    // Seams are soft, shadowed recesses, and each block bulges: lighter at
    // its middle, darker toward its edges, so the face has relief.
    float bulge = smoothstep(.0, .35, cell.y);
    float3 rock = mix(float3(.36, .35, .32), float3(.55, .53, .48), blockTone) * (.70 + .30 * seam) * (.72 + .28 * bulge) * (.80 + .35 * grain);
    // Lit as a face looking downstream, its normal wandering with the blocks.
    float3 Lw = normalize(float3(-0.55, 0.62, -0.6));
    float3 n = normalize(float3(D.x, 0, D.y) + float3(grain - .5, (1 - seam) * .5, blockTone - .5) * .8);
    rock *= .55 + .70 * clamp(dot(n, Lw), 0.0, 1.0);
    // Darker toward the foot, but less once dry (no spray, no overhang shade from the water).
    rock *= mix(1.0, mix(.80, .62, fallVolume(U)), smoothstep(.4, 1.0, in.down));
    // Where the water falls the rock is black with wet, and stays stained once dry.
    float halfW = U.fall[10] * 1.5 / U.fall[4];
    float wetBand = smoothstep(halfW * 1.6, halfW * .8, abs(in.v + (fbm(float2(in.down * 3.0, in.v)) - .5) * .3));
    rock *= 1 - wetBand * mix(.35, .62, fallVolume(U));
    // Moss and small plants over much of the wall, in broad irregular patches,
    // thickest where the spray keeps it wet (beside the fall, lower down) and
    // on the tops of blocks; bare in the wet band itself.
    float spray = smoothstep(halfW * 5.0, halfW * 1.2, abs(in.v)) * (.5 + .5 * in.down);
    float patches = smoothstep(.40, .62, fbmG(float2(vw * .06, in.height * .05) + 2.0, 4) * .5 + .5);
    float tops = smoothstep(.6, 1.0, 1 - cell.x) * .4;
    float moss = clamp(patches * (.65 + .55 * spray) + tops * patches + (1 - seam) * .35 * patches, 0.0, 1.0) * (1 - wetBand * .85);
    float3 green = mix(float3(.14, .24, .09), float3(.24, .34, .12), fbm(float2(vw, in.height) * .5)) * (.55 + .5 * clamp(dot(n, Lw), 0.0, 1.0));
    rock = mix(rock, green, moss * .85);
    float d = length(in.world - C.eye.xyz);
    rock = mix(rock, HAZE, 1 - exp(-d * C.fog));
    return float4(pow(rock, float3(.96)), 1);
}
