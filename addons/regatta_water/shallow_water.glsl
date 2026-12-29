#[compute]
#version 450

// One time step of the shallow water equations over the gutter.
//
// The gutter is a grid of cells. Each holds a depth of water and how much of
// it is moving along and across the street. Every step, water is traded
// between neighbouring cells by the laws that govern thin sheets of flowing
// water: gravity pulls it down the slope of the bed and of its own surface,
// its momentum carries it on, and the roughness of the bed holds it back.
// Nothing about the current is scripted. Pools, backwater behind a dam, the
// thin fast sheet over a drop, the standing wave below it, the surge when a
// dam goes and the wash from a car all come out of these few lines.
//
// The scheme is a second order finite volume method: a limited linear
// reconstruction in each cell, hydrostatic reconstruction at each face
// (Audusse et al. 2004), an HLL flux and Heun's method in time. It keeps still
// water still over any bed, never makes depth negative, and copes with dry
// ground, steps and walls. Next to dry ground it drops to first order.
//
// Each step is two passes. The predictor applies fluxes only. The corrector
// averages the two and then applies feeds, drains, brushes, wind and friction
// once, so their exact integrals still hold.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

// depth, depth * speed along, depth * speed across, foam
layout(rgba32f, set = 0, binding = 0) uniform restrict readonly image2D state_in;
layout(rgba32f, set = 0, binding = 1) uniform restrict writeonly image2D state_out;
// bed height, Manning roughness, steady inflow (m/s), storm inflow (m/s at full storm)
layout(rgba32f, set = 0, binding = 2) uniform restrict readonly image2D bed_map;
// speed along and across of inflowing water, drain rate (1/s), its temperature (C)
layout(rgba32f, set = 0, binding = 3) uniform restrict readonly image2D aux_map;

const int BRUSHES = 12;
const int PADDLES = 48;

layout(set = 0, binding = 4, std140) uniform Params {
	float dt;
	float dx;
	float dy;
	float storm;
	float inflow_depth;
	float inflow_low;
	float inflow_slope;
	float gravity;
	float dry;
	float max_speed;
	float brush_count;
	float offset_min;
	// centre distance, centre offset, reach along, reach across
	vec4 brush_place[BRUSHES];
	// water added (m/s), its speed along, its speed across, shove (1/s)
	vec4 brush_push[BRUSHES];
	// uniform wind at 10 m in grid axes (m/s), paddle count, air/water density ratio times Cd
	vec4 wind;
	// the box all the paddles lie in: least distance and offset, greatest distance and offset
	vec4 paddle_box;
	// centre distance, centre offset, reach along, reach across
	vec4 paddle_place[PADDLES];
	// its own speed along and across, hold on the water (m/s), pressure head (m)
	vec4 paddle_push[PADDLES];
	// outward and tangential speeds (m/s), temperature of added water (C), unused
	vec4 brush_more[BRUSHES];
	// closed tank, spatial wind enabled, reconstruction (1 full, 0 first order), shear mixing
	vec4 options;
	// inlet temperature, air temperature, surface exchange (m/s), laminar film drag on
	vec4 heat;
} p;

layout(set = 0, binding = 5) uniform sampler2D air_map;
// Effective bed, drag-weighted hull velocity, drag rate.
layout(rgba32f, set = 0, binding = 6) uniform restrict image2D forcing;
// Heun averaging: the state at the start of the step.
layout(rgba32f, set = 0, binding = 7) uniform restrict readonly image2D state_base;
// Carried scalars, stored as depth * value: temperature (C), dye, spare, spare.
layout(rgba32f, set = 0, binding = 8) uniform restrict readonly image2D carry_in;
layout(rgba32f, set = 0, binding = 9) uniform restrict writeonly image2D carry_out;
layout(rgba32f, set = 0, binding = 10) uniform restrict readonly image2D carry_base;
layout(push_constant, std430) uniform Pass { int prepare; float blend; } pass_id;

struct Side { float h; float bed; vec2 u; vec2 c; };

float limit1(float a, float b) {
	// Monotonised central: sharper than minmod, still never overshoots.
	return a * b <= 0.0 ? 0.0 : sign(a) * min(min(1.5 * abs(a), 1.5 * abs(b)), 0.5 * abs(a + b));
}
vec2 limit2(vec2 a, vec2 b) { return vec2(limit1(a.x, b.x), limit1(a.y, b.y)); }

// A cell seen along one axis. u.x is the speed across the faces on that axis.
Side cell(ivec2 at, ivec2 axis, int off, ivec2 last, bool closed) {
	ivec2 q = at + axis * off;
	float flip = 1.0;
	bool along = axis.x == 1;
	int beyond = 0;
	if (along) {
		if (q.x < 0) { if (closed) { q.x = -1 - q.x; flip = -1.0; } else { beyond = -q.x; q.x = 0; } }
		if (q.x > last.x) { if (closed) { q.x = 2 * last.x + 1 - q.x; flip = -1.0; } else { beyond = q.x - last.x; q.x = last.x; } }
	} else {
		if (q.y < 0) { q.y = -1 - q.y; flip = -1.0; }
		if (q.y > last.y) { q.y = 2 * last.y + 1 - q.y; flip = -1.0; }
	}
	vec4 s = imageLoad(state_in, q);
	vec2 u = s.x > p.dry ? s.yz / s.x : vec2(0.0);
	if (!along) u = u.yx;
	u.x *= flip;
	float bed = imageLoad(forcing, q).x;
	if (beyond > 0) {
		// An open end carries on at the slope of the last two cells. Water
		// may leave over the far one but never comes back.
		if (q.x > 0) u.x = abs(u.x);
		float inside = imageLoad(forcing, q.x > 0 ? q - axis : q + axis).x;
		float rise = float(beyond) * (bed - inside);
		bed += q.x > 0 ? min(rise, 0.0) : rise;
	}
	return Side(s.x, bed, u, s.x > p.dry ? imageLoad(carry_in, q).xy / s.x : vec2(0.0));
}

// Values of cell c at its lower and upper faces. Reconstructs the free
// surface and the depth, and gets the bed from their difference, so a still
// lake stays still and a smooth slope has no steps in it.
void faces(Side l, Side c, Side r, out Side lo, out Side hi) {
	lo = c; hi = c;
	if (p.options.z <= 0.0 || min(l.h, min(c.h, r.h)) < 0.0002) return;
	// Where the bed steps by more than the depth, only an even slope is
	// trusted. Rubble finer than the grid falls back to first order.
	float fall = c.bed - l.bed, next = r.bed - c.bed;
	float most = max(abs(fall), abs(next));
	float even = fall * next > 0.0 ? min(abs(fall), abs(next)) / most : 0.0;
	float trust = 0.5 * p.options.z * mix(1.0, smoothstep(0.4, 0.8, even), smoothstep(0.5, 1.0, most / c.h));
	float dh = trust * limit1(c.h - l.h, r.h - c.h);
	float de = trust * limit1(c.h + c.bed - l.h - l.bed, r.h + r.bed - c.h - c.bed);
	vec2 du = trust * limit2(c.u - l.u, r.u - c.u);
	vec2 dc = trust * limit2(c.c - l.c, r.c - c.c);
	lo.h = c.h - dh; hi.h = c.h + dh;
	float eta = c.h + c.bed;
	lo.bed = eta - de - lo.h; hi.bed = eta + de - hi.h;
	// Weighted so the pair of faces carries exactly the cell's momentum.
	lo.u = c.u - du * hi.h / c.h; hi.u = c.u + du * lo.h / c.h;
	lo.c = c.c - dc * hi.h / c.h; hi.c = c.c + dc * lo.h / c.h;
}

// HLL flux of (depth, normal momentum, tangential momentum) and scalars.
vec3 trade(Side L, Side R, out float push_left, out float push_right, out vec2 carried) {
	float g = p.gravity;
	float top = max(L.bed, R.bed);
	float hl = max(L.h + L.bed - top, 0.0);
	float hr = max(R.h + R.bed - top, 0.0);
	push_left = 0.5 * g * (L.h * L.h - hl * hl);
	push_right = 0.5 * g * (R.h * R.h - hr * hr);
	carried = vec2(0.0);
	bool dl = hl <= p.dry, dr = hr <= p.dry;
	if (dl && dr) return vec3(0.0);
	float cl = sqrt(g * hl), cr = sqrt(g * hr);
	float slow = min(L.u.x - cl, R.u.x - cr), fast = max(L.u.x + cl, R.u.x + cr);
	if (dl) { slow = R.u.x - 2.0 * cr; fast = R.u.x + cr; }
	else if (dr) { slow = L.u.x - cl; fast = L.u.x + 2.0 * cl; }
	vec2 fl = vec2(hl * L.u.x, hl * L.u.x * L.u.x + 0.5 * g * hl * hl);
	vec2 fr = vec2(hr * R.u.x, hr * R.u.x * R.u.x + 0.5 * g * hr * hr);
	vec2 f;
	if (slow >= 0.0) f = fl;
	else if (fast <= 0.0) f = fr;
	else f = (fast * fl - slow * fr + slow * fast * (vec2(hr, hr * R.u.x) - vec2(hl, hl * L.u.x))) / (fast - slow);
	bool from_left = f.x >= 0.0;
	carried = f.x * (from_left ? L.c : R.c);
	return vec3(f, f.x * (from_left ? L.u.y : R.u.y));
}

// Sideways mixing between two cells, from a mixing length set by cell width.
float mixing(Side a, Side b) {
	float h = min(a.h, b.h);
	if (h <= p.dry || p.options.w <= 0.0) return 0.0;
	return h * p.options.w * abs(b.u.y - a.u.y);
}

// A hull imposes an external pressure p = rho*g*head. Including head
// in hydrostatic reconstruction on BOTH sides of every face creates
// displacement and waves without adding or removing any water.
vec4 build_forcing(ivec2 at, vec2 place, float elevation) {
	vec4 accum = vec4(elevation, 0.0, 0.0, 0.0);
	if (place.x > p.paddle_box.x && place.x < p.paddle_box.z &&
			place.y > p.paddle_box.y && place.y < p.paddle_box.w) {
		vec3 local = imageLoad(state_in, at).xyz;
		vec2 current = local.yz / max(local.x, p.dry);
		for (int i = 0; i < PADDLES; i++) {
			if (float(i) >= p.wind.z) {
				break;
			}
			vec2 delta = (place - p.paddle_place[i].xy) / p.paddle_place[i].zw;
			float reach = max(1.0 - dot(delta, delta), 0.0);
			float drag = p.paddle_push[i].z;
			// Bias the pressure footprint toward the bow in the water frame.
			// The odd correction integrates to zero on a uniform current.
			vec2 slip = p.paddle_push[i].xy - current;
			float bow = dot(delta, slip) * inversesqrt(0.16 + dot(slip, slip));
			float head = p.paddle_push[i].w * (1.0 + 0.62 * bow * smoothstep(p.dry, 0.006, local.x));
			accum += vec4(head, drag * p.paddle_push[i].xy, drag) * (reach * reach);
		}
	}
	if (accum.w > 0.0) {
		accum.yz /= accum.w;
	}
	return accum;
}

void main() {
	ivec2 size = imageSize(state_in);
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	if (at.x >= size.x || at.y >= size.y) {
		return;
	}
	vec4 bed = imageLoad(bed_map, at);
	vec2 place = (vec2(at) + 0.5) * vec2(p.dx, p.dy) + vec2(0.0, p.offset_min);
	if (pass_id.prepare != 0) {
		imageStore(forcing, at, build_forcing(at, place, bed.x));
		return;
	}
	vec4 aux = imageLoad(aux_map, at);

	// The top of the block: the storm feeds the gutter here, at the depth and
	// speed water settles to on this slope.
	bool closed = p.options.x > 0.5;
	if (!closed && at.x == 0) {
		float depth = max(p.inflow_low + p.inflow_depth - bed.x, 0.0);
		float speed = min(p.max_speed, pow(depth, 2.0 / 3.0) * sqrt(max(p.inflow_slope, 0.0)) / max(bed.y, 1e-6));
		imageStore(state_out, at, vec4(depth, depth * speed, 0.0, 0.0));
		imageStore(carry_out, at, vec4(depth * p.heat.x, 0.0, 0.0, 0.0));
		return;
	}

	ivec2 last = size - 1;
	vec4 here = imageLoad(state_in, at);
	vec4 west = imageLoad(state_in, ivec2(max(at.x - 1, 0), at.y));
	vec4 east = imageLoad(state_in, ivec2(min(at.x + 1, last.x), at.y));
	vec4 south = imageLoad(state_in, ivec2(at.x, max(at.y - 1, 0)));
	vec4 north = imageLoad(state_in, ivec2(at.x, min(at.y + 1, last.y)));
	float feed = bed.z + bed.w * p.storm;

	// Most of the street is dry most of the time. Dry ground with dry
	// ground all round it and nothing arriving stays dry.
	// Is anything being poured or stirred here this step?
	bool brushed = false;
	for (int i = 0; i < BRUSHES; i++) {
		if (float(i) >= p.brush_count) {
			break;
		}
		vec2 from_brush = (place - p.brush_place[i].xy) / p.brush_place[i].zw;
		brushed = brushed || dot(from_brush, from_brush) < 1.0;
	}
	if (max(max(max(here.x, west.x), max(east.x, south.x)), north.x) <= p.dry && feed <= 0.0 && !brushed) {
		// Keep sub-threshold films, including water still draining away.
		float left_over = pass_id.blend > 0.0 ? exp(-max(aux.z, 0.0) * p.dt) : 1.0;
		vec4 rest = mix(vec4(here.x, 0.0, 0.0, 0.0), imageLoad(state_base, at) * vec4(1.0, 1.0, 1.0, 0.0), pass_id.blend);
		imageStore(state_out, at, rest * left_over);
		imageStore(carry_out, at, mix(imageLoad(carry_in, at), imageLoad(carry_base, at), pass_id.blend) * left_over);
		return;
	}

	// Past the side edges the world is a wall. Past the downstream end the
	// water simply runs on, and none ever comes back: water heading back up
	// the street there meets a wall too. Without that, a pool sloshing at
	// the bottom of the street would draw in water without end.
	if (at.x == 0) {
		west.y = -west.y;
	}
	if (at.x == last.x) {
		east.y = closed ? -east.y : abs(east.y);
	}
	if (at.y == 0) {
		south.z = -south.z;
	}
	if (at.y == last.y) {
		north.z = -north.z;
	}
	vec4 external_force = imageLoad(forcing, at);
	float bed_here = external_force.x;
	const ivec2 X = ivec2(1, 0);
	const ivec2 Y = ivec2(0, 1);
	float bed_west = imageLoad(forcing, max(at - X, ivec2(0))).x;
	float bed_east = imageLoad(forcing, min(at + X, last)).x;
	float bed_south = imageLoad(forcing, max(at - Y, ivec2(0))).x;
	float bed_north = imageLoad(forcing, min(at + Y, last)).x;
	vec3 w = vec3(bed_west + west.x, west.y / max(west.x, p.dry), west.x);
	vec3 e = vec3(bed_east + east.x, east.y / max(east.x, p.dry), east.x);
	vec3 s = vec3(bed_south + south.x, south.z / max(south.x, p.dry), south.x);
	vec3 n = vec3(bed_north + north.x, north.z / max(north.x, p.dry), north.x);
	float along = p.dt / p.dx;
	float across = p.dt / p.dy;
	Side lo, hi, junk, wh, el, sh, nl;
	float pa, pb;
	Side C = cell(at, X, 0, last, closed);
	Side W = cell(at, X, -1, last, closed), E = cell(at, X, 1, last, closed);
	faces(cell(at, X, -2, last, closed), W, C, junk, wh);
	faces(W, C, E, lo, hi);
	faces(C, E, cell(at, X, 2, last, closed), el, junk);
	vec2 cw, ce, cs, cn;
	vec3 from_west = trade(wh, lo, pa, pb, cw); float west_push = pb;
	vec3 to_east = trade(hi, el, pa, pb, ce); float east_push = pa;
	float bed_x = 0.5 * p.gravity * (lo.h + hi.h) * (lo.bed - hi.bed);
	float mw = mixing(W, C), me = mixing(C, E);
	from_west.z -= mw * (C.u.y - W.u.y); to_east.z -= me * (E.u.y - C.u.y);
	cw -= mw * (C.c - W.c); ce -= me * (E.c - C.c);
	Side D = cell(at, Y, 0, last, closed);
	Side S = cell(at, Y, -1, last, closed), N = cell(at, Y, 1, last, closed);
	faces(cell(at, Y, -2, last, closed), S, D, junk, sh);
	faces(S, D, N, lo, hi);
	faces(D, N, cell(at, Y, 2, last, closed), nl, junk);
	vec3 from_south = trade(sh, lo, pa, pb, cs); float south_push = pb;
	vec3 to_north = trade(hi, nl, pa, pb, cn); float north_push = pa;
	float bed_y = 0.5 * p.gravity * (lo.h + hi.h) * (lo.bed - hi.bed);
	float ms = mixing(S, D), mn = mixing(D, N);
	from_south.z -= ms * (D.u.y - S.u.y); to_north.z -= mn * (N.u.y - D.u.y);
	cs -= ms * (D.c - S.c); cn -= mn * (N.c - D.c);

	float depth = here.x - along * (to_east.x - from_west.x) - across * (to_north.x - from_south.x);
	vec2 moving = here.yz;
	moving.x -= along * ((to_east.y + east_push) - (from_west.y + west_push) - bed_x) + across * (to_north.z - from_south.z);
	moving.y -= along * (to_east.z - from_west.z) + across * ((to_north.y + north_push) - (from_south.y + south_push) - bed_y);
	vec4 carry = imageLoad(carry_in, at);
	carry.xy -= along * (ce - cw) + across * (cn - cs);
	depth = max(depth, 0.0);
	if (pass_id.blend <= 0.0) {
		// Predictor. Fluxes only: feeds, friction and wind act once, below.
		float pace = depth > p.dry ? length(moving) / depth : 0.0;
		moving *= depth > p.dry ? min(1.0, p.max_speed / max(pace, 1e-6)) : 0.0;
		imageStore(state_out, at, vec4(depth, moving, here.w));
		imageStore(carry_out, at, carry);
		return;
	}
	vec4 base = imageLoad(state_base, at);
	depth = mix(depth, base.x, pass_id.blend);
	moving = mix(moving, base.yz, pass_id.blend);
	carry = mix(carry, imageLoad(carry_base, at), pass_id.blend);

	// Water arriving from a hose, a pipe or the road, and water going down a drain.
	float arriving = feed * p.dt;
	depth += arriving;
	moving += arriving * aux.xy;
	carry.x += arriving * aux.w;
	if (aux.z > 0.0) {
		float kept = exp(-aux.z * p.dt);
		depth *= kept;
		moving *= kept;
		carry *= kept;
	}

	// Passing things: the wash from a car's tyre, a frog jumping in.
	float stirred = 0.0;
	for (int i = 0; i < BRUSHES; i++) {
		if (float(i) >= p.brush_count) {
			break;
		}
		vec2 from_middle = place - p.brush_place[i].xy;
		vec2 from_centre = from_middle / p.brush_place[i].zw;
		float reach = max(1.0 - dot(from_centre, from_centre), 0.0);
		if (reach <= 0.0) {
			continue;
		}
		reach *= reach;
		// Water that lands from above has nowhere to go but outward, so
		// it leaves the middle of the landing in every direction.
		float out_by = length(from_centre);
		vec2 arriving_at = p.brush_push[i].yz;
		if (out_by > 0.001) {
			// The core turns as one body, with a finite velocity at the centre.
			vec2 radial = normalize(from_middle) * min(out_by * 2.0, 1.0);
			arriving_at += radial * p.brush_more[i].x + vec2(-radial.y, radial.x) * p.brush_more[i].y;
		}
		float added = p.brush_push[i].x * p.dt * reach;
		depth += added;
		moving += added * arriving_at;
		carry.x += added * p.brush_more[i].z;
		float shove = clamp(p.brush_push[i].w * p.dt * reach, 0.0, 1.0);
		moving = mix(moving, depth * arriving_at, shove);
		stirred = max(stirred, reach * min(p.brush_push[i].w * 0.02 + p.brush_push[i].x * 2.5, 0.85));
	}

	// Overlapping patches relax toward their drag-weighted mean.
	if (depth > p.dry && external_force.w > 0.0) {
		float held = 1.0 - exp(-external_force.w * p.dt / max(depth, 0.002));
		float slip = length(external_force.yz - moving / depth);
		stirred = max(stirred, smoothstep(0.18, 1.0, slip) * smoothstep(0.0, 0.035, external_force.w));
		moving = mix(moving, depth * external_force.yz, held);
	}

	// The bed drags on the water: Manning's law, strongest where it runs thin.
	float foam = 0.0;
	if (depth > p.dry) {
		// And the wind drags on its top.
		vec2 air = p.wind.xy;
		if (p.options.y > 0.5) {
			air = textureLod(air_map, (vec2(at) + 0.5) / vec2(size), 0.0).xy;
		}
		// Relative wind stress. Integrate quadratic relaxation analytically
		// over this substep so a thin film cannot overshoot the air speed.
		vec2 slip = air - moving / depth;
		float transfer = p.wind.w * length(slip) * p.dt;
		moving += slip * (depth * transfer / (depth + transfer));
		vec2 speed = moving / depth;
		float pace = length(speed);
		float drag = 1.0 + p.dt * p.gravity * bed.y * bed.y * pace / (depth * pow(depth, 1.0 / 3.0));
		if (p.heat.w > 0.0) {
			// Smooth laminar film: 3 nu u / h, with nu from the water's own temperature.
			float t = clamp(carry.x / depth, 0.0, 95.0);
			float nu = 1.79e-6 / (1.0 + 0.0337 * t + 0.000221 * t * t);
			drag += p.dt * 3.0 * nu / (depth * depth);
		}
		speed /= drag;
		pace /= drag;
		if (pace > p.max_speed) {
			speed *= p.max_speed / pace;
		}
		moving = speed * depth;
		carry.x = depth * mix(p.heat.y, carry.x / depth, exp(-p.heat.z * p.dt / depth));

		// Foam is made where the surface is steep (a jump, the foot of a
		// fall, a wave breaking on the curb) and where water is thrown in.
		// It rides downstream and fades.
		float surface_here = bed_here + here.x;
		float west_surface = west.x > p.dry ? bed_west + west.x : surface_here;
		float east_surface = east.x > p.dry ? bed_east + east.x : surface_here;
		float south_surface = south.x > p.dry ? bed_south + south.x : surface_here;
		float north_surface = north.x > p.dry ? bed_north + north.x : surface_here;
		vec2 tilt = vec2((east_surface - west_surface) / (2.0 * p.dx), (north_surface - south_surface) / (2.0 * p.dy));
		float made = smoothstep(0.1, 0.45, length(tilt)) * smoothstep(0.0005, 0.004, depth);
		// Converging fast streams entrain air. A still steep bank does not.
		float compression = max(0.0, (w.y - e.y) / (2.0 * p.dx) + (s.y - n.y) / (2.0 * p.dy));
		float breaking = smoothstep(3.0, 18.0, compression) * smoothstep(0.3, 1.4, pace);
		made = max(made, breaking * smoothstep(0.002, 0.016, depth) * 0.78);
		made = max(made, stirred);
		made = max(made, smoothstep(0.004, 0.03, feed));
		vec2 carried = clamp(abs(speed) * vec2(along, across), 0.0, 1.0);
		carried /= max(1.0, carried.x + carried.y);
		float upstream_along = speed.x >= 0.0 ? west.w : east.w;
		float upstream_across = speed.y >= 0.0 ? south.w : north.w;
		float drifting = here.w + carried.x * (upstream_along - here.w) + carried.y * (upstream_across - here.w);
		// Shear winds existing bubbles into longer streamers. It cannot
		// generate whitewater by itself in a smooth laminar channel.
		float shear = abs((east.z / max(east.x, p.dry) - west.z / max(west.x, p.dry)) / (2.0 * p.dx)
				- (north.y / max(north.x, p.dry) - south.y / max(south.x, p.dry)) / (2.0 * p.dy));
		float retention = smoothstep(2.0, 12.0, shear) * smoothstep(0.003, 0.018, depth);
		foam = max(drifting * exp(-p.dt * (2.2 - 1.25 * retention)), made);
	} else {
		moving = vec2(0.0);
	}
	// Numbers too small to matter are rounded off to nothing, so they cannot
	// pile up at the water's edge.
	moving = mix(moving, vec2(0.0), lessThan(abs(moving), vec2(1e-12)));
	foam = foam < 1e-3 ? 0.0 : foam;
	imageStore(state_out, at, vec4(depth, moving, foam));
	imageStore(carry_out, at, carry);
}
