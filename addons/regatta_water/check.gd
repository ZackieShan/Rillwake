extends SceneTree
## Independent regression checks. Run with a rendering device, or pass
## -- wind-only to check the atmosphere on a headless machine.

const SIZE := Vector2i(65, 17) # Partial workgroups along both axes.
const CELL := Vector2(0.04, 0.025)
const CENTRE := (8 * SIZE.x + 32) * 4
const DT := 0.001
var _solver := ShallowWater.new()
var _failures := 0


func _initialize() -> void:
	_wind()
	_sample()
	_curl()
	if not OS.get_cmdline_user_args().has("wind-only"):
		var shader := load("res://addons/regatta_water/shallow_water.glsl") as RDShaderFile
		if not _solver.start(SIZE.x, SIZE.y, shader, Vector2i(2, 1)):
			push_error("A rendering device is required for the water checks")
			quit(2)
			return
		_water()
		_wave()
		_shear_layer()
		_wash()
		_release()
		_slope()
		_eddy()
		_warmth()
		_film()
		_solver.stop()
		_expect(_solver.start(SIZE.x, SIZE.y, shader), "restart after release")
		_solver.stop()
		_solver.stop()
	print("Failures: ", _failures)
	quit(1 if _failures else 0)


func _expect(ok: bool, label: String) -> void:
	if not ok:
		_failures += 1
		printerr("FAIL ", label)
	else:
		print("PASS ", label)


func _wind() -> void:
	var wind := RegattaWind.new()
	wind.gustiness = 0.0
	wind.gust(Vector3.ZERO, Vector3.RIGHT * 5.0, 4.0)
	wind.advance(1.0)
	var early := wind.overhead(Vector3.LEFT * 5.0).x
	_expect(early > wind.overhead(Vector3.ZERO).x and is_equal_approx(early, 5.0), "front travels downwind")
	wind.advance(1.0)
	_expect(is_equal_approx(wind.overhead(Vector3.ZERO).x, early), "gust timing")
	wind.advance(2.0)
	_expect(wind.overhead(Vector3.ZERO).is_zero_approx(), "gust expires")
	_expect(is_equal_approx(RegattaWind.height_factor(2.0, 0.002), 1.0)
			and RegattaWind.height_factor(0.0, 0.002) == 0.0, "log profile")
	var lee := RegattaWind.shelter_factor(5.0, 0.1, 0.04, 0.15, 7.0, 0.25)
	_expect(lee < 0.3 and RegattaWind.shelter_factor(5.0, 1.2, 0.04, 0.15, 7.0, 0.25) == 1.0, "wall shelter")
	var other := RegattaWind.new()
	wind.gustiness = other.gustiness
	other.advance(4.0)
	wind.steady = Vector3.RIGHT
	other.steady = wind.steady
	for i: int in 120:
		wind.overhead(Vector3(i, 0, i))
		wind.advance(1.0 / 120.0)
		other.advance(1.0 / 120.0)
	_expect(wind.overhead(Vector3.ZERO) == other.overhead(Vector3.ZERO), "query-independent advection")


func _sample() -> void:
	var query := RegattaSample.new()
	var bed := _grid()
	var state := _grid(0.04)
	state[1] = 0.04
	state[4] = 0.08
	state[5] = 0.16
	query.read(state, bed, SIZE, CELL, Vector2(CELL.x, CELL.y * 0.5))
	_expect(absf(query.bed_pressure - 588.6) < 0.1 and absf(query.dynamic_pressure - 1125.0) < 0.1
			and absf(query.froude - 1.955) < 0.01, "pressure and Froude number")
	_expect(is_equal_approx(query.depth, 0.06) and is_equal_approx(query.current.x, 1.5)
			and is_equal_approx(query.gradient.x, 1.0), "depth, velocity and slope at a face")
	bed[4] = 0.12
	state[4] = 0.0
	query.read(state, bed, SIZE, CELL, Vector2(CELL.x * 0.6, CELL.y * 0.5))
	_expect(is_equal_approx(query.surface_y, 0.04) and is_equal_approx(query.current.x, 1.0),
			"dry bank does not lift the surface")
	query.read(state, bed, SIZE, CELL, Vector2(CELL.x * 1.5, CELL.y * 0.5))
	_expect(query.depth == 0.0 and query.current == Vector2.ZERO, "dry sample clears previous velocity")


func _curl() -> void:
	var query := RegattaSample.new()
	var state := _grid(0.04)
	# Solid rotation at 2 radians per second on rectangular cells.
	for y: int in SIZE.y:
		for x: int in SIZE.x:
			var i := (y * SIZE.x + x) * 4
			state[i + 1] = -2.0 * y * CELL.y * state[i]
			state[i + 2] = 2.0 * x * CELL.x * state[i]
	query.read(state, _grid(), SIZE, CELL, Vector2(0.25, 0.11))
	_expect(is_equal_approx(query.vorticity, 4.0), "solid rotation curl")
	var noise := FastNoiseLite.new()
	noise.frequency = 1.0
	var x_step := Vector3(0.16, 0, 0)
	var y_step := Vector3(0, 0.16, 0)
	var peak := 0.0
	var divergence := 0.0
	for i: int in 30:
		var pos := Vector3(i * 0.13, i * 0.24, 1.7)
		var du := RegattaSample.eddy(noise, pos + x_step).x - RegattaSample.eddy(noise, pos - x_step).x
		var dv := RegattaSample.eddy(noise, pos + y_step).y - RegattaSample.eddy(noise, pos - y_step).y
		peak = maxf(peak, absf(du))
		divergence = maxf(divergence, absf(du / 1.6 + dv))
	_expect(peak > 0.01 and divergence < 1e-5, "eddy stencil has zero discrete divergence")


func _grid(depth := 0.0) -> PackedFloat32Array:
	var data := PackedFloat32Array()
	data.resize(SIZE.x * SIZE.y * 4)
	for i: int in range(0, data.size(), 4):
		data[i] = depth
	return data


func _run(state: PackedFloat32Array, params: PackedFloat32Array, steps: int) -> PackedFloat32Array:
	_solver.set_water(state)
	var result := _solver.step(params, steps).to_float32_array()
	if result.size() != state.size():
		_expect(false, "readback size")
		return state
	for i: int in range(0, result.size(), 4):
		var cell := Vector4(result[i], result[i + 1], result[i + 2], result[i + 3])
		if not cell.is_finite() or cell.x < 0.0 or cell.w < 0.0 or cell.w > 1.0:
			_expect(false, "invalid cell %d: %s" % [i, cell])
			break
	return result


func _sum(state: PackedFloat32Array) -> float:
	var total := 0.0
	for i: int in range(0, state.size(), 4):
		total += state[i]
	return total


func _water() -> void:
	var params := ShallowWater.parameters(CELL, DT)
	var bed := _grid()
	var state := _grid()
	for i: int in range(0, bed.size(), 4):
		bed[i] = 0.012 * sin(i * 0.07) + (0.1 if i % 28 == 0 else 0.0)
		state[i] = maxf(0.04 - bed[i], 0.0)
	_solver.set_maps(bed, _grid())
	var lake := _run(state, params, 400)
	var drift := 0.0
	for i: int in lake.size():
		drift = maxf(drift, absf(lake[i] - state[i]))
	_expect(drift < 1e-6, "lake at rest with dry islands, max change %.9f" % drift)

	_solver.set_maps(_grid(), _grid())
	state = _grid(0.00001)
	var film := _run(state, params, 10)
	_expect(absf(_sum(film) - _sum(state)) < 1e-8, "thin film retained")
	for i: int in range(0, state.size(), 4):
		state[i] = 0.075 if (i >> 2) % SIZE.x < 24 else 0.0
	var dam := _run(state, params, 800)
	var loss := absf(_sum(dam) / _sum(state) - 1.0)
	_expect(loss < 1e-5 and dam[CENTRE] > 0.001, "dam break, relative mass error %.9f" % loss)

	state = _grid(0.04)
	_solver.set_air(PackedFloat32Array([8, 0, 1, 0, -8, 0, 1, 0]))
	params[ShallowWater.OPTIONS + 1] = 1.0
	var response := _run(state, params, 50)
	_expect(response[CENTRE - 96 + 1] > 0.0 and response[CENTRE + 96 + 1] < 0.0, "opposing wind stresses")
	params[ShallowWater.OPTIONS + 1] = 0.0
	params[ShallowWater.WIND] = 2.0
	for i: int in range(1, state.size(), 4):
		state[i] = 0.08
	var matched := _run(state, params, 5)
	_expect(absf(matched[CENTRE + 1] - state[CENTRE + 1]) < 1e-8, "co-moving wind and water")
	params[ShallowWater.WIND] = -8.0
	var opposed := _run(state, params, 5)
	_expect(opposed[CENTRE + 1] < matched[CENTRE + 1], "headwind slows current")

	params = ShallowWater.parameters(CELL, DT)
	params[ShallowWater.WIND + 2] = 1.0
	params[ShallowWater.PADDLE_BOX + 2] = 3.0
	params[ShallowWater.PADDLE_BOX + 3] = 1.0
	var patch := Vector4(32.5 * CELL.x, 8.5 * CELL.y, 0.12, 0.08)
	for k: int in 4:
		params[ShallowWater.PADDLE_PLACE + k] = patch[k]
	params[ShallowWater.PADDLE_PUSH + 3] = 0.005
	state = _grid(0.04)
	var hull := _run(state, params, 150)
	_expect(hull[CENTRE] < 0.038 and absf(_sum(hull) / _sum(state) - 1.0) < 1e-5, "hull pressure displaces water and conserves mass")
	params[ShallowWater.PADDLE_PUSH] = 1.2
	var forward := _run(state, params, 12)
	params[ShallowWater.PADDLE_PUSH] = -1.2
	var reverse := _run(state, params, 12)
	_expect(forward[CENTRE + 4] < forward[CENTRE - 4] and
			is_equal_approx(forward[CENTRE + 4], reverse[CENTRE - 4]) and
			absf(_sum(forward) / _sum(state) - 1.0) < 1e-5, "bow pressure follows slip and preserves volume")
	params[ShallowWater.PADDLE_PUSH + 2] = 0.05
	var wake := _run(state, params, 12)
	_expect(wake[CENTRE + 3] > 0.5 and wake[CENTRE + 3] <= 1.0, "moving hull entrains bounded foam")
	var aux := _grid()
	for i: int in range(2, aux.size(), 4):
		aux[i] = 1.5
	_solver.set_maps(_grid(), aux)
	var drained := _run(state, ShallowWater.parameters(CELL, DT), 200)
	_expect(absf(_sum(drained) / _sum(state) - exp(-1.5 * DT * 200.0)) < 1e-5, "exponential drainage")


## A small Gaussian surface perturbation and matching discharge make a
## right-going wave. Measure its centroid before it reaches the far wall.
func _wave() -> void:
	const H := 0.04
	const PULSE := 0.0004
	const START := 0.7
	const WIDTH := 0.105
	const STEPS := 1200
	var c := sqrt(9.81 * H)
	var state := _grid(H)
	for i: int in range(0, state.size(), 4):
		var x := ((i >> 2) % SIZE.x + 0.5) * CELL.x
		var excess := PULSE * exp(-0.5 * pow((x - START) / WIDTH, 2))
		state[i] += excess
		state[i + 1] = c * excess
	_solver.set_maps(_grid(), _grid())
	var params := ShallowWater.parameters(CELL, DT)
	params[ShallowWater.WIND + 3] = 0.0
	var wave := _run(state, params, STEPS)
	params[ShallowWater.OPTIONS + 2] = 0.0
	var reference := _run(state, params, STEPS)
	var mass := 0.0
	var moment := 0.0
	var crest := 0.0
	var original := 0.0
	for x: int in SIZE.x:
		var i := (8 * SIZE.x + x) * 4
		var excess := maxf(0.0, wave[i] - H)
		crest = maxf(crest, excess)
		original = maxf(original, reference[i] - H)
		mass += excess
		moment += excess * (x + 0.5) * CELL.x
	var speed := (moment / maxf(1e-12, mass) - START) / (STEPS * DT)
	_expect(absf(speed - c) < c * 0.04, "wave speed %.4f m/s, expected %.4f" % [speed, c])
	_expect(crest > original * 1.1 and crest < PULSE * 1.01,
			"pulse retention %.1f%% vs %.1f%% with correction off" % [100 * crest / PULSE, 100 * original / PULSE])


func _shear_layer() -> void:
	var state := _grid(0.04)
	for i: int in range(0, state.size(), 4):
		state[i + 1] = 0.02 if i < 8 * SIZE.x * 4 else -0.02
	var params := ShallowWater.parameters(CELL, DT)
	params[ShallowWater.WIND + 3] = 0.0
	var mixed := _run(state, params, 40)
	var north := mixed[CENTRE + 1]
	var south := mixed[CENTRE - SIZE.x * 4 + 1]
	_expect(north > -0.02 and north < 0.0 and absf(north + south) < 1e-6,
			"shear layer exchanges equal and opposite momentum")
	_expect(mixed[CENTRE + 3] < 0.001, "shear alone does not create whitewater")
	for i: int in range(3, state.size(), 4):
		state[i] = 0.7
	var trail := _run(state, params, 40)
	var quiet := trail[CENTRE - 5 * SIZE.x * 4 + 3]
	_expect(quiet < trail[CENTRE + 3] and trail[CENTRE + 3] < 0.7, "foam decays more slowly in the shear layer")


func _wash() -> void:
	# A tyre shoves the water already there. No feed from outside.
	var params := ShallowWater.parameters(CELL, DT)
	params[10] = 1.0
	var brush := Vector4(32.5 * CELL.x, 8.5 * CELL.y, 0.3, 0.14)
	for k: int in 4:
		params[ShallowWater.BRUSH_PLACE + k] = brush[k]
	params[ShallowWater.BRUSH_PUSH + 2] = -3.8
	params[ShallowWater.BRUSH_PUSH + 3] = 30.0
	var state := _grid(0.04)
	var wash := _run(state, params, 20)
	_expect(wash[CENTRE + 2] < -0.01 and absf(_sum(wash) / _sum(state) - 1.0) < 1e-5,
			"momentum brush drives a surge without adding water")
	_expect(_sum(_run(_grid(), params, 20)) == 0.0, "dry brush leaves the bed dry")

	params[ShallowWater.BRUSH_PUSH + 2] = 0.0
	for spin: float in [-1.25, 1.25]:
		params[ShallowWater.BRUSH_MORE + 1] = spin
		var vortex := _run(state, params, 50)
		_expect(vortex[CENTRE+10]*spin > 0.001 and vortex[CENTRE-6]*spin < -0.001,
				"opposite banks turn around the core at %s m/s" % spin)
		_expect(absf(_sum(vortex)/_sum(state)-1.0) < 1e-5,"circulation conserves water")


## Start with the same uneven depth in two closed channels. A dry ridge
## holds one back for half a second, then comes out without adding water.
func _release() -> void:
	for upstream: float in [0.035, 0.075]:
		var params := ShallowWater.parameters(CELL, DT)
		var ridge := _grid()
		var state := _grid(0.012)
		for y in SIZE.y:
			for x in 33:
				var i := (y * SIZE.x + x) * 4
				state[i] = upstream if x < 32 else 0.0
				if x == 32:
					ridge[i] = 0.11
		_solver.set_maps(_grid(), _grid())
		var open := _run(state, params, 500)
		_solver.set_maps(ridge, _grid())
		var held := _run(state, params, 500)
		_solver.set_maps(_grid(), _grid())
		var surge := _run(held, params, 200)
		var rise := held[CENTRE - 4] - open[CENTRE - 4]
		var gauge := CENTRE + 8
		var speed := surge[gauge + 1] / maxf(surge[gauge], 0.00001)
		print("Reservoir %.0f mm, retained %.2f mm, downstream %.3f m/s" % [upstream * 1000, rise * 1000, speed])
		_expect(rise > 0.004 and speed > 0.1 and surge[gauge] > held[gauge], "removing the ridge sends a surge downstream")
		_expect(absf(_sum(surge) / _sum(state) - 1.0) < 1e-5, "ridge removal preserves volume")


## Uniform flow down a slope settles at the speed Manning's law gives, even
## where the bed falls by more than the depth from one cell to the next.
func _slope() -> void:
	const N := 0.016
	for slope: Vector2 in [Vector2(0.005, 0.03), Vector2(0.1, 0.005), Vector2(0.3, 0.003)]:
		var speed := pow(slope.y, 2.0 / 3.0) * sqrt(slope.x) / N
		var bed := _grid()
		var state := _grid(slope.y)
		for i: int in range(0, bed.size(), 4):
			bed[i] = slope.x * (SIZE.x - (i >> 2) % SIZE.x) * CELL.x
			bed[i + 1] = N
			state[i + 1] = slope.y * speed
		var params := ShallowWater.parameters(CELL, 0.004)
		params[ShallowWater.WIND + 3] = 0.0
		params[ShallowWater.OPTIONS] = 0.0
		params[4] = slope.y
		params[5] = bed[0]
		params[6] = slope.x
		_solver.set_maps(bed, _grid())
		var flow := _run(state, params, 2500)
		var settled := flow[CENTRE + 1] / flow[CENTRE]
		_expect(absf(settled / speed - 1.0) < 0.02,
				"slope %.3f, %.0f mm deep: %.3f m/s, expected %.3f" % [slope.x, slope.y * 1000, settled, speed])


## An eddy whose surface dips just enough to hold it together should keep
## turning. What it loses is the grid's doing.
func _eddy() -> void:
	const R := 0.1
	const U := 0.25
	var middle := Vector2(SIZE) * CELL * 0.5
	var state := _grid()
	for y: int in SIZE.y:
		for x: int in SIZE.x:
			var from := (Vector2(x, y) + Vector2(0.5, 0.5)) * CELL - middle
			var a := from.length_squared() / (R * R)
			var h := 0.03 - U * U / (2.0 * 9.81) * exp(1.0 - a)
			var turn := U / R * exp(0.5 * (1.0 - a)) * h
			var i := (y * SIZE.x + x) * 4
			state[i] = h
			state[i + 1] = -turn * from.y
			state[i + 2] = turn * from.x
	_solver.set_maps(_grid(), _grid())
	var params := ShallowWater.parameters(CELL, 0.004)
	params[ShallowWater.WIND + 3] = 0.0
	var second := _energy(_run(state, params, 500)) / _energy(state)
	params[ShallowWater.OPTIONS + 2] = 0.0
	var first := _energy(_run(state, params, 500)) / _energy(state)
	_expect(second > 0.6 and second < 1.0 and second > first * 1.5,
			"eddy energy after 2 s, %.0f%% vs %.0f%% at first order" % [second * 100, first * 100])


func _energy(state: PackedFloat32Array) -> float:
	var total := 0.0
	for i: int in range(0, state.size(), 4):
		if state[i] > 0.0001:
			total += (state[i + 1] * state[i + 1] + state[i + 2] * state[i + 2]) / state[i]
	return total


## Pour hot water into a cold tank. Volume matches litres a second, heat adds
## up, and no cell leaves the range of the two temperatures.
func _warmth() -> void:
	var params := ShallowWater.parameters(CELL, DT)
	var reach := Vector2(0.24, 0.12)
	params[10] = 1.0
	params[ShallowWater.BRUSH_PLACE] = 1.3
	params[ShallowWater.BRUSH_PLACE + 1] = 0.2125
	params[ShallowWater.BRUSH_PLACE + 2] = reach.x
	params[ShallowWater.BRUSH_PLACE + 3] = reach.y
	params[ShallowWater.BRUSH_PUSH] = ShallowWater.brush_rate(2.0, reach)
	params[ShallowWater.BRUSH_MORE] = 0.3
	params[ShallowWater.BRUSH_MORE + 2] = 60.0
	_solver.set_maps(_grid(), _grid())
	var state := _grid(0.02)
	_solver.set_water(state, 10.0)
	var filled := _solver.step(params, 1500).to_float32_array()
	var carry := _solver.read_carry()
	var litres := (_sum(filled) - _sum(state)) * CELL.x * CELL.y * 1000.0
	_expect(absf(litres - 3.0) < 0.06, "2 L/s for 1.5 s adds %.3f L" % litres)
	var heat := (_sum(carry) - _sum(state) * 10.0) * CELL.x * CELL.y * 1000.0
	_expect(absf(heat / litres - 60.0) < 0.05, "added water carries %.2f C" % (heat / litres))
	var coldest := INF
	var hottest := -INF
	for i: int in range(0, carry.size(), 4):
		coldest = minf(coldest, carry[i] / filled[i])
		hottest = maxf(hottest, carry[i] / filled[i])
	_expect(coldest > 9.99 and hottest < 60.01 and hottest > 20.0, "temperatures stay between %.2f and %.2f C" % [coldest, hottest])


## A 1 mm film feels the water's viscosity, so hot water outruns cold. Deep
## flow is rough and turbulent and hardly notices.
func _film() -> void:
	const N := 0.016
	const SLOPE := 0.02
	for h: float in [0.001, 0.03]:
		var speeds: Array[float] = []
		for celsius: float in [5.0, 60.0]:
			var nu := 1.79e-6 / (1.0 + 0.0337 * celsius + 0.000221 * celsius * celsius)
			var a := 9.81 * N * N / pow(h, 4.0 / 3.0)
			var b := 3.0 * nu / (h * h)
			var exact := (sqrt(b * b + 4.0 * a * 9.81 * SLOPE) - b) / (2.0 * a)
			var bed := _grid()
			var state := _grid(h)
			for i: int in range(0, bed.size(), 4):
				bed[i] = SLOPE * (SIZE.x - (i >> 2) % SIZE.x) * CELL.x
				bed[i + 1] = N
				state[i + 1] = h * exact
			var params := ShallowWater.parameters(CELL, 0.004)
			params[ShallowWater.WIND + 3] = 0.0
			params[ShallowWater.HEAT + 3] = 1.0
			_solver.set_maps(bed, _grid())
			_solver.set_water(state, celsius)
			# Short enough that the closed ends have not reached the middle.
			var flow := _solver.step(params, 100).to_float32_array()
			speeds.append(flow[CENTRE + 1] / flow[CENTRE])
			_expect(absf(speeds[-1] / exact - 1.0) < 0.03, "%.0f mm at %.0f C: %.4f m/s, expected %.4f" % [h * 1000, celsius, speeds[-1], exact])
		var gain := speeds[1] / speeds[0]
		_expect(gain > 1.5 if h < 0.01 else gain < 1.03, "heat speeds up a %.0f mm flow %.2f times" % [h * 1000, gain])
