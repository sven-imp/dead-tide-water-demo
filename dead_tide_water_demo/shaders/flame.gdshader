shader_type spatial;
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, shadows_disabled;

void vertex() {
	// Billboard that keeps the particle's scale.
	mat4 m = VIEW_MATRIX * mat4(INV_VIEW_MATRIX[0], INV_VIEW_MATRIX[1], INV_VIEW_MATRIX[2], MODEL_MATRIX[3]);
	m = m * mat4(vec4(length(MODEL_MATRIX[0].xyz), 0.0, 0.0, 0.0), vec4(0.0, length(MODEL_MATRIX[1].xyz), 0.0, 0.0),
			vec4(0.0, 0.0, 1.0, 0.0), vec4(0.0, 0.0, 0.0, 1.0));
	MODELVIEW_MATRIX = m;
}

void fragment() {
	vec2 p = UV * 2.0 - 1.0;
	p.x *= 1.0 + (1.0 - UV.y) * 1.4; // taper to a tongue
	float soft = smoothstep(1.0, 0.1, length(p));
	ALBEDO = mix(vec3(1.0, 0.5, 0.08), vec3(0.8, 0.08, 0.0), 1.0 - COLOR.a) * 1.3;
	ALPHA = soft * COLOR.a * 0.55;
}
