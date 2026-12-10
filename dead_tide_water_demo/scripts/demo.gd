extends Node3D
## Builds the whole flooded-street scene in code, so the project needs no assets.

const WATER_SHADER := preload("res://shaders/water.gdshader")
const FLAME_SHADER := preload("res://shaders/flame.gdshader")

# dir.x, dir.z, wavelength (m), amplitude (m)
const WAVES: Array[Vector4] = [
	Vector4(0.12, 0.993, 7.3, 0.035),
	Vector4(-0.55, 0.835, 4.1, 0.022),
	Vector4(0.80, 0.600, 2.6, 0.012),
	Vector4(-0.97, -0.243, 1.7, 0.007),
	Vector4(0.45, -0.893, 1.1, 0.004),
]
# The four campaign difficulties double as weather presets.
const WEATHER := [
	{"name": "Calm", "waves": 0.35, "rain": 0.12, "fog": 0.012, "drops": 0.15},
	{"name": "Choppy", "waves": 1.0, "rain": 0.45, "fog": 0.022, "drops": 0.4},
	{"name": "Gale", "waves": 1.9, "rain": 0.75, "fog": 0.035, "drops": 0.7},
	{"name": "Hurricane", "waves": 3.0, "rain": 1.0, "fog": 0.055, "drops": 1.0},
]
const OIL: Array[Vector4] = [
	Vector4(1.8, -3.5, 2.6, 0.0), Vector4(-2.4, -11.0, 3.0, 0.0),
	Vector4(0.5, -14.5, 2.2, 0.0), Vector4(3.2, 6.0, 1.8, 0.0),
]
const BURN_TIME := 16.0
const EYE_HEIGHT := 1.7
const MIN_LEVEL := 0.08
const MAX_LEVEL := 2.1

var clock := 0.0
var water_level := 0.45
var target_level := 0.45
var auto_surge := false
var weather_index := 1
var wave_scale := 1.0
var rain_amount := 0.45

var water_mat: ShaderMaterial
var water: MeshInstance3D
var env: Environment
var camera: Camera3D
var rain: GPUParticles3D
var muzzle: OmniLight3D
var hud: Label
var underwater: ColorRect

var ripples := PackedVector4Array()
var splats := PackedVector4Array()
var burns := PackedVector4Array()
var ripple_next := 0
var splat_next := 0
var floaters: Array[Dictionary] = []
var infected: Array[Node3D] = []
var fires: Array[Dictionary] = []
var yaw := 0.0
var pitch := -0.22
var wake_travel := 0.0
var rng := RandomNumberGenerator.new()


func _ready() -> void:
	rng.seed = 7
	ripples.resize(48)
	splats.resize(12)
	burns.resize(4)
	_clear_effects()
	_build_environment()
	_build_street()
	_build_water()
	_build_floaters()
	_build_infected()
	_build_fires()
	_build_player()
	_build_rain()
	_build_hud()


# --- Water API --------------------------------------------------------------

## Same sum of sines as wave_field() in water.gdshader.
func wave_height(x: float, z: float) -> float:
	var h := 0.0
	for w in WAVES:
		var k := TAU / w.z
		h += w.w * wave_scale * sin(k * (w.x * x + w.y * z) - sqrt(9.8 * k) * clock)
	return water_level + h


func add_ripple(pos: Vector3, strength: float) -> void:
	ripples[ripple_next] = Vector4(pos.x, pos.z, clock, strength)
	ripple_next = (ripple_next + 1) % ripples.size()


func add_blood(pos: Vector3, strength := 1.0) -> void:
	splats[splat_next] = Vector4(pos.x, pos.z, clock, strength)
	splat_next = (splat_next + 1) % splats.size()


## Lights any oil slick under pos. Returns true if something caught.
func ignite(pos: Vector3) -> bool:
	var lit := false
	for i in OIL.size():
		var o := OIL[i]
		var burning := burns[i].z >= 0.0 and clock - burns[i].z < BURN_TIME
		if not burning and Vector2(pos.x - o.x, pos.z - o.y).length() < o.z + 0.4:
			burns[i] = Vector4(pos.x, pos.z, clock, BURN_TIME)
			lit = true
	return lit


func _clear_effects() -> void:
	ripples.fill(Vector4(0, 0, -100, 0))
	splats.fill(Vector4(0, 0, -100, 0))
	burns.fill(Vector4(0, 0, -1, BURN_TIME))


# --- Frame update -----------------------------------------------------------

func _process(delta: float) -> void:
	clock += delta
	if auto_surge:
		target_level = 0.75 + 0.6 * sin(clock * 0.22)
	water_level = move_toward(water_level, target_level, delta * 0.3)
	var w: Dictionary = WEATHER[weather_index]
	wave_scale = lerpf(wave_scale, w.waves, 1.0 - exp(-delta))
	rain_amount = lerpf(rain_amount, w.rain, 1.0 - exp(-delta))
	env.volumetric_fog_density = lerpf(env.volumetric_fog_density, w.fog, 1.0 - exp(-delta))
	rain.amount_ratio = w.drops

	_move_player(delta)
	water.position.y = water_level
	water_mat.set_shader_parameter("wave_time", clock)
	water_mat.set_shader_parameter("wave_scale", wave_scale)
	water_mat.set_shader_parameter("rain_amount", rain_amount)
	water_mat.set_shader_parameter("ripples", ripples)
	water_mat.set_shader_parameter("splats", splats)
	water_mat.set_shader_parameter("burns", burns)

	_update_floaters()
	_update_fires()
	muzzle.light_energy = move_toward(muzzle.light_energy, 0.0, delta * 60.0)
	rain.global_position = camera.global_position + Vector3(0, 7, 0)
	underwater.visible = camera.global_position.y < wave_height(camera.global_position.x, camera.global_position.z)
	hud.text = "DEAD TIDE  water demo\n%s   |   tide %.2f m%s   |   %d fps\n\n" % [
		w.name, water_level, "  (auto surge)" if auto_surge else "", Engine.get_frames_per_second()
	] + "WASD wade   Shift sprint   Mouse look   Esc free cursor\nLMB shoot   F molotov (aim at oil)\nQ / E tide down / up   T auto surge\n1-4 weather   R reset   H hide this"


func _move_player(delta: float) -> void:
	var input := Vector2(
		float(Input.is_physical_key_pressed(KEY_D)) - float(Input.is_physical_key_pressed(KEY_A)),
		float(Input.is_physical_key_pressed(KEY_S)) - float(Input.is_physical_key_pressed(KEY_W)))
	var depth := clampf(water_level / 1.4, 0.0, 1.0)
	var speed := (6.0 if Input.is_physical_key_pressed(KEY_SHIFT) else 3.8) * (1.0 - 0.6 * depth)
	var move := Basis(Vector3.UP, yaw) * Vector3(input.x, 0, input.y).limit_length() * speed * delta
	var p := camera.position + move
	p.x = clampf(p.x, -6.4, 6.4)
	p.z = clampf(p.z, -30.0, 14.0)
	p.y = EYE_HEIGHT
	camera.position = p
	camera.rotation = Vector3(pitch, yaw, 0)
	if water_level < EYE_HEIGHT:
		wake_travel += move.length()
		if wake_travel > 0.45:
			wake_travel = 0.0
			add_ripple(p, 0.35 + depth * 0.4)


func _update_floaters() -> void:
	for f in floaters:
		var node: Node3D = f.node
		var x := node.position.x
		var z := node.position.z
		var h := wave_height(x, z)
		var dx := wave_height(x + 0.4, z) - h
		var dz := wave_height(x, z + 0.4) - h
		node.position.y = maxf(h + f.freeboard, f.freeboard)
		node.rotation = Vector3(atan(dz / 0.4), f.heading, -atan(dx / 0.4))


func _update_fires() -> void:
	for f in fires:
		var b := burns[f.patch]
		var age := clock - b.z
		var reached := b.z >= 0.0 and age * 1.8 > Vector2(f.pos.x - b.x, f.pos.z - b.y).length()
		var on := reached and age < BURN_TIME * 0.9
		f.particles.emitting = on
		f.particles.position.y = water_level
		if f.light:
			f.light.visible = on
			f.light.position.y = water_level + 0.8
			f.light.light_energy = 2.2 + sin(clock * 17.0 + f.patch) * 0.5 + sin(clock * 31.0) * 0.3


# --- Input ------------------------------------------------------------------

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		yaw -= event.relative.x * 0.0025
		pitch = clampf(pitch - event.relative.y * 0.0025, -1.4, 1.4)
	elif event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
			shoot()
		else:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	elif event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_ESCAPE: Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
			KEY_F: throw_molotov()
			KEY_Q: _nudge_tide(-0.25)
			KEY_E: _nudge_tide(0.25)
			KEY_T: auto_surge = not auto_surge
			KEY_H: hud.visible = not hud.visible
			KEY_R: _clear_effects()
			KEY_1, KEY_2, KEY_3, KEY_4: weather_index = event.physical_keycode - KEY_1


func _nudge_tide(amount: float) -> void:
	auto_surge = false
	target_level = clampf(target_level + amount, MIN_LEVEL, MAX_LEVEL)


## Where the crosshair meets the (flat) water surface, or null.
func aim_at_water() -> Variant:
	var dir := -camera.global_basis.z
	return Plane(Vector3.UP, water_level).intersects_ray(camera.global_position, dir)


func shoot() -> void:
	var from := camera.global_position
	var dir := -camera.global_basis.z
	muzzle.light_energy = 6.0
	for z in infected:
		var chest := z.global_position + Vector3(0, 1.15, 0)
		var along := (chest - from).dot(dir)
		if along > 0.0 and (from + dir * along).distance_to(chest) < 0.55:
			add_blood(z.global_position)
			add_ripple(z.global_position, 1.2)
			z.position = Vector3(rng.randf_range(-5, 5), 0, rng.randf_range(-24, -7))
			return
	var hit: Variant = aim_at_water()
	if hit != null:
		add_ripple(hit, 1.6)


func throw_molotov() -> void:
	var hit: Variant = aim_at_water()
	if hit != null:
		add_ripple(hit, 1.2)
		ignite(hit)


# --- Scene construction -----------------------------------------------------

func _material(color: Color, roughness := 0.8, metallic := 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = roughness
	m.metallic = metallic
	return m


func _glow(color: Color, energy: float) -> StandardMaterial3D:
	var m := _material(color)
	m.emission_enabled = true
	m.emission = color
	m.emission_energy_multiplier = energy
	return m


func _box(size: Vector3, pos: Vector3, mat: Material, parent: Node = self) -> MeshInstance3D:
	var mesh := BoxMesh.new()
	mesh.size = size
	return _mesh(mesh, pos, mat, parent)


func _mesh(mesh: Mesh, pos: Vector3, mat: Material, parent: Node = self) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = mat
	node.position = pos
	parent.add_child(node)
	return node


func _light(color: Color, energy: float, reach: float, pos: Vector3, parent: Node = self) -> OmniLight3D:
	var l := OmniLight3D.new()
	l.light_color = color
	l.light_energy = energy
	l.omni_range = reach
	l.position = pos
	parent.add_child(l)
	return l


func _build_environment() -> void:
	env = Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.035, 0.05, 0.075)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.25, 0.33, 0.45)
	env.ambient_light_energy = 0.55
	env.tonemap_mode = Environment.TONE_MAPPER_ACES
	env.glow_enabled = true
	env.glow_intensity = 0.7
	env.glow_bloom = 0.05
	env.volumetric_fog_enabled = true
	env.volumetric_fog_density = 0.022
	env.volumetric_fog_albedo = Color(0.5, 0.62, 0.72)
	env.volumetric_fog_length = 60.0
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var moon := DirectionalLight3D.new()
	moon.rotation_degrees = Vector3(-42, 28, 0)
	moon.light_color = Color(0.55, 0.68, 0.9)
	moon.light_energy = 0.45
	moon.shadow_enabled = true
	add_child(moon)


func _build_street() -> void:
	var asphalt := _material(Color(0.09, 0.09, 0.095), 0.35)
	var concrete := _material(Color(0.28, 0.27, 0.25), 0.7)
	var line := _material(Color(0.65, 0.48, 0.08), 0.6)
	_box(Vector3(20, 0.4, 70), Vector3(0, -0.2, -12), asphalt)
	for i in 22: # centre line: shows off refraction in shallow water
		_box(Vector3(0.18, 0.02, 1.4), Vector3(0, 0.011, 14 - i * 2.6), line)
	for side in [-1.0, 1.0]:
		_box(Vector3(2.2, 0.32, 70), Vector3(side * 6.4, 0.16, -12), concrete)

	var walls := [Color(0.23, 0.12, 0.09), Color(0.1, 0.17, 0.18), Color(0.2, 0.17, 0.1), Color(0.13, 0.12, 0.18)]
	var lit := _glow(Color(1.0, 0.68, 0.32), 1.4)
	var dark := _material(Color(0.02, 0.03, 0.045), 0.1, 0.4)
	var iron := _material(Color(0.025, 0.025, 0.03), 0.4, 0.8)
	for side in [-1.0, 1.0]:
		var z := 16.0
		while z > -38.0:
			var width := rng.randf_range(5.0, 8.0)
			var height := rng.randf_range(6.0, 11.0)
			var face: float = side * 7.6
			_box(Vector3(3, height, width - 0.15), Vector3(side * 9.1, height / 2, z - width / 2),
					_material(walls[rng.randi() % walls.size()], 0.75))
			var floor_y := 1.9
			while floor_y < height - 1.0:
				var wz := z - 1.1
				while wz > z - width + 0.9:
					_box(Vector3(0.08, 1.35, 0.8), Vector3(face - side * 0.02, floor_y, wz),
							lit if rng.randf() < 0.18 else dark)
					wz -= 1.5
				floor_y += 2.6
			# French Quarter balcony
			_box(Vector3(0.9, 0.1, width - 0.8), Vector3(face - side * 0.45, 3.05, z - width / 2), iron)
			_box(Vector3(0.05, 0.05, width - 0.8), Vector3(face - side * 0.88, 3.95, z - width / 2), iron)
			var rail := z - 0.5
			while rail > z - width + 0.5:
				_box(Vector3(0.04, 0.9, 0.04), Vector3(face - side * 0.88, 3.5, rail), iron)
				rail -= 0.28
			z -= width

	_sign("BAR  OPEN", Color(1.0, 0.12, 0.45), Vector3(-6.7, 2.55, -7.0), PI / 2)
	_sign("CASINO", Color(0.1, 0.85, 1.0), Vector3(6.7, 2.7, -13.0), -PI / 2)
	_sign("PO'BOYS", Color(1.0, 0.55, 0.05), Vector3(-6.7, 2.4, -20.0), PI / 2)
	_sign("EVAC  >>", Color(0.2, 1.0, 0.3), Vector3(0.0, 3.6, -29.0), 0.0)

	for z in [4.0, -9.0, -22.0]:
		for side in [-1.0, 1.0]:
			_box(Vector3(0.12, 4.4, 0.12), Vector3(side * 5.5, 2.2, z), iron)
			_box(Vector3(0.3, 0.38, 0.3), Vector3(side * 5.5, 4.55, z), _glow(Color(1.0, 0.72, 0.4), 3.0))
			_light(Color(1.0, 0.7, 0.38), 1.6, 8.0, Vector3(side * 5.3, 4.2, z))

	var rust := _material(Color(0.3, 0.09, 0.04), 0.55, 0.5)
	var container := _box(Vector3(5.8, 2.4, 2.4), Vector3(-3.2, 0.9, -26.5), rust)
	container.rotation_degrees = Vector3(0, 12, 7)
	var car := _material(Color(0.04, 0.1, 0.16), 0.2, 0.7)
	_box(Vector3(1.9, 0.6, 4.0), Vector3(4.0, 0.55, -8.0), car).rotation.y = 0.25
	_box(Vector3(1.7, 0.55, 2.0), Vector3(4.05, 1.1, -7.8), car).rotation.y = 0.25


func _sign(text: String, color: Color, pos: Vector3, heading: float) -> void:
	var label := Label3D.new()
	label.text = text
	label.font_size = 128
	label.pixel_size = 0.0055
	label.outline_size = 0
	label.modulate = Color(color.r * 2.5, color.g * 2.5, color.b * 2.5)
	label.position = pos
	label.rotation.y = heading
	add_child(label)
	var backing := _box(Vector3(text.length() * 0.42, 0.95, 0.08), pos, _material(Color(0.01, 0.01, 0.015), 0.5))
	backing.rotation.y = heading
	backing.translate_object_local(Vector3(0, 0, -0.07))
	var l := _light(color, 2.4, 9.0, pos)
	l.translate_object_local(Basis(Vector3.UP, heading) * Vector3(0, -0.3, 0.8))


func _noise_texture(frequency: float, seed_value: int, as_normal: bool) -> NoiseTexture2D:
	var noise := FastNoiseLite.new()
	noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	noise.frequency = frequency
	noise.fractal_octaves = 4
	noise.seed = seed_value
	var tex := NoiseTexture2D.new()
	tex.width = 512
	tex.height = 512
	tex.seamless = true
	tex.noise = noise
	tex.as_normal_map = as_normal
	tex.bump_strength = 6.0
	return tex


func _build_water() -> void:
	water_mat = ShaderMaterial.new()
	water_mat.shader = WATER_SHADER
	water_mat.set_shader_parameter("normal_a", _noise_texture(0.012, 1, true))
	water_mat.set_shader_parameter("normal_b", _noise_texture(0.02, 2, true))
	water_mat.set_shader_parameter("foam_noise", _noise_texture(0.015, 3, false))
	water_mat.set_shader_parameter("waves", PackedVector4Array(WAVES))
	water_mat.set_shader_parameter("oil", PackedVector4Array(OIL))
	var plane := PlaneMesh.new()
	plane.size = Vector2(15.2, 56)
	plane.subdivide_width = 150
	plane.subdivide_depth = 560
	water = _mesh(plane, Vector3(0, water_level, -12), water_mat)
	water.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF


func _build_floaters() -> void:
	var wood := _material(Color(0.27, 0.16, 0.07), 0.6)
	var specs := [
		[Vector3(0.35, 0.09, 2.4), Vector3(-1.9, 0, -3.2), 0.5],
		[Vector3(0.35, 0.09, 2.0), Vector3(-2.5, 0, -3.7), 0.9],
		[Vector3(0.7, 0.7, 0.7), Vector3(2.8, 0, -6.0), 0.4],
		[Vector3(0.55, 0.55, 0.55), Vector3(-3.8, 0, -9.5), 1.1],
		[Vector3(0.35, 0.09, 2.8), Vector3(1.4, 0, -11.0), -0.8],
		[Vector3(0.8, 0.8, 0.8), Vector3(-1.0, 0, -18.0), 0.2],
	]
	for s in specs:
		var node := _box(s[0], s[1], wood)
		floaters.append({"node": node, "freeboard": s[0].y * 0.15, "heading": s[2]})


## Stand-ins for common infected: dark capsules with bioluminescent growths.
func _build_infected() -> void:
	var skin := _material(Color(0.07, 0.09, 0.085), 0.4)
	var spore := _glow(Color(0.1, 1.0, 0.7), 4.0)
	for pos in [Vector3(-1.2, 0, -8.0), Vector3(2.0, 0, -15.5), Vector3(-3.0, 0, -19.0)]:
		var root := Node3D.new()
		root.position = pos
		add_child(root)
		var body := CapsuleMesh.new()
		body.radius = 0.27
		body.height = 1.45
		_mesh(body, Vector3(0, 0.75, 0), skin, root)
		var head := SphereMesh.new()
		head.radius = 0.17
		head.height = 0.34
		_mesh(head, Vector3(0.04, 1.62, 0.05), skin, root)
		for i in 9:
			var bump := SphereMesh.new()
			bump.radius = rng.randf_range(0.025, 0.055)
			bump.height = bump.radius * 2.0
			var a := rng.randf_range(-1.4, 1.4)
			_mesh(bump, Vector3(sin(a) * 0.27, rng.randf_range(0.55, 1.35), cos(a) * 0.27), spore, root)
		_light(Color(0.1, 1.0, 0.7), 0.7, 3.0, Vector3(0, 1.1, 0.5), root)
		infected.append(root)


func _build_fires() -> void:
	var quad := QuadMesh.new()
	quad.size = Vector2(0.55, 0.9)
	var mat := ShaderMaterial.new()
	mat.shader = FLAME_SHADER
	quad.material = mat
	var fade := Gradient.new()
	fade.offsets = PackedFloat32Array([0.0, 0.15, 1.0])
	fade.colors = PackedColorArray([Color(1, 1, 1, 0), Color(1, 1, 1, 1), Color(1, 1, 1, 0)])
	var ramp := GradientTexture1D.new()
	ramp.gradient = fade
	var proc := ParticleProcessMaterial.new()
	proc.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_BOX
	proc.emission_box_extents = Vector3(0.5, 0.02, 0.5)
	proc.direction = Vector3.UP
	proc.spread = 12.0
	proc.initial_velocity_min = 0.5
	proc.initial_velocity_max = 1.3
	proc.gravity = Vector3(0, 0.6, 0)
	proc.scale_min = 0.5
	proc.scale_max = 1.2
	proc.color_ramp = ramp
	for patch in OIL.size():
		var o := OIL[patch]
		for i in 7:
			var a := TAU * i / 6.0
			var r := 0.0 if i == 6 else o.z * 0.55
			var pos := Vector3(o.x + cos(a) * r, 0, o.y + sin(a) * r)
			var p := GPUParticles3D.new()
			p.amount = 18
			p.lifetime = 0.8
			p.emitting = false
			p.process_material = proc
			p.draw_pass_1 = quad
			p.position = pos
			add_child(p)
			var light: OmniLight3D = null
			if i == 6:
				light = _light(Color(1.0, 0.45, 0.1), 2.2, 9.0, pos)
				light.visible = false
			fires.append({"patch": patch, "pos": pos, "particles": p, "light": light})


func _build_player() -> void:
	camera = Camera3D.new()
	camera.fov = 74.0
	camera.position = Vector3(0.0, EYE_HEIGHT, 3.0)
	camera.rotation = Vector3(pitch, yaw, 0)
	add_child(camera)
	camera.current = true
	muzzle = _light(Color(1.0, 0.8, 0.45), 0.0, 10.0, Vector3(0.2, -0.2, -0.8), camera)
	var torch := SpotLight3D.new()
	torch.position = Vector3(0.25, -0.2, 0.0)
	torch.light_energy = 1.2
	torch.spot_range = 18.0
	torch.spot_angle = 24.0
	camera.add_child(torch)


func _build_rain() -> void:
	var streak := QuadMesh.new()
	streak.size = Vector2(0.006, 0.38)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.billboard_mode = BaseMaterial3D.BILLBOARD_FIXED_Y
	mat.albedo_color = Color(0.6, 0.72, 0.85, 0.22)
	streak.material = mat
	var proc := ParticleProcessMaterial.new()
	proc.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_BOX
	proc.emission_box_extents = Vector3(9, 0.5, 9)
	proc.direction = Vector3(0.12, -1, 0)
	proc.spread = 2.0
	proc.initial_velocity_min = 11.0
	proc.initial_velocity_max = 14.0
	proc.gravity = Vector3.ZERO
	rain = GPUParticles3D.new()
	rain.amount = 3500
	rain.lifetime = 0.65
	rain.preprocess = 0.65
	rain.process_material = proc
	rain.draw_pass_1 = streak
	rain.visibility_aabb = AABB(Vector3(-12, -12, -12), Vector3(24, 16, 24))
	add_child(rain)


func _build_hud() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	underwater = ColorRect.new()
	underwater.color = Color(0.02, 0.13, 0.1, 0.72)
	underwater.set_anchors_preset(Control.PRESET_FULL_RECT)
	underwater.mouse_filter = Control.MOUSE_FILTER_IGNORE
	underwater.visible = false
	layer.add_child(underwater)
	var cross := ColorRect.new()
	cross.color = Color(1, 1, 1, 0.7)
	cross.size = Vector2(4, 4)
	cross.set_anchors_and_offsets_preset(Control.PRESET_CENTER, Control.PRESET_MODE_KEEP_SIZE)
	cross.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(cross)
	hud = Label.new()
	hud.position = Vector2(20, 16)
	hud.add_theme_font_size_override("font_size", 17)
	hud.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.9))
	layer.add_child(hud)
