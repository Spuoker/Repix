// SPDX-License-Identifier: GPL-3.0-or-later
// Pass 3: merging clusters into paints across the whole work.
//
// Pass 2 joins NEIGHBOURING cells into connected clusters. But one paint lies
// in many places: two highlights on glass, shadows left and right, a dozen bits
// of background between leaves. Each becomes its own cluster with a slightly
// different color, and instead of a palette of twenty paints there are a
// thousand near-copies.
//
// Here clusters merge into PAINTS across the whole work, regardless of
// adjacency. Order — from the largest cluster to the smallest: large ones set
// the palette, small ones join paints already there. Weight decides, not the
// order of a scan.
//
// The threshold comes from weight, as in pass 2 from group size:
//     threshold = max(1, sqrt(min paint / weight) - 1) x median difference
//                 between cluster colors of this work, per axis
// Weight is counted over the WHOLE work: clusters of exactly the same color are
// summed first. A paint of five cells in the whole work is almost surely a
// leftover; a paint of five hundred is the author's, even if scattered.

const memory = @import("memory.zig");
const std = @import("std");

// A CLUSTER'S COLOR IS FOUR BYTES, straight RGBA (see pass 2). How much of a
// paint is there is judged beside lightness and tone, by the lightness
// threshold: a paint and nothing never merge. On a picture with no
// transparency alpha never differs, and nothing changes.
const CH = 4;

/// Alpha difference of two colors.
inline fn dAlpha(a: f64, b: f64) f64 {
    return if (a > b) a - b else b - a;
}

/// Splits a color difference into lightness (along the grey axis) and tone
/// (across it).
fn split(ar: f64, ag: f64, ab: f64, br: f64, bg: f64, bb: f64, dS: *f64, dT: *f64) void {
    const dr = ar - br;
    const dg = ag - bg;
    const db = ab - bb;
    const along = (dr + dg + db) / 1.7320508075688772;
    var across = dr * dr + dg * dg + db * db - along * along;
    if (across < 0) across = 0;
    dS.* = if (along < 0) -along else along;
    dT.* = @sqrt(across);
}

fn roundByte(v: f64) u8 {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return @intFromFloat(v + 0.5);
}

/// NEIGHBOURS ARE JUDGED STRICTER. Two paints whose areas touch are a border
/// the author drew: different paints on purpose. Two look-alike paints from
/// distant parts of the work are usually one paint split apart. So the
/// threshold between neighbours is multiplied by this: 1 — like any pair,
/// 0.5 — twice as strict, 0 — neighbours never merge.
var NEIGHBOUR_STRICTNESS: f64 = 0.5;
export fn setNeighbourStrictness(v: f64) void {
    NEIGHBOUR_STRICTNESS = if (v >= 0) v else 0;
}

/// DRIFT FROM SOURCE — a ceiling on the threshold in color units. A light
/// cluster gets a huge weight-based threshold and may drift far to a foreign
/// paint; this caps it whatever inflated it. 0 — no cap.
var MAX_DRIFT: f64 = 0;
export fn setMaxDrift(v: f64) void {
    MAX_DRIFT = if (v > 0) v else 0;
}

/// DRIFT FROM NEIGHBOURS — how much a border may grow, in color units. Barred
/// from its neighbour's paint, a cluster used to go to any paint that fit, and
/// a speck of brown appeared in the blue sky: a border the source never had.
/// Now a paint fits only if, against every laid neighbour's paint, the
/// difference is not bigger than it was in the source by more than this, for
/// lightness and for tone apart. No paint fits — the cluster starts its own.
/// 0 — no cap. The full palette (max paints) pours past it, as it pours past
/// every threshold.
var NEIGHBOUR_DRIFT: f64 = 0;
export fn setNeighbourDrift(v: f64) void {
    NEIGHBOUR_DRIFT = if (v > 0) v else 0;
}

var PAINTS: u32 = 0; // how many paints came out
// Paint numbers in use, the absorbed ones included: when paints merge (max
// paints), the living ones keep their numbers, with gaps below them.
var SLOTS: u32 = 0;

/// Merging clusters into paints.
///   label    — cluster of each cell (pass 2 output), `total` long;
///   clusters — how many clusters there are;
///   color    — color of each cluster, four bytes (RGBA);
///   mS, mT   — median difference between cluster colors: the unit;
///   min_paint — weight from which a paint stands on its own;
///   max_paints — how many paints to keep at most; 0 — no limit;
///   out      — color of each CELL after merging (four bytes);
///   target   — paint number of each cluster (u32).
/// Returns the number of paints, in one call.
export fn pass3(
    label: [*]const i32,
    total: usize,
    NX_3: usize,
    NY_3: usize,
    clusters: u32,
    color: [*]const u8,
    mS: f64,
    mT: f64,
    min_paint: u32,
    max_paints: u32,
    out: [*]u8,
    target: [*]u32,
) u32 {
    if (pass3Begin(label, total, NX_3, NY_3, clusters, color, mS, mT, min_paint, max_paints, out, target) != 1) return 0;
    _ = pass3Clusters(clusters);
    return pass3End();
}

/// THE PASS IN PARTS, like passes 1 and 2: begun (weights, order, neighbours),
/// its clusters laid into paints a number at a time — from the largest to the
/// smallest — and ended (the cells painted). Between the parts the page may
/// show the paints as they stand (pass3Preview). The result is that of one
/// whole call.
const NB = 64; // neighbours kept for each cluster (was 8: a big cluster lost most of its neighbours)
const Pass = struct {
    label: [*]const i32 = undefined,
    total: usize = 0,
    gg: usize = 0,
    color: [*]const u8 = undefined,
    mS: f64 = 0,
    mT: f64 = 0,
    min_paint: u32 = 0,
    max_paints: u32 = 0,
    out: [*]u8 = undefined,
    target: [*]u32 = undefined,
    size: [*]u32 = undefined,
    order: [*]u32 = undefined,
    psum: [*]f64 = undefined,
    pweight: [*]f64 = undefined,
    paint_weight: [*]u32 = undefined,
    nbr: [*]u32 = undefined,
    nnb: [*]u32 = undefined,
    moved: [*]u32 = undefined,
    assigned: [*]u8 = undefined,
    living: [*]u32 = undefined, // the paints not absorbed, their numbers going up
    beside: [*]u32 = undefined, // the last cluster (+1) a paint was seen beside
    mate: [*]u32 = undefined, // see PAIRS
    mate_cost: [*]f64 = undefined,
    paired: bool = false,
    n_paints: usize = 0,
    alive: usize = 0,
    q: usize = 0,
};
var T: Pass = .{};

// PAIRS — for the palette limit. Which two paints are the cheapest to merge
// was asked of every pair anew for every cluster that found no paint. But one
// cluster changes one paint: every other pair costs what it did. So each paint
// keeps its MATE — the paint of a higher number it is cheapest to merge with —
// and a changed paint is asked about alone. Of equal costs the first pair in
// the order of numbers wins, as in a search through all of them.
const NONE: u32 = 0xffffffff;

fn mergeCost(a: usize, b: usize) f64 {
    var dS: f64 = 0;
    var dT: f64 = 0;
    const wa = T.pweight[a];
    const wb = T.pweight[b];
    split(T.psum[a * CH] / wa, T.psum[a * CH + 1] / wa, T.psum[a * CH + 2] / wa,
        T.psum[b * CH] / wb, T.psum[b * CH + 1] / wb, T.psum[b * CH + 2] / wb, &dS, &dT);
    const dA = dAlpha(T.psum[a * CH + 3] / wa, T.psum[b * CH + 3] / wb);
    return @min(wa, wb) * @sqrt(dS * dS + dT * dT + dA * dA);
}

/// The mate of the paint at place `at` among the living, found anew.
fn findMate(at: usize, alive: usize) void {
    const a = T.living[at];
    var cost: f64 = 1e30;
    var mate: u32 = NONE;
    for (T.living[at + 1 .. alive]) |b| {
        const d = mergeCost(a, b);
        if (d < cost) {
            cost = d;
            mate = b;
        }
    }
    T.mate[a] = mate;
    T.mate_cost[a] = cost;
}

/// Paint x has changed (or come, or gone): only what stands on it is asked.
fn pairChanged(x: usize, alive: usize) void {
    if (!T.paired) return;
    const there = T.pweight[x] > 0;
    for (T.living[0..alive], 0..) |a, at| {
        if (a > x) break;
        if (a == x) {
            findMate(at, alive);
            break;
        }
        const d = if (there) mergeCost(a, x) else 1e30;
        if (T.mate[a] == @as(u32, @intCast(x))) {
            // still the cheapest, or the others are asked too
            if (d <= T.mate_cost[a]) T.mate_cost[a] = d else findMate(at, alive);
        } else if (d < T.mate_cost[a] or (d == T.mate_cost[a] and d < 1e30 and x < T.mate[a])) {
            T.mate[a] = @intCast(x);
            T.mate_cost[a] = d;
        }
    }
}

/// Begins pass 3: the same arguments as pass3. Returns 1, or 0 — nothing to do.
export fn pass3Begin(
    label: [*]const i32,
    total: usize,
    NX_3: usize,
    NY_3: usize,
    clusters: u32,
    color: [*]const u8,
    mS: f64,
    mT: f64,
    min_paint: u32,
    max_paints: u32,
    out: [*]u8,
    target: [*]u32,
) u32 {
    const gg = @as(usize, clusters);
    T.gg = 0;
    // A pass that fails to begin leaves no paints of the one before.
    PAINTS = 0;
    SLOTS = 0;
    if (gg == 0 or total == 0) {
        PAINTS = 0;
        return 0;
    }

    // CLUSTER WEIGHT — how many cells it holds. It sets the order.
    const size_a = memory.alloc(gg * 4);
    const order_a = memory.alloc(gg * 4);
    // palette: color sum and weight of each paint (the mean is kept on the fly)
    const psum_a = memory.alloc(gg * CH * 8);
    const pweight_a = memory.alloc(gg * 8);
    if (size_a == 0 or order_a == 0 or psum_a == 0 or pweight_a == 0) return 0;
    const size = @as([*]u32, @ptrFromInt(size_a));
    const order = @as([*]u32, @ptrFromInt(order_a));
    const psum = @as([*]f64, @ptrFromInt(psum_a));
    const pweight = @as([*]f64, @ptrFromInt(pweight_a));

    var i: usize = 0;
    while (i < gg) : (i += 1) size[i] = 0;
    var c: usize = 0;
    while (c < total) : (c += 1) {
        const g = label[c];
        if (g < 0) continue;
        const gu = @as(usize, @intCast(g));
        if (gu < gg) size[gu] += 1;
    }

    i = 0;
    while (i < gg) : (i += 1) order[i] = @intCast(i);
    const By = struct {
        fn larger(r: [*]u32, a: u32, b: u32) bool {
            return r[@as(usize, a)] > r[@as(usize, b)];
        }
        fn byColor(k: [*]u32, a: u32, b: u32) bool {
            return k[@as(usize, a)] < k[@as(usize, b)];
        }
    };
    std.mem.sort(u32, order[0..gg], size, By.larger);

    // WEIGHT OF THE PAINT, NOT OF THE CLUSTER: clusters of exactly the same
    // color are one paint, and their weights are summed.
    const key_a = memory.alloc(gg * 4);
    const bycolor_a = memory.alloc(gg * 4);
    const pw_a = memory.alloc(gg * 4);
    if (key_a == 0 or bycolor_a == 0 or pw_a == 0) return 0;
    const key = @as([*]u32, @ptrFromInt(key_a));
    const bycolor = @as([*]u32, @ptrFromInt(bycolor_a));
    const paint_weight = @as([*]u32, @ptrFromInt(pw_a));
    i = 0;
    while (i < gg) : (i += 1) {
        key[i] = (@as(u32, color[i * CH + 3]) << 24) | (@as(u32, color[i * CH]) << 16) |
            (@as(u32, color[i * CH + 1]) << 8) | @as(u32, color[i * CH + 2]);
        bycolor[i] = @intCast(i);
        paint_weight[i] = size[i];
    }
    std.mem.sort(u32, bycolor[0..gg], key, By.byColor);
    {
        var a2: usize = 0;
        while (a2 < gg) {
            var b2 = a2 + 1;
            var sum: u32 = size[@as(usize, bycolor[a2])];
            while (b2 < gg and key[@as(usize, bycolor[b2])] == key[@as(usize, bycolor[a2])]) : (b2 += 1) {
                sum += size[@as(usize, bycolor[b2])];
            }
            var c2 = a2;
            while (c2 < b2) : (c2 += 1) paint_weight[@as(usize, bycolor[c2])] = sum;
            a2 = b2;
        }
    }

    // NEIGHBOURS OF EACH CLUSTER — up to NB, sharing a side.
    const nb_a = memory.alloc(gg * NB * 4);
    const nnb_a = memory.alloc(gg * 4);
    if (nb_a == 0 or nnb_a == 0) return 0;
    const nbr = @as([*]u32, @ptrFromInt(nb_a));
    const nnb = @as([*]u32, @ptrFromInt(nnb_a));
    i = 0;
    while (i < gg) : (i += 1) nnb[i] = 0;
    {
        var y: usize = 0;
        while (y < NY_3) : (y += 1) {
            var x: usize = 0;
            while (x < NX_3) : (x += 1) {
                const c2 = y * NX_3 + x;
                const g1 = label[c2];
                if (g1 < 0 or @as(usize, @intCast(g1)) >= gg) continue;
                const gu1 = @as(usize, @intCast(g1));
                var d: usize = 0;
                while (d < 2) : (d += 1) {
                    const t = if (d == 0) (if (x + 1 < NX_3) c2 + 1 else continue) else (if (y + 1 < NY_3) c2 + NX_3 else continue);
                    const g2 = label[t];
                    if (g2 < 0 or g2 == g1 or @as(usize, @intCast(g2)) >= gg) continue;
                    const gu2 = @as(usize, @intCast(g2));
                    // both ways, once each
                    for ([_][2]usize{ .{ gu1, gu2 }, .{ gu2, gu1 } }) |pair| {
                        const a3 = pair[0];
                        const b3 = pair[1];
                        if (nnb[a3] >= NB) continue;
                        var known = false;
                        var q3: usize = 0;
                        while (q3 < nnb[a3]) : (q3 += 1) {
                            if (nbr[a3 * NB + q3] == @as(u32, @intCast(b3))) {
                                known = true;
                                break;
                            }
                        }
                        if (!known) {
                            nbr[a3 * NB + nnb[a3]] = @intCast(b3);
                            nnb[a3] += 1;
                        }
                    }
                }
            }
        }
    }

    // FROM LARGE TO SMALL. A cluster joins the closest paint that fits both
    // thresholds, otherwise it starts its own. `moved` records where a paint
    // went when it was merged into another to make room.
    const mv_a = memory.alloc(gg * 4);
    if (mv_a == 0) return 0;
    const moved = @as([*]u32, @ptrFromInt(mv_a));
    i = 0;
    while (i < gg) : (i += 1) moved[i] = @intCast(i);

    const done_a = memory.alloc(gg);
    if (done_a == 0) return 0;
    const assigned = @as([*]u8, @ptrFromInt(done_a));
    i = 0;
    while (i < gg) : (i += 1) assigned[i] = 0;
    const lv_a = memory.alloc(gg * 4);
    const bs_a = memory.alloc(gg * 4);
    const mt_a = memory.alloc(gg * 4);
    const mc_a = memory.alloc(gg * 8);
    if (lv_a == 0 or bs_a == 0 or mt_a == 0 or mc_a == 0) return 0;
    const beside = @as([*]u32, @ptrFromInt(bs_a));
    @memset(beside[0..gg], 0);
    T = .{ .label = label, .total = total, .gg = gg, .color = color, .mS = mS, .mT = mT,
        .min_paint = min_paint, .max_paints = max_paints, .out = out, .target = target,
        .size = size, .order = order, .psum = psum, .pweight = pweight,
        .paint_weight = paint_weight, .nbr = nbr, .nnb = nnb, .moved = moved,
        .assigned = assigned, .living = @ptrFromInt(lv_a), .beside = beside,
        .mate = @ptrFromInt(mt_a), .mate_cost = @ptrFromInt(mc_a), .paired = false,
        .n_paints = 0, .alive = 0, .q = 0 };
    return 1;
}

/// Lays the next `count` clusters into paints. Returns 1 — clusters are left;
/// 3 — all laid (call pass3End).
export fn pass3Clusters(count: u32) u32 {
    const gg = T.gg;
    const color = T.color;
    const mS = T.mS;
    const mT = T.mT;
    const min_paint = T.min_paint;
    const max_paints = T.max_paints;
    const target = T.target;
    const size = T.size;
    const order = T.order;
    const psum = T.psum;
    const pweight = T.pweight;
    const paint_weight = T.paint_weight;
    const nbr = T.nbr;
    const nnb = T.nnb;
    const moved = T.moved;
    const assigned = T.assigned;
    const living = T.living;
    const beside = T.beside;
    var n_paints = T.n_paints;
    var alive = T.alive;
    var q = T.q;
    const last = @min(gg, q + @as(usize, count));
    while (q < last) : (q += 1) {
        const g = @as(usize, order[q]);
        if (size[g] == 0) {
            target[g] = 0;
            continue;
        }
        const r = @as(f64, @floatFromInt(color[g * CH]));
        const gc = @as(f64, @floatFromInt(color[g * CH + 1]));
        const b = @as(f64, @floatFromInt(color[g * CH + 2]));
        const al = @as(f64, @floatFromInt(color[g * CH + 3]));
        // MARGIN BY WEIGHT, as in pass 2, but never below one unit: even the
        // largest paint forgives its neighbour one median difference.
        var margin: f64 = 1;
        if (min_paint > 1) {
            const N = @as(f64, @floatFromInt(min_paint));
            const m = @as(f64, @floatFromInt(@max(1, paint_weight[g])));
            if (m < N) {
                const z = @sqrt(N / m) - 1;
                if (z > 1) margin = z;
            }
        }
        var pY = margin * mS;
        var pT = margin * mT;
        if (MAX_DRIFT > 0) {
            if (pY > MAX_DRIFT) pY = MAX_DRIFT;
            if (pT > MAX_DRIFT) pT = MAX_DRIFT;
        }
        // THE BORDER WITH EACH LAID NEIGHBOUR, as it was in the source and the
        // paint that neighbour stands in now: a paint for this cluster must not
        // make that border grow by more than NEIGHBOUR_DRIFT.
        var nb_n: usize = 0;
        var nb_pr: [NB]f64 = undefined;
        var nb_pg: [NB]f64 = undefined;
        var nb_pb: [NB]f64 = undefined;
        var nb_s0: [NB]f64 = undefined;
        var nb_t0: [NB]f64 = undefined;
        if (NEIGHBOUR_DRIFT > 0) {
            var q4: usize = 0;
            while (q4 < nnb[g]) : (q4 += 1) {
                const sg = @as(usize, nbr[g * NB + q4]);
                if (assigned[sg] != 1) continue;
                var ks = @as(usize, target[sg]);
                while (moved[ks] != @as(u32, @intCast(ks))) ks = @as(usize, moved[ks]);
                const ws = pweight[ks];
                if (ws <= 0) continue;
                nb_pr[nb_n] = psum[ks * CH] / ws;
                nb_pg[nb_n] = psum[ks * CH + 1] / ws;
                nb_pb[nb_n] = psum[ks * CH + 2] / ws;
                split(r, gc, b, @floatFromInt(color[sg * CH]), @floatFromInt(color[sg * CH + 1]),
                    @floatFromInt(color[sg * CH + 2]), &nb_s0[nb_n], &nb_t0[nb_n]);
                nb_n += 1;
            }
        }
        // the paints its laid neighbours went into: marked once, not looked for
        // through all the neighbours again for every paint
        for (nbr[g * NB .. g * NB + nnb[g]]) |sg| {
            if (assigned[sg] == 1) beside[target[sg]] = @intCast(g + 1);
        }
        var best: usize = n_paints;
        var best_d: f64 = 1e30;
        for (living[0..alive]) |k| { // (the absorbed ones are not among them)
            const w = pweight[k];
            var dS: f64 = 0;
            var dT: f64 = 0;
            split(r, gc, b, psum[k * CH] / w, psum[k * CH + 1] / w, psum[k * CH + 2] / w, &dS, &dT);
            const dA = dAlpha(al, psum[k * CH + 3] / w);
            // the borders this paint would draw with the laid neighbours
            if (nb_n > 0) {
                var grows = false;
                var q5: usize = 0;
                while (q5 < nb_n) : (q5 += 1) {
                    var s1: f64 = 0;
                    var t1: f64 = 0;
                    split(psum[k * CH] / w, psum[k * CH + 1] / w, psum[k * CH + 2] / w,
                        nb_pr[q5], nb_pg[q5], nb_pb[q5], &s1, &t1);
                    if (s1 - nb_s0[q5] > NEIGHBOUR_DRIFT or t1 - nb_t0[q5] > NEIGHBOUR_DRIFT) {
                        grows = true;
                        break;
                    }
                }
                if (grows) continue;
            }
            // a neighbouring paint is judged stricter: it is a border, not a copy
            const kf: f64 = if (beside[k] == @as(u32, @intCast(g + 1))) NEIGHBOUR_STRICTNESS else 1;
            // "not more than", not "less than": two identical colors differ by
            // zero, and zero fits any threshold.
            const fits = dS <= pY * kf and dT <= pT * kf and dA <= pY * kf;
            const d = dS * dS + dT * dT + dA * dA;
            if (fits and d < best_d) {
                best_d = d;
                best = k;
            }
        }
        // A PALETTE LIMIT THAT THINKS. When the palette is full, two costs are
        // compared — "weight x difference", how many cells change and by how
        // much: pour the newcomer into its closest paint, or merge the two most
        // alike paints already there and give the place to the newcomer.
        if (best == n_paints and max_paints > 0 and alive >= @as(usize, max_paints)) {
            // cost of pouring in: the closest paint and the distance to it
            var cost_pour: f64 = 1e30;
            for (living[0..alive]) |k| {
                const w = pweight[k];
                var dS: f64 = 0;
                var dT: f64 = 0;
                split(r, gc, b, psum[k * CH] / w, psum[k * CH + 1] / w, psum[k * CH + 2] / w, &dS, &dT);
                const dA = dAlpha(al, psum[k * CH + 3] / w);
                const d = @sqrt(dS * dS + dT * dT + dA * dA);
                if (d < best_d) {
                    best_d = d;
                    best = k;
                    cost_pour = @as(f64, @floatFromInt(size[g])) * d;
                }
            }
            // cost of merging the most alike pair (see PAIRS)
            if (!T.paired) {
                T.paired = true;
                var at: usize = 0;
                while (at < alive) : (at += 1) findMate(at, alive);
            }
            var pa_k: usize = n_paints;
            var pb_k: usize = n_paints;
            var cost_pair: f64 = 1e30;
            for (living[0..alive]) |a| {
                if (T.mate_cost[a] < cost_pair) {
                    cost_pair = T.mate_cost[a];
                    pa_k = a;
                    pb_k = T.mate[a];
                }
            }
            if (cost_pair < cost_pour and pa_k < n_paints and pb_k < n_paints) {
                // merge the pair: the lighter goes into the heavier, a place frees up
                const heavy = if (pweight[pa_k] >= pweight[pb_k]) pa_k else pb_k;
                const light = if (heavy == pa_k) pb_k else pa_k;
                var ch: usize = 0;
                while (ch < CH) : (ch += 1) psum[heavy * CH + ch] += psum[light * CH + ch];
                pweight[heavy] += pweight[light];
                pweight[light] = 0;
                moved[light] = @intCast(heavy);
                var at: usize = 0;
                while (living[at] != light) at += 1;
                while (at + 1 < alive) : (at += 1) living[at] = living[at + 1];
                alive -= 1;
                pairChanged(light, alive);
                pairChanged(heavy, alive);
                best = n_paints; // the newcomer starts its own paint
            }
        }
        const w_g = @as(f64, @floatFromInt(size[g]));
        if (best == n_paints) {
            psum[n_paints * CH] = r * w_g;
            psum[n_paints * CH + 1] = gc * w_g;
            psum[n_paints * CH + 2] = b * w_g;
            psum[n_paints * CH + 3] = al * w_g;
            pweight[n_paints] = w_g;
            target[g] = @intCast(n_paints);
            assigned[g] = 1;
            living[alive] = @intCast(n_paints);
            n_paints += 1;
            alive += 1;
            pairChanged(n_paints - 1, alive);
        } else {
            psum[best * CH] += r * w_g;
            psum[best * CH + 1] += gc * w_g;
            psum[best * CH + 2] += b * w_g;
            psum[best * CH + 3] += al * w_g;
            pweight[best] += w_g;
            target[g] = @intCast(best);
            assigned[g] = 1;
            pairChanged(best, alive);
        }
    }
    T.n_paints = n_paints;
    T.alive = alive;
    T.q = last;
    return if (last >= gg) 3 else 1;
}

/// THE PAINTS AS THEY STAND, for the eye only, drawn OVER a picture (RGBA,
/// four bytes a cell): a cell whose cluster is already laid into a paint gets
/// that paint's color so far; the rest is left as it was.
export fn pass3Preview(rgba: [*]u8) void {
    var c: usize = 0;
    while (c < T.total) : (c += 1) {
        const g = T.label[c];
        if (g < 0 or @as(usize, @intCast(g)) >= T.gg) continue;
        const gu = @as(usize, @intCast(g));
        if (T.assigned[gu] == 0) continue;
        var k = @as(usize, T.target[gu]);
        while (T.moved[k] != @as(u32, @intCast(k))) k = @as(usize, T.moved[k]);
        const w = T.pweight[k];
        if (w <= 0) continue;
        var ch: usize = 0;
        while (ch < CH) : (ch += 1) rgba[c * 4 + ch] = roundByte(T.psum[k * CH + ch] / w);
    }
}

/// Ends pass 3: every cell painted with its paint. Returns the number of paints.
export fn pass3End() u32 {
    if (T.gg == 0) return 0;
    const label = T.label;
    const total = T.total;
    const gg = T.gg;
    const out = T.out;
    const target = T.target;
    const moved = T.moved;
    const pweight = T.pweight;
    const psum = T.psum;
    const alive = T.alive;
    var c: usize = 0;

    // PAINT THE CELLS.
    while (c < total) : (c += 1) {
        const g = label[c];
        if (g < 0 or @as(usize, @intCast(g)) >= gg) {
            var ch: usize = 0;
            while (ch < CH) : (ch += 1) out[c * CH + ch] = 0;
            continue;
        }
        var k = @as(usize, target[@as(usize, @intCast(g))]);
        while (moved[k] != @as(u32, @intCast(k))) k = @as(usize, moved[k]);
        target[@as(usize, @intCast(g))] = @intCast(k);
        const w = pweight[k];
        var ch: usize = 0;
        while (ch < CH) : (ch += 1) out[c * CH + ch] = roundByte(psum[k * CH + ch] / w);
    }

    PAINTS = @intCast(alive);
    SLOTS = @intCast(T.n_paints);
    return @intCast(alive);
}

/// The palette for the page: color and weight of each paint in a row —
/// r, g, b, a, cells.
const PW = 5;
var PALETTE: [4096 * PW]f64 = undefined;
export fn paletteAddress() usize {
    return @intFromPtr(&PALETTE);
}

/// Fills PALETTE from the result of the last merge.
export fn gatherPalette(label: [*]const i32, total: usize, target: [*]const u32, clusters: u32, color: [*]const u8) u32 {
    const gg = @as(usize, clusters);
    // every number in use: a paint may live above an absorbed one
    const n = @min(@as(usize, SLOTS), 4096);
    var i: usize = 0;
    while (i < n * PW) : (i += 1) PALETTE[i] = 0;
    var c: usize = 0;
    while (c < total) : (c += 1) {
        const g = label[c];
        if (g < 0 or @as(usize, @intCast(g)) >= gg) continue;
        const k = @as(usize, target[@as(usize, @intCast(g))]);
        if (k >= n) continue;
        const gu = @as(usize, @intCast(g));
        var ch: usize = 0;
        while (ch < CH) : (ch += 1) PALETTE[k * PW + ch] += @floatFromInt(color[gu * CH + ch]);
        PALETTE[k * PW + 4] += 1;
    }
    i = 0;
    while (i < n) : (i += 1) {
        const w = PALETTE[i * PW + 4];
        if (w > 0) {
            var ch: usize = 0;
            while (ch < CH) : (ch += 1) PALETTE[i * PW + ch] /= w;
        }
    }
    return @intCast(n);
}
