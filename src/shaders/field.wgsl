// WHY: what the ground is. One recipe, used by the bricks, by the splats' colours and by the exact view,
// so the three can be compared. Positive is air, negative is solid.
//
// The field is a pyramid. A brick is 16 cells on a side; its children are 8 bricks of half the cell. A
// child is its parent, refined without any error, plus one octave of new detail that the parent was too
// coarse to hold. So every brick costs the same, whether its cells are kilometres or millimetres.
//
// A brick keeps 19 x 19 x 19 weights of a cubic B-spline, for the lattice points -1 to 17, in units of its
// own cell.
//
// The world is as large as Mars. There a 32-bit fraction is good to half a metre only. So a place is
// never kept as metres from the middle: it is a whole number of steps of 1/256 m, and a small rest.

const CELLS     = 16;
const SIDE      = 19u;
const STRIDE    = 6860u;        // 19 cubed, and one more: an even number of halves
const WORDS     = 3430u;        // STRIDE / 2: the words a brick's weights take
const ROOT_CELL = 262144.0;     // metres
const ROOT_LOW  = vec3i(-2, -2, -2);
const ROOTS     = vec3i(4, 4, 4);
const RADIUS    = 3389500.0;    // of the world, metres. The host reads it from here
const DEEPEST   = 29u;          // cells of half a millimetre
const STEP      = 0.00390625;   // metres
const ROOT_BITS = 30u;          // a brick of level 0 is 2^30 steps wide, one of level 29 is two

const NONE = 0xffffffffu;

// The weights are kept as 16-bit floats, two to a 32-bit word: `refine` writes them in pairs. They are unpacked here,
// so no card needs 16-bit floats in its shaders and every card keeps the same world in the same room. `o` counts
// weights; the words given are those from o / 2 on.
// The half nearest to v, ties to even, as a cast to f16 rounds. Packing it is then exact however the card's own
// packing rounds. Without it, on an RTX 3080 under D3D12 the ground came out different from the one made with f16,
// a little more at each level.
fn nearest_half(v: f32) -> f32 {
    let e = max(i32((bitcast<u32>(v) >> 23u) & 0xffu) - 127, -14);     // halves below 2^-14 are spaced as there
    let step = bitcast<f32>(u32(e - 10 + 127) << 23u);                // 10 bits after the point
    return round(v / step) * step;
}
fn half_at(a: u32, o: u32) -> f32 { return unpack2x16float(a)[o & 1u]; }
fn three_at(a: u32, b: u32, o: u32) -> vec3f {
    let x = unpack2x16float(a); let y = unpack2x16float(b);
    return select(vec3f(x, y.x), vec3f(x.y, y), (o & 1u) == 1u);
}
fn four_at(a: u32, b: u32, c: u32, o: u32) -> vec4f {
    let x = unpack2x16float(a); let y = unpack2x16float(b); let z = unpack2x16float(c);
    return select(vec4f(x, y), vec4f(x.y, y, z.x), (o & 1u) == 1u);
}

fn cell_size(level: u32) -> f32 { return ROOT_CELL / f32(1u << level); }
fn corner_of(at: vec3i, level: u32) -> vec3i { return at << vec3u(ROOT_BITS - level); }

struct Spot { at : vec3i, rest : vec3f }        // steps, and metres beyond
fn metres(s: Spot) -> vec3f { return vec3f(s.at) * STEP + s.rest; }     // good to half a metre

// How high above the round world's surface, good to a millimetre: |p| - R = (|p|^2 - R^2) / (|p| + R), with
// the squares taken in whole numbers of 1/16 m, in two halves of 14 bits.
const R_WHOLE = 54232000;       // RADIUS * 16
fn altitude(spot: Spot) -> f32 {
    // First the rest becomes small too. In a brick of 500 km the way from its corner is so long that the sum at
    // the end, which is good for short ways only, was two kilometres off: the snow followed the grid of bricks.
    let steps = floor(spot.rest / STEP);
    let s = Spot(spot.at + vec3i(steps), spot.rest - steps * STEP);
    let p = s.at >> vec3u(4u);
    let hi = p >> vec3u(14u);
    let lo = p & vec3i(16383);
    let a = dot(hi, hi) - (R_WHOLE >> 14u) * (R_WHOLE >> 14u);
    let b = dot(hi, lo) - (R_WHOLE >> 14u) * (R_WHOLE & 16383);
    let c = dot(lo, lo) - (R_WHOLE & 16383) * (R_WHOLE & 16383);
    let away = length(vec3f(p));
    let whole = (f32(a) * 268435456.0 + f32(b) * 32768.0 + f32(c)) / (away + f32(R_WHOLE)) / 16.0;
    let rest = vec3f(s.at & vec3i(15)) * STEP + s.rest;
    let rise = dot(vec3f(p) / away, rest);
    return whole + rise + (dot(rest, rest) - rise * rise) * 8.0 / away;
}

fn corner_hash(c: vec3i, seed: u32) -> u32 {
    return hash((u32(c.x) * 73856093u) ^ (u32(c.y) * 19349663u) ^ (u32(c.z) * 83492791u) ^ (seed * 2654435761u));
}
// One of twelve ways a wave slopes at a lattice point, in two parts: so whoever asks for a point often can keep the first.
fn slope_of(c: vec3i, seed: u32) -> u32 { let h = corner_hash(c, seed); return (h % 12u) | (h & 48u); }
fn along_slope(way: u32, f: vec3f) -> f32 {
    let k = way & 15u;
    let u = select(f.y, f.x, k < 8u);
    let v = select(select(f.x, f.z, k >= 4u), f.y, k < 4u);
    return select(u, -u, (way & 16u) != 0u) + select(v, -v, (way & 32u) != 0u);
}
fn slope_at(c: vec3i, seed: u32, f: vec3f) -> f32 { return along_slope(slope_of(c, seed), f); }
// Gradient noise at cell c plus fraction f, about -0.9 to 0.9.
fn noise(c: vec3i, f: vec3f, seed: u32) -> f32 {
    let w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    var v : array<f32, 4>;
    for (var k = 0; k < 4; k++) {
        let o = vec3i(0, k & 1, k >> 1);
        v[k] = mix(slope_at(c + o, seed, f - vec3f(o)), slope_at(c + o + vec3i(1, 0, 0), seed, f - vec3f(o) - vec3f(1.0, 0.0, 0.0)), w.x);
    }
    return mix(mix(v[0], v[1], w.y), mix(v[2], v[3], w.y), w.z);
}
// Noise whose waves are 2^bits steps long, so 2^(bits - 8) metres. Each seed is shifted, or the waves of all
// sizes would have their zeros in the same places.
fn noise_in(s: Spot, bits: u32, seed: u32) -> f32 {
    let wave = f32(1u << bits) * STEP;
    let f = (vec3f(s.at & vec3i((1 << bits) - 1)) * STEP + s.rest) / wave + fract(f32(seed) * vec3f(0.618, 0.414, 0.732));
    let whole = floor(f);
    return noise((s.at >> vec3u(bits)) + vec3i(whole), f - whole, seed);
}

// The lie of the land, in waves of 33 km and more: where it is rugged, and where dark sand lies. Each of these comes in two: what is
// made of the waves, and the same with the waves asked for. A small brick asks for the wide ones at its corners only (`WIDE`).
// Rugged are a few old massifs, and the walls of the great canyons.
fn relief_of(s: Spot, n: vec3f) -> f32 {
    return max(0.75 * smoothstep(0.30, 0.75, n.x + 0.5 * n.y + 0.35 * n.z + 0.04), 0.85 * wall_at(normalize(metres(s))));
}
fn relief_at(s: Spot) -> f32 { return relief_of(s, vec3f(noise_in(s, 27u, 11u), noise_in(s, 25u, 12u), noise_in(s, 23u, 15u))); }
fn arid_of(s: Spot, n: vec2f) -> f32 {
    // The waves push the outline about more than they make spots of their own: that is how wind leaves it, in streaks and tongues.
    let d = normalize(metres(s));
    let m = vec3f(noise_in(s, 27u, 541u), noise_in(s, 26u, 542u), noise_in(s, 25u, 543u));
    let bent = normalize(d + 0.13 * vec3f(n.x + 0.5 * m.y, 0.7 * m.x - 0.4 * m.y, -n.x + 0.8 * m.x) + 0.05 * vec3f(m.z, -m.z, n.y));
    let much = dark_at(bent) * 1.55 + 0.24 * n.x + 0.30 * m.x + 0.20 * m.y + 0.12 * m.z + 0.08 * n.y;
    // Between the bright dust and the dark sand lies every shade: thin dust over sand, over whole continents.
    let thin = 0.50 * smoothstep(-0.35, 0.60, much);
    return max(max(thin, smoothstep(0.22, 1.15, much)), smoothstep(0.1, 0.6, canyon_floor(d, 45.0 * n.y - 12.0) + 0.25 * m.z));
}
fn arid_at(s: Spot) -> f32 { return arid_of(s, vec2f(noise_in(s, 28u, 13u), noise_in(s, 24u, 14u))); }
// How rocky a place is, 0 to 1, in waves of 16 and 8 m, and more so in the mountains.
fn rockiness_of(n: vec2f, relief: f32) -> f32 { return smoothstep(-0.05, 0.30, n.x + 0.4 * n.y + 0.4 * (relief - 0.4)); }
fn rockiness(s: Spot, relief: f32) -> f32 { return rockiness_of(vec2f(noise_in(s, 12u, 91u), noise_in(s, 11u, 92u)), relief); }
// The same, for cells too large to show it.
fn rocky_on_the_whole(relief: f32) -> f32 { return smoothstep(-0.35, 0.60, 0.4 * (relief - 0.4)); }

// The coarsest shape: a ball, in metres above the ground.
fn base_height(p: vec3f) -> f32 { return length(p) - RADIUS; }

// How steep the waves are that a level adds, and how much they are ridges instead of hills. From 130 km down to
// 250 m the massifs and the plains differ; below that it is rock that matters.
fn steepness(level: u32, relief: f32, rock: f32, high: f32) -> vec2f {
    if (level >= 14u) { return vec2f(mix(0.026, 0.092, rock), 0.80 * rock); }
    let e = f32(level);
    if (level <= 3u) { return vec2f(0.0012, 0.0); }
    let mountain = 0.135 * exp2(-0.55 * max(0.0, 8.0 - e));
    let plain = max(0.0030, 0.036 * exp2(-0.34 * (14.0 - e)));
    return vec2f(mix(plain, mountain, relief), 0.80 * relief);
}

fn octave(n: f32, steep: vec2f) -> f32 {
    let ridge = 0.34 - abs(n) * 1.5;
    return 8.0 * steep.x * mix(n, ridge, steep.y);
}
// The octave a level adds is worked out in refine.wgsl. Its waves are 8 cells long: shorter ones would not survive on its lattice.
const DETAIL_REACH = 2.60;      // cells: no octave moves the surface further

const KEEP = 4.0;       // cells: colour waves shorter than this are left out, and twice as long ones are whole
fn kept(wave: f32, h: f32) -> vec2f {       // for cells of h, and of 2 h
    return clamp((wave / vec2f(h, 2.0 * h) - KEEP) / KEEP, vec2f(0.0), vec2f(1.0));
}

// All that a colour depends on but the slope. A splat and its parent's look share it: the noise is what costs.
// Where there are two numbers, the second is for the parent.
struct Place {
    up    : vec3f,
    relief : f32,
    sand  : f32,
    snow  : f32,
    alpine : f32,       // too high for moss
    peaks : vec2f,      // how much the snow line is blurred by peaks and valleys too small to show
    rock  : vec2f,
    beds  : vec2f,      // layers in the rock, dark to light, -1 to 1
    rust  : vec2f,      // and grey to rust
    moss  : vec2f,      // light or dark
    grain : vec2f,
}

// The wide waves of the colour, from 16 km to 16 m, each a quarter of the one before. In steps, as the power of two.
const WIDEST_TONE = 22u;
const LAST_TONE   = 12u;

// Layers of rock. They were laid down level, each as thick as it happened to be, and then tilted, folded and
// broken. So `depth` is not height, but how high a place lay before all that. Not all rock has layers: whole
// massifs are of one piece. Light beds are hard and dark ones soft, so the light ones stand out (refine.wgsl).

// The folds at least `least` steps long and shorter than `most`: in a small brick its corners say enough of
// the long ones. Bits, metres.
const FOLDS = array<vec2f, 4>(vec2f(20.0, 820.0), vec2f(17.0, 95.0), vec2f(14.0, 8.5), vec2f(12.0, 1.3));
fn folds(s: Spot, least: u32, most: u32) -> f32 {
    var sum = 0.0;
    for (var k = 0u; k < 4u; k++) {
        let bits = u32(FOLDS[k].x);
        if (bits >= least && bits < most) { sum += FOLDS[k].y * noise_in(s, bits, 60u + k); }
    }
    return sum;
}
// Of the rock at large: how far it has layers, 0 to 1, in waves of 8 and 1 km; and two smooth numbers whose
// zeros are faults, where one side has slipped against the other.
fn kind_of(n: vec4f) -> vec3f { return vec3f(smoothstep(-0.02, 0.16, n.x + 0.55 * n.y), n.z - 0.06, n.w + 0.05); }
fn rock_kind(s: Spot) -> vec3f { return kind_of(vec4f(noise_in(s, 21u, 71u), noise_in(s, 18u, 72u), noise_in(s, 19u, 73u), noise_in(s, 17u, 74u))); }
// From this level on a brick is small beside all waves of the land, and asks for them at its corners only.
const LAND_SMOOTH = 10u;        // it is 4 km wide, the shortest wave 33
// Every wave a brick may ask for at its corners: how long it is, in bits, and its seed. In this order: relief, dryness, the kind of
// rock, how rocky, the folds, the wide tones.
const WIDE = array<vec2u, 21>(vec2u(27u, 11u), vec2u(25u, 12u), vec2u(23u, 15u), vec2u(28u, 13u), vec2u(24u, 14u),
    vec2u(21u, 71u), vec2u(18u, 72u), vec2u(19u, 73u), vec2u(17u, 74u), vec2u(12u, 91u), vec2u(11u, 92u),
    vec2u(20u, 60u), vec2u(17u, 61u), vec2u(14u, 62u), vec2u(12u, 63u),
    vec2u(22u, 322u), vec2u(20u, 320u), vec2u(18u, 318u), vec2u(16u, 316u), vec2u(14u, 314u), vec2u(12u, 312u));
// Across a fault the beds of one side are not pushed through the slip, metres in a few: that crowded them to a cell
// apart, the field grew five times steeper than a distance, and bricks with ground in them were taken for empty (holes
// along the fault, a ragged edge against the sky). The beds of either side fade into each other instead, over a zone
// as narrow as the fault looks but no narrower than the level that cuts beds of size k can hold: four of its cells,
// in units of the noise whose zero the fault is (its slope is at most 1.5e-3 and 5.9e-3 a metre).
const SLIPS = vec2f(31.0, 8.5);         // metres, of the two faults
fn fault_zone(k: u32) -> vec2f {
    let cell = 4.0 / f32(1u << (2u * k));                               // of level 16 + 2k
    return max(vec2f(0.004, 0.008), 2.0 * cell * vec2f(1.5e-3, 5.9e-3));
}
// How far across the two faults a place lies, 0 to 1; and of each of the four sides how far its beds have slipped, and how much it
// counts there.
fn across_faults(kind: vec3f, k: u32) -> vec2f {
    let zone = fault_zone(k);
    return vec2f(smoothstep(-zone.x, zone.x, kind.y), smoothstep(-zone.y, zone.y, kind.z));
}
fn side_of(past: vec2f, j: u32) -> vec2f {
    let beyond = vec2<bool>((j & 1u) == 1u, j > 1u);
    let slip = select(vec2f(0.0), SLIPS, beyond);
    let share = select(1.0 - past, past, beyond);
    return vec2f(slip.x + slip.y, share.x * share.y);
}

const BEDS = 5u;
fn thickness(k: u32) -> f32 { return array<f32, 5>(46.0, 13.2, 3.8, 1.09, 0.31)[k]; }      // of a mean bed, metres
// A number for the bed at depth `d`, in beds. Each ends where it likes, so they are a fifth to nearly twice as
// thick as the mean. `soft` is the width of the line between two. x: -1 soft and dark to 1 hard and light,
// and few are between. y: 0 to 1, how much thinner beds show within this one.
fn bed(d: f32, seed: u32, soft: f32) -> vec2f {
    let i = floor(d);
    return between_beds(bed_of(i32(i), seed), bed_of(i32(i) + 1, seed), d - i, soft);
}
fn bed_of(i: i32, seed: u32) -> vec3f {         // where it ends, and the two numbers
    let h = hash2(bitcast<u32>(i), seed);
    let tone = unit(hash(h + 1u)) * 2.0 - 1.0;
    return vec3f(0.12 + 0.76 * unit(h), sign(tone) * sqrt(abs(tone)), unit(hash(h + 2u)));
}
fn between_beds(here: vec3f, there: vec3f, f: f32, soft: f32) -> vec2f {
    return mix(here.yz, there.yz, smoothstep(here.x - soft, here.x + soft, f));
}
// How much the beds of size k show at depth d: some thick ones are all of a piece, others finely banded.
fn banded(d: f32, k: u32) -> f32 {
    var show = 1.0;
    for (var j = 0u; j < min(k, 2u); j++) { show *= mix(0.12, 1.25, bed(d / thickness(j), 70u + j, 0.03).y); }
    return show;
}

// The beds in the colours. `depth`: see `folds`. Small ripples along every line, or the thin ones look ruled.
struct Beds { tone : vec2f, rust : vec2f }
fn blotch_at(s: Spot, land: Land) -> f32 { return land.blotch + rest(s, land, 15u, 38u) + 0.6 * rest(s, land, 13u, 37u); }
fn depth_at(s: Spot, high: f32, land: Land, h: f32) -> f32 {
    var d = high + land.fold + folds(s, 0u, land.folds_from) + land.ripple;
    if (10u <= land.from_) { d += RIPPLE * noise_in(s, 10u, 33u); }
    if (7u <= land.from_ && h < 0.1) { d += RIPPLE_FINE * noise_in(s, 7u, 35u); }
    return d;
}
fn blotched(blotch: f32, bedded: f32, h: f32) -> Beds {        // rock of one piece is blotched, not banded
    let whole = kept(32.0, h) * (1.0 - bedded);
    return Beds(whole * 0.55 * blotch, whole * 1.1 * (blotch - 0.4));
}
// They show where the rock was laid bare lately, and drown in dust and cracks elsewhere.
fn laid_bare(blotch: f32, bedded: f32) -> f32 { return bedded * mix(0.35, 1.0, smoothstep(-0.35, 0.20, blotch)); }
fn beds_kept(k: u32, h: f32) -> vec2f { return kept(1.6 * thickness(k), h); }
fn beds_at(s: Spot, high: f32, land: Land, h: f32) -> Beds {
    if (h > 16.0) { return Beds(vec2f(0.0), vec2f(0.0)); }
    let blotch = blotch_at(s, land);
    var r = blotched(blotch, land.kind.x, h);
    if (land.kind.x <= 0.0) { return r; }
    let d = depth_at(s, high, land, h);
    var weight = 0.50 * laid_bare(blotch, land.kind.x);
    for (var k = 0u; k < BEDS; k++) {
        let thick = thickness(k);
        let keep = beds_kept(k, h);
        if (keep.x <= 0.0) { break; }
        let past = across_faults(land.kind, k);
        var tone = 0.0;
        var rust = 0.0;
        for (var j = 0u; j < 4u; j++) {
            let side = side_of(past, j);
            if (side.y <= 0.0) { continue; }
            tone += side.y * bed((d + side.x) / thick, 70u + k, 0.03).x * banded(d + side.x, k);
            if (k < 2u) { rust += side.y * bed((d + side.x) / thick + RUST_LAG, 80u + k, 0.08).x; }
        }
        r.tone += keep * weight * tone;
        r.rust += keep * 0.6 * land.kind.x * rust;
        weight *= 0.88;
    }
    return r;
}
const RUST_LAG = 7.3;           // beds
// How far the beds stand out of the rock at one level, in its cells. Each size of bed is cut into the rock
// once, at the first level whose cells can hold it.
fn ledge_level(level: u32) -> i32 {
    for (var k = 0u; k < BEDS; k++) { if (level == 16u + 2u * k) { return i32(k); } }
    return -1;
}
fn ledge(s: Spot, high: f32, bent: f32, kind: vec3f, k: u32) -> f32 {
    var d = high + bent;
    if (k >= 2u) { d += RIPPLE * noise_in(s, 10u, 33u); }         // asked with `select`, it was paid for by the thick beds too
    return ledge_at(d, kind, k);
}
fn ledge_at(d: f32, kind: vec3f, k: u32) -> f32 {
    let past = across_faults(kind, k);
    var sum = 0.0;
    for (var j = 0u; j < 4u; j++) {
        let side = side_of(past, j);
        if (side.y > 0.0) { sum += side.y * bed((d + side.x) / thickness(k), 70u + k, 0.04).x * banded(d + side.x, k); }
    }
    return kind.x * sum * LEDGES[k];
}
const LEDGES = array<f32, 5>(0.85, 0.80, 0.70, 0.60, 0.50);
const RIPPLE = 0.30;            // metres
const RIPPLE_FINE = 0.05;

// The land at a spot. A small brick asks for the waves that are long beside it at its corners only, and the sums here hold those:
// all of at least 2^from_ steps, the folds from 2^folds_from. The shorter ones are added where they are needed (`rest`).
struct Land {
    relief : f32,
    arid   : f32,
    kind   : vec3f,             // of rock: `rock_kind`
    tone   : f32,
    fold   : f32,
    rock   : f32,               // how rocky, before `rockiness_of`
    blotch : f32,
    moss   : f32,
    ripple : f32,               // metres, only of those twice as long
    patch_ : f32,               // of the stones of the brick's own class
    from_  : u32,
    folds_from : u32,
}
fn land_at(s: Spot) -> Land { return Land(relief_at(s), arid_at(s), rock_kind(s), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 99u, 99u); }
fn rest(s: Spot, land: Land, bits: u32, seed: u32) -> f32 {
    if (bits >= land.from_) { return 0.0; }
    return noise_in(s, bits, seed);
}
// At four bricks long a wave bends by a thirteenth at most between the corners, which no colour shows. The folds move the beds by metres:
// they must be sixteen bricks long.
fn land_from(level: u32) -> u32 { return ROOT_BITS + 2u - level; }
const LEAST_TONE = 5u;
fn folds_from(level: u32) -> u32 { return ROOT_BITS + 4u - level; }

// Ice lies on the poles alone: more than 1 is all white. The northern cap is the larger one, and dark troughs wind through both.
fn snow_on(up: vec3f, high: f32) -> f32 {
    if (abs(up.y) < 0.95) { return 0.0; }
    let off = acos(clamp(abs(up.y), 0.0, 1.0)) * 57.29578;        // degrees from the pole
    let edge = select(6.5, 9.8, up.y > 0.0) + 0.9 * sin(3.0 * atan2(up.z, up.x) + 1.0) + 0.4 * sin(7.0 * atan2(up.z, up.x));
    return 0.95 + 0.20 * (edge - off) - 0.75 * trough_at(up, off) * smoothstep(0.3, 1.5, edge - off);
}
// The spiral troughs of the caps, 0 to 1. They close towards the pole.
fn trough_at(up: vec3f, off: f32) -> f32 {
    let turn = atan2(up.z, up.x) + 0.55 * off;
    let wave = 0.5 + 0.5 * sin(2.0 * turn + 2.4 * off + 0.6 * sin(3.0 * turn));
    return smoothstep(0.80, 0.98, wave) * smoothstep(0.8, 2.5, off);
}

// Every wave keeps its strength whatever the size of the cells, or the contrast would change on the way.
//
// A place is worked out in steps, each from the waves it needs and no others: a splat asks for them one after the other (emit.wgsl).
fn grain_at(s: Spot, h: f32, land: Land) -> vec2f {
    var grain = vec2f(land.tone);
    for (var bits = WIDEST_TONE; bits >= LAST_TONE; bits -= 2u) {
        if (bits >= land.from_) { continue; }
        let keep = kept(f32(1u << bits) * STEP, h);
        if (keep.x <= 0.0) { break; }
        grain += keep * noise_in(s, bits, 300u + bits);
    }
    // 2 m down to 4 mm. After 0 it wraps round. The sums hold none shorter than 2^5 steps (`FINE`, emit.wgsl), though at the two finest
    // levels one or two more are long beside a brick: those were in neither, and a sixth of the rock's pattern went out as you knelt.
    for (var bits = min(9u, max(land.from_, LEAST_TONE) - 1u); bits < 10u; bits--) {
        let keep = kept(f32(1u << bits) * STEP, h);
        if (keep.x <= 0.0) { break; }
        grain += keep * noise_in(s, bits, 300u + bits);
    }
    return clamp(grain * 0.28, vec2f(-1.0), vec2f(1.0));
}
fn bareness_at(s: Spot, h: f32, land: Land) -> vec2f {
    let rock = vec2f(rocky_on_the_whole(land.relief));
    let keep = kept(16.0, h);
    if (keep.x <= 0.0) { return rock; }
    return mix(rock, vec2f(rockiness_of(vec2f(land.rock + rest(s, land, 12u, 91u), rest(s, land, 11u, 92u)), land.relief)), keep);
}
fn moss_at(s: Spot, h: f32, land: Land) -> vec2f {
    let keep = kept(3.0, h);
    if (keep.x <= 0.0) { return vec2f(0.5); }
    return 0.5 + keep * 0.5 * (land.moss + rest(s, land, 10u, 34u));
}
// `high`: how high the ground lies at the spot, in metres. Not the spot itself, which may miss the ground by a part of its cell: from
// orbit that is kilometres, and such splats shone white, in dotted rings where bricks meet.
fn place_of(s: Spot, h: f32, land: Land, high: f32, grain: vec2f, rock: vec2f, moss: vec2f, beds: Beds) -> Place {
    var r : Place;
    r.up = normalize(metres(s));
    r.relief = land.relief;
    r.grain = grain;
    r.rock = rock;
    r.moss = moss;
    r.beds = beds.tone;
    r.rust = beds.rust;
    r.sand = land.arid * (1.0 - 0.8 * land.relief);
    r.snow = snow_on(r.up, high);
    r.alpine = 0.0;
    r.peaks = vec2f(0.0);
    return r;
}
// All of it, from the waves themselves.
fn place_at(s: Spot, h: f32, high: f32) -> Place {
    let land = land_at(s);
    return place_of(s, h, land, high, grain_at(s, h, land), bareness_at(s, h, land), moss_at(s, h, land), beds_at(s, high, land, h));
}

// Colour in linear light, for the splat itself (0) or for its parent (1). Dust that settles from the air lies on all that is level;
// steep rock is swept clean, and dark sand of ground basalt gathers where the wind drops it. The four colours were measured from rover
// pictures (PIA26559) for the Mars surface study, and scaled to the published brightness of Mars.
// Dust and light rock are redder than measured: that picture was balanced for the light of the Earth, and a whole world of it looked pale.
const DUST_RED   = vec3f(0.355, 0.160, 0.094);
const SAND_DARK  = vec3f(0.076, 0.052, 0.044);
const ROCK_LIGHT = vec3f(0.370, 0.195, 0.132);
const ROCK_GREY  = vec3f(0.225, 0.158, 0.130);
fn ground_colour(s: Place, n: vec3f, k: u32) -> vec3f {
    let grain = s.grain[k];
    let rock = s.rock[k];
    let sort = mix(ROCK_GREY * 0.85, ROCK_LIGHT, 0.5 + 0.5 * clamp(s.rust[k], -1.0, 1.0));
    let stone = sort * (1.0 + 0.55 * clamp(s.beds[k], -1.3, 1.5)) * (1.0 + 0.55 * grain);
    let soil = mix(SAND_DARK, DUST_RED, 0.45) * (1.0 + 0.55 * grain);
    let dust = mix(mix(SAND_DARK, DUST_RED, 0.62), DUST_RED * 1.06, clamp(s.moss[k] + 0.35 * grain, 0.0, 1.0)) * (1.0 + 0.45 * grain);
    let level = dot(n, s.up);
    let flat_ = smoothstep(0.66, 0.92, level + 0.10 * grain);
    let ground = mix(mix(stone, soil, 0.35 * (1.0 - rock)), dust, flat_ * (1.0 - 0.65 * rock));
    let sand = mix(SAND_DARK, DUST_RED, 0.06) * (1.0 + 0.50 * grain);
    let ice = smoothstep(0.80, 1.05, s.snow + 0.10 * grain) * smoothstep(0.5, 0.75, level);
    let all = mix(mix(ground, sand, 0.88 * s.sand * smoothstep(0.62, 0.86, level)), vec3f(0.78, 0.74, 0.70), ice);
    return clamp(all, vec3f(0.0), vec3f(1.0));
}

fn spline(t: f32) -> vec4f {
    let u = 1.0 - t;
    return vec4f(u * u * u, 3.0 * t * t * t - 6.0 * t * t + 4.0, -3.0 * t * t * t + 3.0 * t * t + 3.0 * t + 1.0, t * t * t) / 6.0;
}
fn spline_slope(t: f32) -> vec4f {
    let u = 1.0 - t;
    return vec4f(-u * u, 3.0 * t * t - 4.0 * t, -3.0 * t * t + 2.0 * t + 1.0, t * t) * 0.5;
}

// The landforms that make it Mars and no other world: where the real ones lie, in the size of the real ones, but shaped by
// these few numbers and not by a survey. A place is a direction from the middle of the world, whose north is +y; east is -z at 0 E.
//
// They are no octave of noise, and yet follow the same rule. Each level adds what its cells can hold and its parent's could not:
// the form drawn as soft as its own cells, less the form as soft as its parent's. The sum of all levels is the sharp form.
const FORMS_FROM = 2u;          // cells of 65 km
const FORMS_TO   = 10u;         // and of 256 m
const RADIUS_KM  = RADIUS / 1000.0;
const SHIELD_AT = array<vec3f, 8>(
    vec3f(-0.655799, 0.319786, 0.683860),
    vec3f(-0.238379, 0.206204, 0.949028),
    vec3f(-0.390597, 0.026177, 0.920189),
    vec3f(-0.496194, -0.145220, 0.855980),
    vec3f(-0.761812, 0.422618, -0.490954),
    vec3f(-0.255079, 0.649448, 0.716346),
    vec3f(-0.735103, 0.531399, -0.420998),
    vec3f(-0.011884, 0.231748, 0.972703));
// Their radius, their height, how high the cliff at their foot is, all km; and the caldera: its radius and depth.
const SHIELD_IS = array<vec4f, 8>(
    vec4f(305.0, 24.5, 7.5, 36.0),
    vec4f(235.0, 13.0, 0.8, 24.0),
    vec4f(190.0, 8.5, 0.6, 22.0),
    vec4f(225.0, 12.0, 0.6, 55.0),
    vec4f(190.0, 12.0, 0.2, 7.0),
    vec4f(620.0, 5.0, 0.0, 45.0),
    vec4f(90.0, 5.0, 0.2, 6.0),
    vec4f(70.0, 6.5, 0.6, 22.0));
const SHIELD_PIT = array<f32, 8>(
    2.8,
    3.0,
    4.0,
    1.2,
    0.4,
    0.8,
    0.4,
    1.6);
// Struck out by the largest blows of all: radius, depth and rim, km.
const BASIN_AT = array<vec3f, 4>(
    vec3f(0.246501, -0.674302, -0.696099),
    vec3f(0.465262, -0.762668, 0.449298),
    vec3f(0.051015, 0.223250, -0.973425),
    vec3f(-0.316676, 0.727773, -0.608328));
const BASIN_IS = array<vec3f, 4>(
    vec3f(1080.0, 8.2, 1.2),
    vec3f(470.0, 5.0, 0.9),
    vec3f(640.0, 3.2, 0.4),
    vec3f(1500.0, 1.2, 0.0));
// Canyons and the beds of the great floods: from, to; half their width at either end, and depth, km.
const RIFT_FROM = array<vec3f, 11>(
    vec3f(-0.017399, -0.078459, 0.996765),
    vec3f(-0.034654, -0.118404, 0.992361),
    vec3f(0.223915, -0.095846, 0.969884),
    vec3f(0.238604, -0.165048, 0.956989),
    vec3f(0.335154, -0.199368, 0.920828),
    vec3f(0.543742, -0.233445, 0.806131),
    vec3f(0.596666, -0.130526, 0.791803),
    vec3f(0.207880, -0.017452, 0.977999),
    vec3f(0.747365, -0.139173, 0.649674),
    vec3f(0.950477, -0.034899, 0.308829),
    vec3f(0.254887, 0.173648, 0.951251));
const RIFT_TO = array<vec3f, 11>(
    vec3f(0.190083, -0.087156, 0.977892),
    vec3f(0.239449, -0.142629, 0.960376),
    vec3f(0.356064, -0.113203, 0.927579),
    vec3f(0.335154, -0.199368, 0.920828),
    vec3f(0.542582, -0.241922, 0.804412),
    vec3f(0.744359, -0.165048, 0.647062),
    vec3f(0.700225, -0.139173, 0.700225),
    vec3f(0.275587, -0.019197, 0.961085),
    vec3f(0.770791, 0.207912, 0.602208),
    vec3f(0.806542, 0.309017, 0.503983),
    vec3f(0.485277, 0.453990, 0.747261));
const RIFT_IS = array<vec3f, 11>(
    vec3f(22.0, 42.0, 5.5),
    vec3f(34.0, 50.0, 6.8),
    vec3f(75.0, 60.0, 6.0),
    vec3f(110.0, 95.0, 7.6),
    vec3f(52.0, 60.0, 7.4),
    vec3f(70.0, 125.0, 5.6),
    vec3f(55.0, 85.0, 4.2),
    vec3f(42.0, 42.0, 5.5),
    vec3f(75.0, 95.0, 2.0),
    vec3f(28.0, 45.0, 1.4),
    vec3f(55.0, 85.0, 1.9));
// The dark and the bright faces of Mars as the old maps have them, Syrtis Major first: how wide, km, and how dark.
const FACE_AT = array<vec3f, 19>(
    vec3f(0.346450, 0.146083, -0.926624),
    vec3f(0.357877, -0.052336, -0.932301),
    vec3f(0.612372, 0.707107, 0.353553),
    vec3f(-0.719846, -0.342020, -0.604023),
    vec3f(-0.239973, -0.374607, -0.895591),
    vec3f(-0.796905, -0.529919, 0.290050),
    vec3f(0.719884, -0.406737, 0.562435),
    vec3f(0.997564, -0.069756, -0.000000),
    vec3f(0.031367, -0.438371, 0.898247),
    vec3f(0.664463, -0.707107, -0.241845),
    vec3f(-0.111619, 0.766044, -0.633022),
    vec3f(0.154508, 0.951057, -0.267617),
    vec3f(-0.154508, 0.951057, 0.267617),
    vec3f(0.457439, -0.224951, 0.860318),
    vec3f(0.246501, -0.674302, -0.696099),
    vec3f(-0.421010, 0.087156, 0.902859),
    vec3f(0.851651, 0.342020, -0.397131),
    vec3f(-0.784886, 0.422618, -0.453154),
    vec3f(-0.969846, 0.173648, 0.171010));
const FACE_IS = array<vec2f, 19>(
    vec2f(650.0, 1.05),
    vec2f(500.0, 0.60),
    vec2f(1000.0, 0.75),
    vec2f(900.0, 0.62),
    vec2f(800.0, 0.60),
    vec2f(1100.0, 0.62),
    vec2f(900.0, 0.62),
    vec2f(800.0, 0.70),
    vec2f(450.0, 0.70),
    vec2f(900.0, 0.45),
    vec2f(900.0, 0.35),
    vec2f(1300.0, 0.50),
    vec2f(1300.0, 0.50),
    vec2f(300.0, 0.45),
    vec2f(1000.0, -0.90),
    vec2f(1600.0, -0.80),
    vec2f(1300.0, -0.70),
    vec2f(900.0, -0.60),
    vec2f(1200.0, -0.40));

// 0 to 1 over a slope `wide` km across, or as soft as asked.
fn ramp(x: f32, wide: f32, soft: f32) -> f32 {
    let w = sqrt(wide * wide + 4.0 * soft * soft);
    return smoothstep(-w, w, x);
}
fn rift_off(d: vec3f, k: u32) -> vec2f {        // km from its middle line, and half its width there
    let a = RIFT_FROM[k]; let b = RIFT_TO[k];
    let t = clamp(dot(d - a, b - a) / dot(b - a, b - a), 0.0, 1.0);
    let line = normalize(mix(a, b, t));
    return vec2f(distance(d, line) * RADIUS_KM, mix(RIFT_IS[k].x, RIFT_IS[k].y, t));
}
// Is this the wall of a canyon, 0 to 1? Only the eight deep ones have walls worth the name.
const VALLES = vec3f(0.417415, -0.156434, 0.895150);
fn wall_at(d: vec3f) -> f32 {
    if (dot(d, VALLES) < 0.88) { return 0.0; }
    var wall = 0.0;
    var inside = 0.0;
    for (var k = 0u; k < 8u; k++) {
        let off = rift_off(d, k);
        let x = off.y - off.x;
        wall = max(wall, smoothstep(-14.0, -2.0, x) * (1.0 - smoothstep(12.0, 26.0, x)));
        inside = max(inside, smoothstep(14.0, 30.0, x));
    }
    return wall * (1.0 - inside);
}
// Sand gathers on the floors of the great canyons, and that is how they are seen from afar.
fn canyon_floor(d: vec3f, bend: f32) -> f32 {        // `bend`: km
    if (dot(d, VALLES) < 0.86) { return 0.0; }
    var deep = 0.0;
    for (var k = 0u; k < 8u; k++) {
        let off = rift_off(d, k);
        deep = max(deep, smoothstep(0.0, 0.5, (off.y - off.x + bend) / off.y));
    }
    return deep;
}
fn dark_at(d: vec3f) -> f32 {
    var sum = 0.0;
    for (var k = 0u; k < 19u; k++) {
        let off = distance(d, FACE_AT[k]) * RADIUS_KM / FACE_IS[k].x;
        let near = max(0.0, 1.0 - 0.30 * off * off);
        sum += FACE_IS[k].y * near * near * near;
    }
    return sum;
}
// Height in km. `soft`: km too.
struct Bends { broad : f32, wide : f32, mid : f32, small : f32 }        // no edge out there is straight
fn bends_at(s: Spot) -> Bends { return Bends(noise_in(s, 28u, 501u), noise_in(s, 25u, 502u), noise_in(s, 23u, 503u), noise_in(s, 21u, 504u)); }
fn forms(d: vec3f, bends: Bends, soft: f32) -> f32 {
    let bend = 30.0 * bends.wide + 12.0 * bends.mid + 4.0 * bends.small;
    // The northern lowlands lie five kilometres below the southern highlands.
    let east = atan2(-d.z, d.x);
    let north = (d.y - 0.12 - 0.24 * sin(east + 0.5) - 0.10 * sin(2.0 * east + 1.0)) * RADIUS_KM + 520.0 * bends.broad + 4.0 * bend;
    var h = 1.6 - 4.6 * ramp(north, 190.0, soft);
    // Tharsis, a swelling as wide as a continent, and the smaller one of Elysium.
    let swell = distance(d, vec3f(-0.374607, 0.000000, 0.927184)) * RADIUS_KM / 2300.0;
    let swell_ = max(0.0, 1.0 - swell * swell);
    h = mix(h, 1.2, smoothstep(0.0, 0.45, swell_)) + 5.2 * swell_ * swell_;
    let other = distance(d, vec3f(-0.760094, 0.422618, -0.493611)) * RADIUS_KM / 900.0;
    h += 3.0 * pow(max(0.0, 1.0 - other * other), 2.0);
    for (var k = 0u; k < 4u; k++) {
        let off = distance(d, BASIN_AT[k]) * RADIUS_KM + 2.6 * bend;
        let is = BASIN_IS[k];
        let x = off / is.x;
        if (x > 2.0) { continue; }
        h -= is.y * ramp(is.x - off, 0.24 * is.x, soft) * (1.0 - 0.18 * min(x * x, 1.0));
        let rim = (off - 1.12 * is.x) / (0.30 * is.x);
        h += is.z * exp(-rim * rim);
    }
    // The deepest of the canyons that meet at a place says how deep it is.
    var deep = 0.0;
    for (var k = 0u; k < 11u; k++) {
        let off = rift_off(d, k);
        let x = off.y - off.x;
        if (x < -120.0 - 4.0 * soft) { continue; }
        // Spurs and gullies: the edge goes in and out, sharply towards the plateau.
        let cut = 0.7 * bend + 6.0 * (0.35 - abs(bends.mid)) + 3.5 * (0.35 - abs(bends.small));
        let floor_ = RIFT_IS[k].z * (0.62 * ramp(x + cut, 7.0, soft) + 0.38 * ramp(x + cut - 13.0, 11.0, soft));
        deep = max(deep, floor_);
    }
    h -= deep;
    for (var k = 0u; k < 8u; k++) {
        let is = SHIELD_IS[k];
        let there = distance(d, SHIELD_AT[k]) * RADIUS_KM;
        if (there > is.x + 60.0 + 4.0 * soft) { continue; }
        let off = there + 0.45 * bend * smoothstep(0.0, 0.4 * is.x, there);
        let up = clamp(1.0 - sqrt(off * off + 9.0 + soft * soft) / is.x, 0.0, 1.0);
        h += is.z * ramp(is.x - off, 9.0, soft) + (is.y - is.z) * mix(up, up * up, 0.35);
        // The caldera: one great pit, and a smaller one that broke in later at its side.
        let pit = distance(d, normalize(SHIELD_AT[k] + vec3f(0.3, 0.2, -0.25) * (1.1 * is.w / RADIUS_KM))) * RADIUS_KM;
        h -= SHIELD_PIT[k] * (ramp(is.w - there - 0.12 * bend, 1.8, soft) + 0.35 * ramp(0.45 * is.w - pit, 1.2, soft));
    }
    // The caps: layered ice two kilometres thick, cut by the troughs.
    if (abs(d.y) > 0.95) {
        let off = acos(clamp(abs(d.y), 0.0, 1.0)) * 57.29578;
        let edge = select(6.5, 9.8, d.y > 0.0);
        let on = ramp((edge - off) * 59.2 + bend, 38.0, soft);
        h += on * (1.7 + 0.9 * (1.0 - off / edge) - 0.55 * trough_at(d, off) * exp(-soft * soft / 200.0));
    }
    return h;
}
// What a level adds of all this, metres.
fn forms_in(s: Spot, level: u32) -> f32 {
    if (level < FORMS_FROM || level > FORMS_TO) { return 0.0; }
    let d = normalize(metres(s));
    let bends = bends_at(s);
    let soft = cell_size(level) / 1000.0;
    let own = forms(d, bends, soft);
    if (level == FORMS_FROM) { return 1000.0 * own; }
    return 1000.0 * (own - forms(d, bends, 2.0 * soft));
}

// Craters. They come in classes like the stones, one for each level of bricks, on a grid as wide as a brick of it: a class is dug
// at its own level, as soft as the cells there, and its rim is drawn sharper at the next two. A crater is worked out in space,
// not on the ground, so where the ground passes over or under its middle it is a shallow one: old, and half filled.
const CRATERS_FROM  = 4u;       // up to 210 km across
const CRATERS_TO    = 17u;      // down to 9 m
const CRATER_SHARP  = 2u;       // levels after its own at which a class is drawn sharper
const CRATER_REACH  = 2.2;      // radii: how far out what it threw lies
struct Crater { at : vec3f, r : f32, deep : f32, lie : f32 }       // cells of its class; `at` from the corner of the grid cell asked for
const NO_CRATER = Crater(vec3f(0.0), 0.0, 0.0, 0.0);
// How old the land is, which is how many blows it has taken: the south is the oldest, lava of Tharsis and the ice are the youngest.
fn battered(d: vec3f) -> f32 {
    let east = atan2(-d.z, d.x);
    let south = 1.0 - smoothstep(-0.10, 0.14, d.y - 0.12 - 0.24 * sin(east + 0.5) - 0.10 * sin(2.0 * east + 1.0));
    let young = 1.0 - smoothstep(0.45, 0.72, distance(d, vec3f(-0.374607, 0.000000, 0.927184)));
    var age = mix(mix(0.26, 0.95, south), 0.16, young);
    if (abs(d.y) > 0.95) { age *= smoothstep(0.985, 0.970, abs(d.y)); }
    return age;
}
fn crater_in(cell: vec3i, class_: u32) -> Crater {
    let a = corner_hash(cell, 900u + class_);
    let chance = unit(a);
    if (chance > 0.95) { return NO_CRATER; }
    let b = hash(a); let c = hash(b); let e = hash(c); let f = hash(e); let g = hash(f);
    let at = vec3f(unit(b), unit(c), unit(e)) * 16.0;
    let size = cell_size(class_);
    let d = normalize(metres(Spot(cell << vec3u(ROOT_BITS - class_), at * size)));
    let age = battered(d) * select(1.0, 0.75, class_ < 6u) * (1.0 - 0.9 * wall_at(d));
    // Towards the edge of its chance it fades, so that no two bricks can differ on whether it is there.
    let there = smoothstep(0.0, 0.12, age - chance);
    if (there <= 0.0) { return NO_CRATER; }
    let u = unit(f);
    let r = mix(2.3, 6.4, u * u);
    // Small ones are bowls a fifth as deep as wide. From some 7 km on they fall in on themselves, and are shallow pans.
    let across = 2.0 * r * size / 1000.0;
    let full = select(0.20 * across, 0.36 * pow(across, 0.49), across > 5.0) * 1000.0 / size;
    let worn = mix(0.30, 1.0, unit(g));
    return Crater(at, r, min(full * worn, 1.5) * there, unit(hash(g)));
}
// Its shape at `off` from its middle, in cells of its class, positive up. `soft`: cells of its class.
fn crater_shape(c: Crater, off: vec3f, soft: f32) -> f32 {
    let far = length(off);
    if (far >= CRATER_REACH * c.r) { return 0.0; }
    let way = dot(off / max(far, 0.01), 5.0 * cos(6.2831853 * c.lie * vec3f(1.0, 7.0, 13.0) + vec3f(0.0, 2.1, 4.2)));
    let x = far / c.r * (1.0 + 0.045 * sin(way) + 0.025 * sin(2.3 * way + 2.0));       // none is quite round
    let rim = 0.22 * c.deep;
    let pan = smoothstep(0.10, 0.03, c.deep / c.r);         // 1: a wide one with a level floor
    let steep = mix(1.15, 3.2, pan) * c.deep;
    let bowl = rim - steep * (1.0 - x * x);
    let bottom = rim - c.deep;
    let k = 0.10 * c.deep + 1e-4;
    let e = max(k - abs(bowl - bottom), 0.0) / k;
    let inner = max(bowl, bottom) + 0.25 * k * e * e;
    let outer = rim * pow(max(x, 0.6), -3.4) * smoothstep(CRATER_REACH, 1.5, x);
    let w = 2.0 * steep * soft / c.r + 1e-4;
    let q = max(w - abs(inner - outer), 0.0) / w;
    let peak = pan * 0.35 * c.deep * exp(-x * x * 45.0) * smoothstep(0.5, 0.2, soft / c.r);
    return min(inner, outer) - 0.25 * w * q * q + peak;
}
// What the level `after` levels below its class adds of a crater, in cells of the class.
fn crater_adds(c: Crater, off: vec3f, after: u32) -> f32 {
    let soft = 1.0 / f32(1u << after);
    let own = crater_shape(c, off, soft);
    if (after == 0u) { return own; }
    return own - crater_shape(c, off, 2.0 * soft);
}
// All craters of a level at one place, in cells of that level: for the stones, which ask for few places. refine.wgsl lists them for a brick.
fn craters_at(s: Spot, level: u32) -> f32 {
    var sum = 0.0;
    for (var after = 0u; after <= CRATER_SHARP; after++) {
        if (level < CRATERS_FROM + after || level > CRATERS_TO) { continue; }
        let class_ = level - after;
        let bits = ROOT_BITS - class_;
        let cell = s.at >> vec3u(bits);
        let p = (vec3f(s.at & vec3i((1 << bits) - 1)) * STEP + s.rest) / cell_size(class_);
        for (var k = 0u; k < 27u; k++) {
            let o = vec3i(vec3u(k % 3u, (k / 3u) % 3u, k / 9u)) - 1;
            let c = crater_in(cell + o, class_);
            if (c.r > 0.0) { sum += crater_adds(c, p - c.at - vec3f(o * 16), after) * f32(1u << after); }
        }
    }
    return sum;
}

// What the wind makes of sand, after the Mars surface study: dunes, then ripples two metres apart, then ripples a hand wide, each long
// to windward and steep in the lee. Each size is laid once, at the first level whose cells can hold it. And bedrock that has dried
// and split: cracks a hand wide, also laid once.
const DUNES   = 14u;            // cells of 16 m
const RIPPLES = 20u;            // of 25 cm
const CREASES = 24u;            // of 1.6 cm
const CRACKS  = 22u;            // of 6 cm
// How far along the wind a place lies, in waves, 0 to 1. Counted in whole steps that run over at 2^32, so it is as good at the far side of
// the world as here. `waves`: in 2^32 steps, on each axis. The wind blows north and south, and a little east.
fn along_wind(at: vec3i, waves: vec3i) -> f32 {
    let sum = bitcast<u32>(at.x * waves.x + at.y * waves.y + at.z * waves.z);
    return f32(sum >> 8u) / 16777216.0;
}
const WIND = vec3f(0.24, 0.95, 0.20);
const DUNE_WAVES   = vec3i(WIND * (4294967296.0 * 0.00390625 / 230.0));
const RIPPLE_WAVES = vec3i(WIND * (4294967296.0 * 0.00390625 / 2.4));
const CREASE_WAVES = vec3i(WIND * (4294967296.0 * 0.00390625 / 0.15));
fn lee(x: f32) -> f32 {
    let t = fract(x);
    let u = select((1.0 - t) / 0.28, t / 0.72, t < 0.72);
    return u * u * (3.0 - 2.0 * u);
}
fn dunes_at(s: Spot, arid: f32) -> f32 {        // cells of 16 m
    let deep = smoothstep(0.55, 0.95, arid);
    if (deep <= 0.0) { return 0.0; }
    let bend = 1.0 * noise_in(s, 18u, 511u) + 0.38 * noise_in(s, 16u, 512u);
    return deep * 0.80 * (0.65 + 0.6 * noise_in(s, 17u, 513u)) * lee(along_wind(s.at, DUNE_WAVES) + bend);
}
// Sand at a corner of a brick: how deep it lies, 0 to 1, and how the crests bend there, in waves.
fn sands_at(s: Spot, level: u32, arid: f32) -> vec2f {
    if (level == DUNES) { return vec2f(arid, 0.0); }
    let sheet = max(smoothstep(0.12, 0.55, noise_in(s, 14u, 521u) + 0.5 * noise_in(s, 12u, 522u)), smoothstep(0.35, 0.8, arid));
    if (level == RIPPLES) { return vec2f(sheet, 1.1 * noise_in(s, 13u, 523u) + 0.42 * noise_in(s, 11u, 524u)); }
    return vec2f(sheet, 1.1 * noise_in(s, 9u, 525u) + 0.42 * noise_in(s, 7u, 526u));
}
fn sandy_level(level: u32) -> bool { return level == DUNES || level == RIPPLES || level == CREASES; }
// What one of the fine levels adds, in its cells. `rock` as in `rockiness`.
fn fine_forms(at: vec3i, level: u32, sand: vec2f, rock: f32) -> f32 {
    if (level == CRACKS) {
        let bare = smoothstep(0.55, 0.85, rock);
        if (bare <= 0.0) { return 0.0; }
        let s = Spot(at, vec3f(0.0));
        let wide = abs(noise_in(s, 9u, 531u) + 0.18 * noise_in(s, 6u, 533u));
        let thin = abs(noise_in(s, 8u, 532u) + 0.15 * noise_in(s, 6u, 534u));
        return -bare * (1.15 * (1.0 - smoothstep(0.02, 0.11, wide)) + 0.60 * (1.0 - smoothstep(0.02, 0.13, thin)));
    }
    let deep = sand.x * (1.0 - smoothstep(0.15, 0.55, rock));
    if (deep <= 0.0) { return 0.0; }
    if (level == RIPPLES) { return 0.42 * deep * lee(along_wind(at, RIPPLE_WAVES) + sand.y); }
    return 0.62 * deep * lee(along_wind(at, CREASE_WAVES) + sand.y);
}
