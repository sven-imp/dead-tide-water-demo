shader_type spatial;
// Dead Tide floodwater (Godot 4 Forward+).
// Reflections are ray-marched here because Godot's built-in SSR skips
// materials that read the screen texture.
render_mode cull_disabled, ambient_light_disabled, depth_draw_always;

const int MAX_RIPPLES = 48;
const int MAX_SPLATS = 12;
const int MAX_OIL = 4;
const int WAVES = 5;

uniform sampler2D screen_tex : hint_screen_texture, repeat_disable, filter_linear_mipmap;
uniform sampler2D depth_tex : hint_depth_texture, repeat_disable, filter_nearest;
uniform sampler2D normal_a : hint_normal, repeat_enable, filter_linear_mipmap_anisotropic;
uniform sampler2D normal_b : hint_normal, repeat_enable, filter_linear_mipmap_anisotropic;
uniform sampler2D foam_noise : repeat_enable, filter_linear_mipmap;

group_uniforms look;
uniform vec3 murk_color : source_color = vec3(0.07, 0.13, 0.105);
uniform vec3 absorption = vec3(1.8, 0.85, 1.05); // per metre, red dies first
uniform float turbidity : hint_range(0.0, 4.0) = 1.0;
uniform vec3 sky_reflect : source_color = vec3(0.16, 0.22, 0.30);
uniform float refraction_strength : hint_range(0.0, 0.1) = 0.03;
uniform float reflection_boost : hint_range(0.0, 3.0) = 1.4;
uniform int ssr_steps : hint_range(0, 64) = 40;

group_uniforms weather;
// Driven by demo.gd so the CPU buoyancy uses the same clock and waves.
uniform float wave_time = 0.0;
uniform float wave_scale = 1.0;
uniform float rain_amount : hint_range(0.0, 1.0) = 0.5;

group_uniforms;
uniform vec4 waves[WAVES]; // dir.x, dir.z, wavelength, amplitude
uniform vec4 ripples[MAX_RIPPLES]; // x, z, birth time, strength
uniform vec4 splats[MAX_SPLATS]; // x, z, birth time, strength
uniform vec4 oil[MAX_OIL]; // x, z, radius, unused
uniform vec4 burns[MAX_OIL]; // ignition x, z, ignition time (<0 = unlit), burn duration

varying vec3 world_pos;

// Returns (height, dh/dx, dh/dz). demo.gd::wave_height mirrors the height.
vec3 wave_field(vec2 p) {
	vec3 r = vec3(0.0);
	for (int i = 0; i < WAVES; i++) {
		vec4 w = waves[i];
		float k = TAU / w.z;
		float phase = k * dot(w.xy, p) - sqrt(9.8 * k) * wave_time;
		float a = w.w * wave_scale;
		r.x += a * sin(phase);
		r.yz += a * k * cos(phase) * w.xy;
	}
	return r;
}

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

// Expanding rings from raindrops, one drop per grid cell. Returns a slope.
vec2 rain_layer(vec2 p, float t, float density) {
	vec2 cell = floor(p);
	vec2 slope = vec2(0.0);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 c = cell + vec2(float(x), float(y));
			float h = hash12(c);
			float cycle = t * 1.3 + h;
			float age = fract(cycle);
			float n = floor(cycle);
			if (hash12(c + n * 7.13) > density) {
				continue;
			}
			vec2 centre = c + 0.2 + 0.6 * vec2(hash12(c + n), hash12(c.yx + n * 3.7));
			vec2 d = p - centre;
			float len = length(d);
			float x_ring = (len - age) * 24.0;
			float ring = sin(x_ring) * exp(-x_ring * x_ring * 0.05) * (1.0 - age) * (1.0 - age);
			slope += d / max(len, 0.001) * ring;
		}
	}
	return slope;
}

// Wakes and bullet impacts. Returns (slope.x, slope.z, foam).
vec3 impact_ripples(vec2 p) {
	vec3 r = vec3(0.0);
	for (int i = 0; i < MAX_RIPPLES; i++) {
		vec4 s = ripples[i];
		float age = wave_time - s.z;
		if (s.w <= 0.0 || age < 0.0 || age > 3.0) {
			continue;
		}
		vec2 d = p - s.xy;
		float len = length(d);
		float x = (len - age * 1.4) * 14.0;
		float fade = (1.0 - age / 3.0) * s.w;
		float ring = sin(x) * exp(-x * x * 0.08) * fade / (1.0 + len);
		r.xy += d / max(len, 0.001) * ring;
		r.z += smoothstep(0.45, 0.0, len) * max(0.0, 1.0 - age) * s.w * 0.6;
	}
	return r;
}

// Blood plumes that spread and thin out, plus glowing Brine spores.
vec2 blood_field(vec2 p, float n) {
	float blood = 0.0;
	float spores = 0.0;
	for (int i = 0; i < MAX_SPLATS; i++) {
		vec4 s = splats[i];
		float age = wave_time - s.z;
		if (s.w <= 0.0 || age < 0.0 || age > 25.0) {
			continue;
		}
		float radius = 0.25 + sqrt(age) * 0.42;
		float d = length(p - s.xy) + (n - 0.5) * radius * 2.4;
		float body = smoothstep(radius, radius * 0.25, d) * (1.0 - age / 25.0) * s.w;
		blood = max(blood, body);
		vec2 sp = (p - s.xy) / (1.0 + age * 0.12) * 14.0;
		vec2 c = floor(sp);
		float dotted = smoothstep(0.32, 0.05, length(fract(sp) - 0.5)) * step(0.8, hash12(c + float(i) * 17.0));
		float twinkle = 0.6 + 0.4 * sin(wave_time * 3.0 + hash12(c) * TAU);
		spores = max(spores, dotted * twinkle * smoothstep(radius * 1.2, 0.0, d) * (1.0 - age / 25.0));
	}
	return vec2(blood, spores);
}

// Returns (oil coverage, flame intensity).
vec2 oil_field(vec2 p, float n) {
	float cover = 0.0;
	float fire = 0.0;
	for (int i = 0; i < MAX_OIL; i++) {
		vec4 o = oil[i];
		if (o.z <= 0.0) {
			continue;
		}
		float c = smoothstep(o.z, o.z * 0.7, length(p - o.xy) + (n - 0.5) * 1.6);
		vec4 b = burns[i];
		if (b.z >= 0.0) {
			float age = wave_time - b.z;
			float front = smoothstep(0.0, 0.5, age * 1.8 - length(p - b.xy) + (n - 0.5));
			float life = 1.0 - smoothstep(b.w * 0.75, b.w, age);
			fire = max(fire, c * front * life);
			c *= 1.0 - front * smoothstep(b.w * 0.5, b.w, age); // fuel burns off
		}
		cover = max(cover, c);
	}
	return vec2(cover, fire);
}

vec3 view_from_depth(vec2 uv, float depth, mat4 inv_proj) {
	vec4 v = inv_proj * vec4(uv * 2.0 - 1.0, depth, 1.0);
	return v.xyz / v.w;
}

// Screen-space reflection. Returns colour and hit confidence.
vec4 trace_reflection(vec3 origin, vec3 dir, mat4 proj, mat4 inv_proj, float jitter) {
	float stride = 0.12;
	float travelled = stride * jitter;
	float previous = 0.0;
	for (int i = 0; i < ssr_steps; i++) {
		previous = travelled;
		travelled += stride;
		stride *= 1.11;
		vec3 p = origin + dir * travelled;
		vec4 clip = proj * vec4(p, 1.0);
		if (clip.w <= 0.0) {
			break;
		}
		vec2 uv = clip.xy / clip.w * 0.5 + 0.5;
		if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
			break;
		}
		float scene_z = view_from_depth(uv, textureLod(depth_tex, uv, 0.0).r, inv_proj).z;
		float behind = scene_z - p.z; // > 0 once the ray passes behind geometry
		if (behind > 0.02 && behind < stride * 2.0 + 0.3) {
			float lo = previous;
			float hi = travelled;
			for (int j = 0; j < 5; j++) {
				float mid = (lo + hi) * 0.5;
				vec3 q = origin + dir * mid;
				vec4 c = proj * vec4(q, 1.0);
				vec2 u = c.xy / c.w * 0.5 + 0.5;
				float z = view_from_depth(u, textureLod(depth_tex, u, 0.0).r, inv_proj).z;
				if (z > q.z) { hi = mid; uv = u; } else { lo = mid; }
			}
			vec2 edge = smoothstep(vec2(0.0), vec2(0.08), uv) * smoothstep(vec2(0.0), vec2(0.08), 1.0 - uv);
			return vec4(textureLod(screen_tex, uv, 0.5).rgb, edge.x * edge.y);
		}
	}
	return vec4(0.0);
}

void vertex() {
	vec3 wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	VERTEX.y += wave_field(wp.xz).x;
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	vec2 p = world_pos.xz;
	float dist = length(VERTEX);
	float detail_fade = 1.0 / (1.0 + dist * 0.06);
	float n = texture(foam_noise, p * 0.17 + vec2(wave_time * 0.012, -wave_time * 0.009)).r;

	// Surface slope: swell + two scrolling normal maps + rain + wakes.
	vec2 slope = wave_field(p).yz;
	vec2 na = texture(normal_a, p * 0.23 + wave_time * vec2(0.035, 0.021)).xy * 2.0 - 1.0;
	vec2 nb = texture(normal_b, p * 0.61 - wave_time * vec2(0.028, 0.047)).xy * 2.0 - 1.0;
	slope += (na + nb * 0.6) * (0.045 + 0.075 * wave_scale / 3.0) * mix(0.4, 1.0, detail_fade);
	if (rain_amount > 0.0 && dist < 30.0) {
		vec2 rain = rain_layer(p * 3.1, wave_time, rain_amount)
				+ rain_layer(p * 4.7 + 17.3, wave_time * 1.17, rain_amount * 0.8);
		slope += rain * 0.22 * smoothstep(30.0, 8.0, dist);
	}
	vec3 wake = impact_ripples(p);
	slope += wake.xy * 0.9;

	vec2 oil_state = oil_field(p, n);
	slope *= 1.0 - oil_state.x * 0.55; // oil damps small ripples

	vec3 world_normal = normalize(vec3(-slope.x, 1.0, -slope.y));
	if (!FRONT_FACING) {
		world_normal = -world_normal;
	}
	vec3 N = normalize((VIEW_MATRIX * vec4(world_normal, 0.0)).xyz);

	// Refraction: reject samples that belong to geometry above the water.
	float raw = textureLod(depth_tex, SCREEN_UV, 0.0).r;
	float straight_depth = max(0.0, VERTEX.z - view_from_depth(SCREEN_UV, raw, INV_PROJECTION_MATRIX).z);
	vec2 uv = SCREEN_UV + world_normal.xz * refraction_strength * clamp(straight_depth * 2.0, 0.0, 1.0);
	float bent = textureLod(depth_tex, uv, 0.0).r;
	float thickness = VERTEX.z - view_from_depth(uv, bent, INV_PROJECTION_MATRIX).z;
	if (thickness < 0.0) {
		uv = SCREEN_UV;
		thickness = straight_depth;
	}
	vec3 behind = textureLod(screen_tex, uv, 0.0).rgb;
	vec3 transmit = exp(-absorption * turbidity * thickness);
	vec3 body = behind * transmit + murk_color * 0.5 * (1.0 - transmit);

	// Reflection.
	vec3 V = normalize(VIEW);
	float fresnel = 0.02 + 0.98 * pow(1.0 - clamp(dot(N, V), 0.0, 1.0), 5.0);
	vec3 R = reflect(-V, N);
	vec3 world_r = (INV_VIEW_MATRIX * vec4(R, 0.0)).xyz;
	vec3 reflected = sky_reflect * (0.55 + 0.45 * clamp(world_r.y, 0.0, 1.0));
	if (FRONT_FACING) {
		vec4 hit = trace_reflection(VERTEX, R, PROJECTION_MATRIX, INV_PROJECTION_MATRIX,
				hash12(FRAGCOORD.xy));
		reflected = mix(reflected, hit.rgb, hit.a);
	} else {
		body = mix(behind, murk_color, 0.55); // looking up from below
		fresnel *= 0.4;
	}
	vec3 color = mix(body, reflected * reflection_boost, clamp(fresnel, 0.0, 1.0));

	// Foam where water meets geometry, on crests in heavy weather, and on impacts.
	float height = wave_field(p).x;
	float contact = 1.0 - smoothstep(0.0, 0.14, straight_depth * abs(dot(V, (VIEW_MATRIX * vec4(0.0, 1.0, 0.0, 0.0)).xyz)));
	float crest = smoothstep(0.075, 0.2, height) * smoothstep(1.2, 2.6, wave_scale);
	float foam = clamp((contact + crest + wake.z) * smoothstep(0.42, 0.72,
			texture(foam_noise, p * 0.9 + wave_time * 0.03).r), 0.0, 1.0);

	vec2 gore = blood_field(p, n);
	color = mix(color, vec3(0.09, 0.002, 0.002) + color * vec3(0.35, 0.05, 0.05), gore.x * 0.92);

	// Thin-film rainbow sheen on oil.
	// Uses the flat surface angle; per-pixel ripple normals turn the bands into noise.
	float facing = abs(dot(V, (VIEW_MATRIX * vec4(0.0, 1.0, 0.0, 0.0)).xyz));
	float film = n * 2.2 + facing * 2.0;
	vec3 iridescence = 0.5 + 0.5 * cos(TAU * (film + vec3(0.0, 0.33, 0.67)));
	color = mix(color, color * 0.45 + iridescence * (0.008 + fresnel * 0.05), oil_state.x * 0.7);

	// Burning oil.
	float flicker = texture(foam_noise, p * 0.8 + vec2(wave_time * 0.31, wave_time * 0.23)).r
			* texture(foam_noise, p * 1.7 - vec2(wave_time * 0.43, wave_time * 0.17)).r;
	float heat = oil_state.y * smoothstep(0.18, 0.5, flicker);
	vec3 flames = mix(vec3(0.9, 0.12, 0.01), vec3(1.0, 0.65, 0.15), smoothstep(0.4, 1.0, heat)) * heat * 2.4;

	ALBEDO = vec3(foam * 0.35);
	ROUGHNESS = mix(0.09, 0.8, foam);
	SPECULAR = 0.5 * (1.0 - foam);
	NORMAL = N;
	EMISSION = color * (1.0 - foam * 0.7) + flames + vec3(0.05, 0.9, 0.65) * gore.y * 1.8;
}
