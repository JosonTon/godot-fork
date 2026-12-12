#[vertex]

#version 450

#VERSION_DEFINES

void main() {
	vec2 position = vec2((gl_VertexIndex == 1) ? 3.0 : -1.0, (gl_VertexIndex == 2) ? 3.0 : -1.0);
	gl_Position = vec4(position, 0.0, 1.0);
}

#[fragment]

#version 450

#VERSION_DEFINES

layout(set = 0, binding = 0) uniform sampler2D eye_color;
layout(set = 0, binding = 1) uniform sampler2D eye_depth;
layout(set = 0, binding = 2) uniform usampler2D eye_meta;
layout(set = 0, binding = 3) uniform sampler2D current_color;
layout(set = 0, binding = 4) uniform sampler2D current_depth;
layout(set = 0, binding = 5) uniform usampler2D current_meta;
layout(set = 0, binding = 6) uniform sampler2D previous_color;
layout(set = 0, binding = 7) uniform sampler2D previous_depth;
layout(set = 0, binding = 8) uniform usampler2D previous_meta;

layout(set = 0, binding = 9, std430) restrict readonly buffer DrawState {
	mat4 view_projection;
	mat4 inverse_view_projection;
	mat4 probe_transforms[18];
	mat4 probe_inverse_transforms[18];
	vec4 params;
	vec4 grid_params;
	vec4 debug_params;
	vec4 directional_light_direction;
	vec4 directional_light_color;
	vec4 camera_position;
	vec4 transition_params;
	uvec4 probe_masks;
	vec4 reprojection_params;
	vec4 reprojection_control;
}
draw_state;

layout(set = 0, binding = 10) uniform sampler2DArray probe_normal;
layout(set = 0, binding = 11) uniform usampler2DArray probe_object_id;
layout(set = 0, binding = 12) uniform sampler2DArray probe_radial;
layout(set = 0, binding = 13) uniform sampler2DArray probe_albedo;
layout(set = 0, binding = 14) uniform sampler2D native_eye_albedo;
layout(set = 0, binding = 15) uniform sampler2D native_eye_normal;
layout(set = 0, binding = 16) uniform sampler2D native_eye_radial;
layout(set = 0, binding = 17) uniform usampler2D native_eye_object;
layout(set = 0, binding = 18) uniform sampler2D native_eye_depth;

layout(push_constant, std430) uniform AppearanceParams {
	uint art_cell_size;
	uint mode;
	float lod_near;
	float lod_far;
	uint screen_grid_size;
	uint world_lattice_enabled;
	float world_lattice_spacing;
	uint anchor_flags;
}
appearance_params;

layout(location = 0) out vec4 frag_color;

const uint META_VALID = 1u;
const uint SOURCE_EYE = 0u;
const uint SOURCE_CURRENT = 1u;
const uint SOURCE_PREVIOUS = 2u;
const uint SOURCE_INVALID = 3u;

struct Candidate {
	vec4 color;
	float depth;
	uint meta;
	uint object_id;
	uint texel_ref;
	vec3 base_normal;
	float radial_depth;
	bool valid;
	bool native_surface;
	bool material_anchored;
	vec3 native_world;
};

vec3 octahedral_decode(vec2 p_encoded) {
	vec2 encoded = p_encoded * 2.0 - 1.0;
	vec3 normal = vec3(encoded, 1.0 - abs(encoded.x) - abs(encoded.y));
	if (normal.z < 0.0) {
		vec2 sign_not_zero = vec2(normal.x >= 0.0 ? 1.0 : -1.0, normal.y >= 0.0 ? 1.0 : -1.0);
		normal.xy = (vec2(1.0) - abs(normal.yx)) * sign_not_zero;
	}
	return normalize(normal);
}

Candidate load_candidate(sampler2D p_color, sampler2D p_depth, usampler2D p_meta, ivec2 p_pixel) {
	Candidate candidate;
	candidate.native_surface = false;
	candidate.material_anchored = false;
	candidate.native_world = vec3(0.0);
	candidate.color = texelFetch(p_color, p_pixel, 0);
	candidate.depth = texelFetch(p_depth, p_pixel, 0).r;
	uvec2 metadata = texelFetch(p_meta, p_pixel, 0).rg;
	candidate.meta = metadata.x;
	candidate.object_id = 0u;
	candidate.texel_ref = metadata.y == 0u ? 0u : metadata.y - 1u;
	candidate.base_normal = vec3(0.0, 0.0, 1.0);
	candidate.radial_depth = 0.0;
	candidate.valid = (candidate.meta & META_VALID) != 0u &&
			metadata.y != 0u &&
			candidate.color.a > 0.0 &&
			candidate.depth >= 0.0 && candidate.depth <= 1.0 &&
			!isnan(candidate.depth) && !isinf(candidate.depth);
	if (candidate.valid) {
		ivec3 probe_size = textureSize(probe_object_id, 0);
		uint ref = metadata.y - 1u;
		uint face_size = uint(probe_size.x * probe_size.y);
		uint layer = ref / face_size;
		if (layer >= uint(probe_size.z)) {
			candidate.valid = false;
			return candidate;
		}
		uint face_ref = ref % face_size;
		ivec3 coord = ivec3(int(face_ref % uint(probe_size.x)), int(face_ref / uint(probe_size.x)), int(layer));
		candidate.object_id = texelFetch(probe_object_id, coord, 0).r;
		candidate.base_normal = octahedral_decode(texelFetch(probe_normal, coord, 0).ba);
		candidate.radial_depth = texelFetch(probe_radial, coord, 0).r;
		candidate.valid = candidate.object_id != 0u && candidate.radial_depth > 0.0 &&
				!isnan(candidate.radial_depth) && !isinf(candidate.radial_depth) &&
				!any(isnan(candidate.base_normal)) && !any(isinf(candidate.base_normal));
	}
	return candidate;
}

float camera_distance(ivec2 p_pixel, ivec2 p_size, float p_depth) {
	vec2 ndc = (vec2(p_pixel) + vec2(0.5)) / vec2(p_size) * 2.0 - 1.0;
	vec4 world = draw_state.inverse_view_projection * vec4(ndc, p_depth, 1.0);
	if (abs(world.w) < 0.000001 || any(isnan(world)) || any(isinf(world))) {
		return -1.0;
	}
	return length(world.xyz / world.w - draw_state.camera_position.xyz);
}

bool visible_against_eye(Candidate p_candidate, Candidate p_eye, ivec2 p_pixel, ivec2 p_size) {
	// Stable probe occupancy is not proof of current-eye visibility. Raw role
	// diagnostics bypass this check; only the composed image consumes it.
	if (!p_candidate.valid || !p_eye.valid || p_candidate.object_id != p_eye.object_id) {
		return false;
	}
	if (draw_state.debug_params.w <= 0.5) {
		return true;
	}
	float candidate_distance = camera_distance(p_pixel, p_size, p_candidate.depth);
	float eye_distance = camera_distance(p_pixel, p_size, p_eye.depth);
	float minimum = max(draw_state.reprojection_params.x, 0.0001);
	float maximum = max(minimum, min(draw_state.reprojection_params.y, max(draw_state.grid_params.w, 0.001) * 0.25));
	float tolerance = clamp(max(p_candidate.radial_depth, p_eye.radial_depth) /
			max(draw_state.params.x, 1.0) * max(draw_state.reprojection_params.z, 0.25), minimum, maximum);
	return candidate_distance > 0.0 && eye_distance > 0.0 &&
			candidate_distance >= eye_distance - 2.0 * tolerance &&
			candidate_distance <= eye_distance + tolerance &&
			dot(p_candidate.base_normal, p_eye.base_normal) >= 0.5;
}

float screen_bayer4_threshold(ivec2 p_screen_position) {
	const float bayer[16] = float[](
			0.0 / 16.0, 8.0 / 16.0, 2.0 / 16.0, 10.0 / 16.0,
			12.0 / 16.0, 4.0 / 16.0, 14.0 / 16.0, 6.0 / 16.0,
			3.0 / 16.0, 11.0 / 16.0, 1.0 / 16.0, 9.0 / 16.0,
			15.0 / 16.0, 7.0 / 16.0, 13.0 / 16.0, 5.0 / 16.0);
	ivec2 cell = p_screen_position & ivec2(3);
	return bayer[cell.y * 4 + cell.x];
}

float meta_hash_threshold(uint p_meta) {
	return (float((p_meta >> 1u) & 255u) + 0.5) / 256.0;
}

vec3 appearance_world_position(uint p_layer, vec2 p_uv, float p_radial) {
	return (draw_state.probe_transforms[p_layer] * vec4((p_uv * 2.0 - 1.0) * p_radial, -p_radial, 1.0)).xyz;
}

bool appearance_project(vec3 p_world, vec2 p_size, out vec2 r_screen) {
	vec4 clip = draw_state.view_projection * vec4(p_world, 1.0);
	if (clip.w <= 0.000001 || any(isnan(clip)) || any(isinf(clip))) {
		return false;
	}
	r_screen = (clip.xy / clip.w * 0.5 + 0.5) * p_size;
	return clip.z >= 0.0 && clip.z <= clip.w;
}

vec3 light_appearance(vec4 p_albedo, vec4 p_normal) {
	vec3 color = p_albedo.rgb;
	if (draw_state.directional_light_direction.w > 0.5) {
		float diffuse = max(dot(octahedral_decode(p_normal.rg), normalize(draw_state.directional_light_direction.xyz)), 0.0);
		color = clamp(color * (vec3(draw_state.directional_light_color.a) + draw_state.directional_light_color.rgb * diffuse), vec3(0.0), vec3(1.0));
	}
	return color;
}

Candidate load_native_eye(ivec2 p_pixel, ivec2 p_size) {
	Candidate candidate;
	vec4 albedo = texelFetch(native_eye_albedo, p_pixel, 0);
	vec4 normal = texelFetch(native_eye_normal, p_pixel, 0);
	candidate.color = vec4(light_appearance(albedo, normal), 1.0);
	candidate.depth = texelFetch(native_eye_depth, p_pixel, 0).r;
	candidate.object_id = texelFetch(native_eye_object, p_pixel, 0).r;
	candidate.texel_ref = 0u; // Not a probe identity; native_surface guards its use.
	candidate.meta = META_VALID;
	candidate.native_surface = true;
	candidate.material_anchored = abs(albedo.a - 128.0 / 255.0) < 0.001;
	candidate.base_normal = octahedral_decode(normal.ba);
	candidate.radial_depth = texelFetch(native_eye_radial, p_pixel, 0).r;
	vec2 ndc = (vec2(p_pixel) + vec2(0.5)) / vec2(p_size) * 2.0 - 1.0;
	vec4 world = draw_state.inverse_view_projection * vec4(ndc, candidate.depth, 1.0);
	candidate.native_world = abs(world.w) > 0.000001 ? world.xyz / world.w : vec3(0.0);
	candidate.valid = albedo.a > 0.0 && candidate.object_id != 0u && candidate.depth > 0.0 && candidate.depth <= 1.0 &&
			abs(world.w) > 0.000001 && !any(isnan(world)) && !any(isinf(world));
	uint debug_view = uint(clamp(round(draw_state.debug_params.x), 0.0, 15.0));
	if (debug_view == 1u) {
		candidate.color.rgb = vec3(1.0, 0.35, 0.05);
	} else if (debug_view == 2u) {
		float distance = length(candidate.native_world - draw_state.camera_position.xyz);
		candidate.color.rgb = vec3(clamp(log2(1.0 + distance) / log2(1.0 + max(draw_state.params.w, 0.001)), 0.0, 1.0));
	} else if (debug_view == 3u) {
		candidate.color.rgb = octahedral_decode(normal.rg) * 0.5 + 0.5;
	} else if (debug_view == 4u) {
		uint hash = candidate.object_id;
		hash ^= hash >> 16u;
		hash *= 0x7feb352du;
		hash ^= hash >> 15u;
		hash *= 0x846ca68bu;
		hash ^= hash >> 16u;
		candidate.color.rgb = vec3(float(hash & 255u), float((hash >> 8u) & 255u), float((hash >> 16u) & 255u)) / 255.0;
	} else if (debug_view == 8u) {
		candidate.color.rgb = candidate.base_normal * 0.5 + 0.5;
	} else if (debug_view == 15u) {
		candidate.color.rgb = candidate.material_anchored ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 1.0, 0.0);
	}
	return candidate;
}

Candidate load_coverage_eye(ivec2 p_pixel, ivec2 p_size) {
	if ((appearance_params.anchor_flags & 256u) != 0u) {
		return load_native_eye(p_pixel, p_size);
	}
	return load_candidate(eye_color, eye_depth, eye_meta, p_pixel);
}

vec3 square_appearance(Candidate p_surface, vec3 p_world, vec2 p_pixel, vec2 p_size, uint p_role, uint p_level, out bool r_hit) {
	r_hit = false;
	uint probe_size = uint(draw_state.params.x);
	uint probe = p_surface.texel_ref / (probe_size * probe_size * 6u);
	// Locate from the actual fragment, rather than from its fine support owner.
	// Otherwise candidate windows change at arbitrary fine-splat boundaries.
	float best_forward = -1.0;
	uint face = 0u;
	vec3 face_position = vec3(0.0);
	for (uint f = 0u; f < 6u; f++) {
		vec3 local = (draw_state.probe_inverse_transforms[probe * 6u + f] * vec4(p_world, 1.0)).xyz;
		if (-local.z > best_forward) {
			best_forward = -local.z;
			face = f;
			face_position = local;
		}
	}
	if (best_forward <= 0.000001) {
		return p_surface.color.rgb;
	}
	uint face_mask = p_role == SOURCE_EYE ? draw_state.probe_masks.x : (p_role == SOURCE_CURRENT ? draw_state.probe_masks.y : draw_state.probe_masks.z);
	if ((face_mask & (1u << face)) == 0u) {
		return p_surface.color.rgb;
	}
	vec2 uv = face_position.xy / best_forward * 0.5 + 0.5;
	ivec2 fine_coord = clamp(ivec2(floor(uv * float(probe_size))), ivec2(0), ivec2(int(probe_size) - 1));
	int level = int(clamp(p_level, 1u, 16u));
	ivec2 origin_cell = fine_coord / level;
	uint layer = probe * 6u + face;
	uint best_id = 0xffffffffu;
	vec3 result = p_surface.color.rgb;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			ivec2 cell = origin_cell + ivec2(x, y);
			ivec2 coord = cell * level + ivec2(level / 2);
			if (any(lessThan(coord, ivec2(0))) || any(greaterThanEqual(coord, ivec2(int(probe_size))))) {
				continue;
			}
			ivec3 sample_coord = ivec3(coord, int(layer));
			if (texelFetch(probe_object_id, sample_coord, 0).r != p_surface.object_id) {
				continue;
			}
			float radial = texelFetch(probe_radial, sample_coord, 0).r;
			vec4 albedo = texelFetch(probe_albedo, sample_coord, 0);
			vec4 normals = texelFetch(probe_normal, sample_coord, 0);
			vec3 base_normal = octahedral_decode(normals.ba);
			if (radial <= 0.0 || albedo.a <= 0.0 || isnan(radial) || isinf(radial) || dot(base_normal, p_surface.base_normal) < 0.8) {
				continue;
			}
			vec2 sample_uv = (vec2(coord) + vec2(0.5)) / float(probe_size);
			vec3 anchor = appearance_world_position(layer, sample_uv, radial);
			float world_span = 2.0 * radial * float(level) / float(probe_size);
			vec3 delta = p_world - anchor;
			float plane_error = abs(dot(delta, base_normal));
			if (plane_error > max(draw_state.reprojection_params.x, world_span * 0.15) || length(delta) > world_span * 2.5) {
				continue;
			}
			vec2 center;
			if (!appearance_project(anchor, p_size, center)) {
				continue;
			}
			float half_uv = 0.5 * float(level) / float(probe_size);
			vec2 edge_x;
			vec2 edge_y;
			if (!appearance_project(appearance_world_position(layer, sample_uv + vec2(half_uv, 0.0), radial), p_size, edge_x) ||
					!appearance_project(appearance_world_position(layer, sample_uv + vec2(0.0, half_uv), radial), p_size, edge_y)) {
				continue;
			}
			float half_size = max(max(abs(edge_x.x - center.x), abs(edge_x.y - center.y)), max(abs(edge_y.x - center.x), abs(edge_y.y - center.y)));
			// Appearance support is bounded independently of geometry support.
			// A miss retains the baseline color and never creates a geometric hole.
			if (half_size < 0.5 || half_size > 48.0 || max(abs(p_pixel.x - center.x), abs(p_pixel.y - center.y)) > half_size) {
				continue;
			}
			uint cell_id = face * probe_size * probe_size + uint(coord.y) * probe_size + uint(coord.x);
			if (cell_id < best_id) {
				best_id = cell_id;
				result = light_appearance(albedo, normals);
				r_hit = true;
			}
		}
	}
	return result;
}

// Research-only composite appearance helpers. anchor_flags bit 0 selects
// guarded bilinear filtering; bit 1 selects direct surface-cell ownership.
// The caller supplies one shared Eye query for composed Current/Previous colors.
// This never modifies candidate validity, geometry coverage, or selected depth.

bool world_lattice_finite3(vec3 p_value) {
	return !any(isnan(p_value)) && !any(isinf(p_value));
}

vec3 captured_surface_position(Candidate p_surface) {
	if (p_surface.native_surface) {
		return p_surface.native_world;
	}
	uint side = uint(textureSize(probe_radial, 0).x);
	uint layer = p_surface.texel_ref / (side * side);
	uint ref = p_surface.texel_ref % (side * side);
	vec2 uv = (vec2(ref % side, ref / side) + vec2(0.5)) / float(side);
	return appearance_world_position(layer, uv, p_surface.radial_depth);
}

bool world_lattice_cell_less(ivec2 p_a, ivec2 p_b) {
	// Signed, world-relative ordering: no probe slot, frame, or screen hash.
	return p_a.y < p_b.y || (p_a.y == p_b.y && p_a.x < p_b.x);
}

bool native_material_anchor_sample(Candidate p_surface, vec3 p_anchor, vec3 p_normal, float p_spacing, out vec3 r_color) {
	r_color = p_surface.color.rgb;
	if (!p_surface.native_surface || !p_surface.material_anchored) {
		return false;
	}
	ivec2 size = textureSize(native_eye_albedo, 0);
	vec2 screen;
	if (!appearance_project(p_anchor, vec2(size), screen)) {
		return false;
	}
	vec3 axis_normal = abs(p_normal);
	int k = axis_normal.x >= axis_normal.y && axis_normal.x >= axis_normal.z ? 0 : (axis_normal.y >= axis_normal.z ? 1 : 2);
	int i = (k + 1) % 3;
	int j = (k + 2) % 3;
	ivec2 cell = ivec2(floor(vec2(p_anchor[i], p_anchor[j]) / p_spacing + vec2(0.5)));
	ivec2 first = ivec2(floor(screen - vec2(0.5)));
	vec3 color_sum = vec3(0.0);
	float count = 0.0;
	float tolerance = max(0.001, min(0.03, p_spacing * 0.125));
	for (int y = 0; y < 2; y++) {
		for (int x = 0; x < 2; x++) {
			ivec2 pixel = first + ivec2(x, y);
			if (any(lessThan(pixel, ivec2(0))) || any(greaterThanEqual(pixel, size))) {
				continue;
			}
			Candidate tap = load_native_eye(pixel, size);
			if (!tap.valid || !tap.material_anchored || tap.object_id != p_surface.object_id || dot(tap.base_normal, p_normal) < 0.8 ||
					abs(dot(tap.native_world - p_anchor, p_normal)) > tolerance) {
				continue;
			}
			vec3 tap_axis_normal = abs(tap.base_normal);
			int tap_k = tap_axis_normal.x >= tap_axis_normal.y && tap_axis_normal.x >= tap_axis_normal.z ? 0 : (tap_axis_normal.y >= tap_axis_normal.z ? 1 : 2);
			if (tap_k != k) {
				continue;
			}
			ivec2 tap_cell = ivec2(floor(vec2(tap.native_world[i], tap.native_world[j]) / p_spacing + vec2(0.5)));
			if (any(notEqual(tap_cell, cell))) {
				continue;
			}
			color_sum += tap.color.rgb;
			count += 1.0;
		}
	}
	if (count < 0.5) {
		return false;
	}
	r_color = color_sum / count;
	return true;
}

bool world_lattice_sample_weighted(Candidate p_surface, vec3 p_anchor, vec3 p_plane_normal,
		uint p_role, float p_spacing, out vec3 r_color, out float r_mass) {
	r_color = p_surface.color.rgb;
	r_mass = 0.0;
	// A native Eye hit exists even when no cube texel captured the geometry.
	// Prefer an actually visible canonical cell; offscreen/missing cell queries
	// can still consult the bounded probe lookup below.
	if (native_material_anchor_sample(p_surface, p_anchor, p_plane_normal, p_spacing, r_color)) {
		r_mass = 1.0;
		return true;
	}
	ivec3 dimensions = textureSize(probe_object_id, 0);
	if (dimensions.x <= 0 || dimensions.y != dimensions.x || dimensions.z < 6) {
		return false;
	}
	uint probe_size = uint(dimensions.x);
	uint probe = p_surface.texel_ref / (probe_size * probe_size * 6u);
	if (probe >= 3u || (probe + 1u) * 6u > uint(dimensions.z)) {
		return false;
	}
	uint face_mask = p_role == SOURCE_EYE ? draw_state.probe_masks.x :
			(p_role == SOURCE_CURRENT ? draw_state.probe_masks.y : draw_state.probe_masks.z);
	if (p_role > SOURCE_PREVIOUS) {
		return false;
	}
	// Choose the face from the actual anchor, not the fragment or its old texel.
	float best_forward = -1.0;
	uint face = 0u;
	vec3 face_position = vec3(0.0);
	for (uint f = 0u; f < 6u; f++) {
		vec3 local = (draw_state.probe_inverse_transforms[probe * 6u + f] * vec4(p_anchor, 1.0)).xyz;
		if (!world_lattice_finite3(local)) {
			return false;
		}
		if (-local.z > best_forward) {
			best_forward = -local.z;
			face = f;
			face_position = local;
		}
	}
	if (best_forward <= 0.000001 || (face_mask & (1u << face)) == 0u) {
		return false;
	}
	vec2 uv = face_position.xy / best_forward * 0.5 + 0.5;
	if (any(isnan(uv)) || any(isinf(uv)) || any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)))) {
		return false;
	}
	uint layer = probe * 6u + face;
	bool bilinear = (appearance_params.anchor_flags & 1u) != 0u;
	bool material_anchor_enabled = (appearance_params.anchor_flags & 128u) != 0u;
	uint source_face_ref = p_surface.texel_ref % (probe_size * probe_size);
	ivec3 source_coord = ivec3(int(source_face_ref % probe_size), int(source_face_ref / probe_size), int(p_surface.texel_ref / (probe_size * probe_size)));
	bool canonical = material_anchor_enabled && (p_surface.native_surface ? p_surface.material_anchored : abs(texelFetch(probe_albedo, source_coord, 0).a - 128.0 / 255.0) < 0.001);
	vec3 axis_normal = abs(p_plane_normal);
	int chart_k = axis_normal.x >= axis_normal.y && axis_normal.x >= axis_normal.z ? 0 : (axis_normal.y >= axis_normal.z ? 1 : 2);
	int chart_i = (chart_k + 1) % 3;
	int chart_j = (chart_k + 2) % 3;
	ivec2 target_cell = ivec2(floor(vec2(p_anchor[chart_i], p_anchor[chart_j]) / p_spacing + vec2(0.5)));
	vec2 sample_position = uv * float(probe_size) - vec2(0.5);
	ivec2 first = bilinear ? ivec2(floor(sample_position)) : ivec2(floor(uv * float(probe_size)));
	if (canonical) {
		first = ivec2(floor(sample_position)) - ivec2(1);
	}
	vec2 fraction = fract(sample_position);
	vec3 albedo_sum = vec3(0.0);
	vec3 normal_sum = vec3(0.0);
	float weight_sum = 0.0;
	// Tolerance is bounded in world units and does not follow probe radius.
	// This is appearance rejection only; a miss retains the original color.
	float plane_tolerance = max(0.001, min(0.03, p_spacing * 0.125));
	int sample_extent = canonical ? 4 : 2;
	for (int y = 0; y < sample_extent; y++) {
		for (int x = 0; x < sample_extent; x++) {
			if (!canonical && !bilinear && (x != 0 || y != 0)) {
				continue;
			}
			float weight = canonical ? 1.0 : (bilinear ?
					(x == 0 ? 1.0 - fraction.x : fraction.x) * (y == 0 ? 1.0 - fraction.y : fraction.y) : 1.0);
			if (weight <= 0.000001) {
				continue;
			}
			ivec2 coord = first + ivec2(x, y);
			// Cross-face taps are deliberately absent in this first experiment.
			// Missing taps lose their weight; never clamp them into a valid texel.
			if (any(lessThan(coord, ivec2(0))) || any(greaterThanEqual(coord, dimensions.xy))) {
				continue;
			}
			ivec3 sample_coord = ivec3(coord, int(layer));
			if (texelFetch(probe_object_id, sample_coord, 0).r != p_surface.object_id) {
				continue;
			}
			float radial = texelFetch(probe_radial, sample_coord, 0).r;
			vec4 albedo = texelFetch(probe_albedo, sample_coord, 0);
			vec4 encoded_normals = texelFetch(probe_normal, sample_coord, 0);
			if (radial <= 0.0 || isnan(radial) || isinf(radial) || albedo.a <= 0.0 ||
					any(isnan(albedo)) || any(isinf(albedo)) || any(isnan(encoded_normals)) || any(isinf(encoded_normals))) {
				continue;
			}
			vec3 base_normal = octahedral_decode(encoded_normals.ba);
			vec3 shading_normal = octahedral_decode(encoded_normals.rg);
			if (!world_lattice_finite3(base_normal) || !world_lattice_finite3(shading_normal) || dot(base_normal, p_plane_normal) < 0.8) {
				continue;
			}
			vec2 tap_uv = (vec2(coord) + vec2(0.5)) / float(probe_size);
			vec3 tap_world = appearance_world_position(layer, tap_uv, radial);
			if (canonical) {
				ivec2 tap_cell = ivec2(floor(vec2(tap_world[chart_i], tap_world[chart_j]) / p_spacing + vec2(0.5)));
				vec3 tap_axis_normal = abs(base_normal);
				int tap_k = tap_axis_normal.x >= tap_axis_normal.y && tap_axis_normal.x >= tap_axis_normal.z ? 0 : (tap_axis_normal.y >= tap_axis_normal.z ? 1 : 2);
				if (abs(albedo.a - 128.0 / 255.0) >= 0.001 || tap_k != chart_k || any(notEqual(tap_cell, target_cell))) {
					continue;
				}
			}
			// Compare reconstructed positions to the plane, not radial values:
			// valid neighboring taps on a sloped plane have different radial depth.
			if (!world_lattice_finite3(tap_world) || abs(dot(tap_world - p_anchor, p_plane_normal)) > plane_tolerance) {
				continue;
			}
			albedo_sum += albedo.rgb * weight;
			normal_sum += shading_normal * weight;
			weight_sum += weight;
		}
	}
	if (weight_sum <= 0.000001 || !world_lattice_finite3(normal_sum) || dot(normal_sum, normal_sum) <= 0.000001) {
		return false;
	}
	vec3 color = albedo_sum / weight_sum;
	vec3 shading_normal = normalize(normal_sum);
	if (draw_state.directional_light_direction.w > 0.5) {
		float diffuse = max(dot(shading_normal, normalize(draw_state.directional_light_direction.xyz)), 0.0);
		color = clamp(color * (vec3(draw_state.directional_light_color.a) + draw_state.directional_light_color.rgb * diffuse), vec3(0.0), vec3(1.0));
	}
	if (!world_lattice_finite3(color)) {
		return false;
	}
	r_color = color;
	// Matching baked cells contain a complete material evaluation. Their count
	// is sampling redundancy, not missing area to fill with another cell's RGB.
	r_mass = canonical ? 1.0 : clamp(weight_sum, 0.0, 1.0);
	return true;
}

bool world_lattice_sample(Candidate p_surface, vec3 p_anchor, vec3 p_plane_normal,
		uint p_role, float p_spacing, out vec3 r_color) {
	float mass;
	bool sampled = world_lattice_sample_weighted(p_surface, p_anchor, p_plane_normal, p_role, p_spacing, r_color, mass);
	// Preserve the E and earlier candidates' exact acceptance threshold.
	return sampled && mass >= 0.5;
}

bool world_lattice_plane_hit(vec2 p_screen, vec2 p_viewport, vec3 p_origin, vec3 p_normal, out vec3 r_world) {
	vec2 ndc = p_screen / p_viewport * 2.0 - 1.0;
	// Two finite reversed-Z points define the ray, including orthographic views.
	// Avoid depth zero because an infinite far plane can produce w=0 there.
	vec4 near_point = draw_state.inverse_view_projection * vec4(ndc, 1.0, 1.0);
	vec4 inner_point = draw_state.inverse_view_projection * vec4(ndc, 0.5, 1.0);
	if (abs(near_point.w) <= 0.000001 || abs(inner_point.w) <= 0.000001 ||
			any(isnan(near_point)) || any(isinf(near_point)) || any(isnan(inner_point)) || any(isinf(inner_point))) {
		return false;
	}
	vec3 origin = near_point.xyz / near_point.w;
	vec3 direction = inner_point.xyz / inner_point.w - origin;
	float ray_length = length(direction);
	if (!world_lattice_finite3(direction) || ray_length <= 0.000001) {
		return false;
	}
	direction /= ray_length;
	float denominator = dot(direction, p_normal);
	if (abs(denominator) <= 0.00001) {
		return false;
	}
	float distance = dot(p_origin - origin, p_normal) / denominator;
	r_world = origin + distance * direction;
	return distance >= 0.0 && world_lattice_finite3(r_world);
}

vec3 world_lattice_coverage_appearance(Candidate p_surface, vec3 p_shared_world, vec3 p_shared_normal,
		vec2 p_pixel, vec2 p_viewport, uint p_role, out bool r_full_hit, out bool r_any_hit) {
	r_full_hit = false;
	r_any_hit = false;
	float spacing = appearance_params.world_lattice_spacing;
	if (!p_surface.valid || !world_lattice_finite3(p_shared_world) || !world_lattice_finite3(p_shared_normal) ||
			dot(p_shared_normal, p_shared_normal) <= 0.000001 || isnan(spacing) || isinf(spacing) || spacing < 0.001 || spacing > 16.0) {
		return p_surface.color.rgb;
	}
	vec3 normal = normalize(p_shared_normal);
	vec3 absolute_normal = abs(normal);
	int k = absolute_normal.x >= absolute_normal.y && absolute_normal.x >= absolute_normal.z ? 0 :
			(absolute_normal.y >= absolute_normal.z ? 1 : 2);
	int i = (k + 1) % 3;
	int j = (k + 2) % 3;
	float display_size = float(clamp(appearance_params.screen_grid_size, 1u, 8u));
	vec2 block_origin = floor(p_pixel / display_size) * display_size;
	// The crisp style narrows the colour transition kernel to the central half
	// of the display block. Keep its true centre at 2.0 for P=4, not the legacy
	// geometry sample at 2.5. This intentionally trades area fidelity for detail.
	float inset = (appearance_params.anchor_flags & 8u) != 0u ? display_size * 0.25 : 0.0;
	vec2 minimum = vec2(1e20);
	vec2 maximum = vec2(-1e20);
	for (int y = 0; y < 2; y++) {
		for (int x = 0; x < 2; x++) {
			// Integrate the actual display block [4*i,4*i+4]. The existing
			// geometry ray is at 4*i+2.5 and is deliberately not re-centred.
			vec2 corner = min(block_origin + vec2(inset) + vec2(float(x), float(y)) * (display_size - 2.0 * inset), p_viewport);
			vec3 world;
			if (!world_lattice_plane_hit(corner, p_viewport, p_shared_world, normal, world)) {
				return p_surface.color.rgb;
			}
			vec2 chart = vec2(world[i], world[j]) / spacing;
			if (any(greaterThan(abs(chart), vec2(1048576.0)))) {
				return p_surface.color.rgb;
			}
			minimum = min(minimum, chart);
			maximum = max(maximum, chart);
		}
	}
	// This first filter integrates a chart-space BOX bounding the projected
	// footprint, not the exact perspective polygon. Oblique footprints can be
	// softer. Continuous support limiting bounds work to at most 3x3 cells;
	// minified distant detail is not fully band-limited by this research path.
	vec2 midpoint = (minimum + maximum) * 0.5;
	vec2 width = clamp(maximum - minimum, vec2(0.00001), vec2(2.0));
	minimum = midpoint - width * 0.5;
	maximum = midpoint + width * 0.5;
	float area = width.x * width.y;
	ivec2 first_cell = ivec2(floor(minimum + vec2(0.5)));
	vec3 color_sum = vec3(0.0);
	float valid_mass = 0.0;
	for (int y = 0; y < 3; y++) {
		for (int x = 0; x < 3; x++) {
			ivec2 cell = first_cell + ivec2(x, y);
			vec2 overlap = max(vec2(0.0), min(maximum, vec2(cell) + vec2(0.5)) - max(minimum, vec2(cell) - vec2(0.5)));
			float coverage = overlap.x * overlap.y / area;
			if (coverage <= 0.000001) {
				continue;
			}
			vec3 anchor = p_shared_world;
			anchor[i] = float(cell.x) * spacing;
			anchor[j] = float(cell.y) * spacing;
			anchor[k] = p_shared_world[k] -
					(normal[i] * (anchor[i] - p_shared_world[i]) + normal[j] * (anchor[j] - p_shared_world[j])) / normal[k];
			vec3 color;
			float mass;
			if (world_lattice_sample_weighted(p_surface, anchor, normal, p_role, spacing, color, mass)) {
				float weight = coverage * mass;
				color_sum += weight * color;
				valid_mass += weight;
			}
		}
	}
	// Missing same-surface samples retain their own share of the safe centre
	// colour. No low-mass renormalization or 0.5 whole-filter acceptance jump.
	vec3 result = color_sum + max(0.0, 1.0 - valid_mass) * p_surface.color.rgb;
	if (!world_lattice_finite3(result)) {
		return p_surface.color.rgb;
	}
	r_full_hit = valid_mass >= 0.999;
	r_any_hit = valid_mass > 0.000001;
	return clamp(result, vec3(0.0), vec3(1.0));
}

vec3 world_lattice_appearance(Candidate p_surface, vec3 p_shared_world, vec3 p_shared_normal,
		vec2 p_pixel, vec2 p_viewport_size, uint p_role, out bool r_hit) {
	r_hit = false;
	if (!p_surface.valid || p_surface.object_id == 0u || !world_lattice_finite3(p_shared_world) ||
			!world_lattice_finite3(p_shared_normal) || dot(p_shared_normal, p_shared_normal) <= 0.000001 ||
			any(isnan(p_pixel)) || any(isinf(p_pixel)) || any(isnan(p_viewport_size)) || any(isinf(p_viewport_size)) ||
			any(lessThanEqual(p_viewport_size, vec2(0.0)))) {
		return p_surface.color.rgb;
	}
	float spacing = appearance_params.world_lattice_spacing;
	if (isnan(spacing) || isinf(spacing) || spacing < 0.001 || spacing > 16.0) {
		return p_surface.color.rgb;
	}
	vec3 normal = normalize(p_shared_normal);
	vec3 absolute_normal = abs(normal);
	// Ties have a deterministic axis priority. This is a static planar chart,
	// not a persistent parameterization of curved or animated geometry.
	int k = absolute_normal.x >= absolute_normal.y && absolute_normal.x >= absolute_normal.z ? 0 :
			(absolute_normal.y >= absolute_normal.z ? 1 : 2);
	int i = (k + 1) % 3;
	int j = (k + 2) % 3;
	vec2 chart_position = vec2(p_shared_world[i], p_shared_world[j]) / spacing;
	// Keep conversion and cell-center construction inside a useful float range.
	if (any(greaterThan(abs(chart_position), vec2(1048576.0)))) {
		return p_surface.color.rgb;
	}
	ivec2 origin_cell = ivec2(floor(chart_position + vec2(0.5)));
	if ((appearance_params.anchor_flags & 2u) != 0u) {
		// A fixed outer display grid already supplies screen regularity. This
		// variant keeps inner cell ownership entirely on the perspective surface,
		// avoiding view-dependent overlap competition between projected squares.
		vec3 anchor = p_shared_world;
		anchor[i] = float(origin_cell.x) * spacing;
		anchor[j] = float(origin_cell.y) * spacing;
		anchor[k] = p_shared_world[k] -
				(normal[i] * (anchor[i] - p_shared_world[i]) + normal[j] * (anchor[j] - p_shared_world[j])) / normal[k];
		vec3 color;
		r_hit = world_lattice_sample(p_surface, anchor, normal, p_role, spacing, color);
		return r_hit ? color : p_surface.color.rgb;
	}
	vec3 tangent_i = vec3(0.0);
	vec3 tangent_j = vec3(0.0);
	tangent_i[i] = 1.0;
	tangent_i[k] = -normal[i] / normal[k];
	tangent_j[j] = 1.0;
	tangent_j[k] = -normal[j] / normal[k];
	bool winner_valid = false;
	ivec2 winner_cell = ivec2(0);
	vec3 winner_anchor = vec3(0.0);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			ivec2 cell = origin_cell + ivec2(x, y);
			if (winner_valid && !world_lattice_cell_less(cell, winner_cell)) {
				continue;
			}
			vec2 lattice = vec2(cell) * spacing;
			vec3 anchor = p_shared_world;
			anchor[i] = lattice.x;
			anchor[j] = lattice.y;
			anchor[k] = p_shared_world[k] -
					(normal[i] * (anchor[i] - p_shared_world[i]) + normal[j] * (anchor[j] - p_shared_world[j])) / normal[k];
			vec2 center;
			if (!world_lattice_finite3(anchor) || !appearance_project(anchor, p_viewport_size, center)) {
				continue;
			}
			float half_size = 0.0;
			bool corners_valid = true;
			for (int cy = -1; cy <= 1; cy += 2) {
				for (int cx = -1; cx <= 1; cx += 2) {
					vec3 corner = anchor + 0.5 * spacing * (float(cx) * tangent_i + float(cy) * tangent_j);
					vec2 corner_screen;
					if (!appearance_project(corner, p_viewport_size, corner_screen)) {
						corners_valid = false;
						continue;
					}
					vec2 extent = abs(corner_screen - center);
					half_size = max(half_size, max(extent.x, extent.y));
				}
			}
			if (!corners_valid || isnan(half_size) || isinf(half_size) || half_size < 0.5 || half_size > 48.0 ||
					max(abs(p_pixel.x - center.x), abs(p_pixel.y - center.y)) > half_size) {
				continue;
			}
			winner_valid = true;
			winner_cell = cell;
			winner_anchor = anchor;
		}
	}
	if (!winner_valid) {
		return p_surface.color.rgb;
	}
	vec3 color;
	r_hit = world_lattice_sample(p_surface, winner_anchor, normal, p_role, spacing, color);
	return r_hit ? color : p_surface.color.rgb;
}

vec3 surface_appearance(Candidate p_surface, Candidate p_eye, uint p_role, ivec2 p_pixel, ivec2 p_size, out bool r_full_hit, out bool r_any_hit) {
	r_full_hit = false;
	r_any_hit = false;
	vec2 pixel_center = vec2(p_pixel) + vec2(0.5);
	vec2 ndc = pixel_center / vec2(p_size) * 2.0 - 1.0;
	// Both valid stable roles query the same Eye surface point/normal. Rebuilding
	// a chart from each approximate role depth would reintroduce cell disagreement.
	Candidate query = p_surface;
	// Raw role diagnostics deliberately bypass Eye visibility, so their chart
	// must remain on their own surface, even for another layer of the same mesh.
	bool composed = uint(clamp(round(draw_state.reprojection_control.w), 0.0, 3.0)) == 0u;
	if (composed && appearance_params.world_lattice_enabled != 0u && p_eye.valid && p_eye.object_id == p_surface.object_id) {
		query = p_eye;
	}
	vec4 world = draw_state.inverse_view_projection * vec4(ndc, query.depth, 1.0);
	if (abs(world.w) <= 0.000001 || any(isnan(world)) || any(isinf(world))) {
		return p_surface.color.rgb;
	}
	vec3 position = world.xyz / world.w;
	if (appearance_params.world_lattice_enabled != 0u && (appearance_params.anchor_flags & 16u) != 0u) {
		// Recover the actual captured sample plane, rather than treating an
		// expanded splat's interpolated depth as a point on that plane. Smooth
		// vertex normals still describe a tangent approximation on curved meshes.
		vec3 plane_origin = captured_surface_position(query);
		vec3 plane_hit;
		if (!world_lattice_finite3(plane_origin) || !world_lattice_plane_hit(pixel_center, vec2(p_size), plane_origin, query.base_normal, plane_hit)) {
			return p_surface.color.rgb;
		}
		position = plane_hit;
	}
	if (appearance_params.world_lattice_enabled != 0u) {
		if ((appearance_params.anchor_flags & 6u) == 6u) {
			return world_lattice_coverage_appearance(p_surface, position, query.base_normal, pixel_center, vec2(p_size), p_role, r_full_hit, r_any_hit);
		}
		vec3 appearance = world_lattice_appearance(p_surface, position, query.base_normal, pixel_center, vec2(p_size), p_role, r_full_hit);
		r_any_hit = r_full_hit;
		return appearance;
	}
	bool hit_near;
	vec3 appearance = square_appearance(p_surface, position, pixel_center, vec2(p_size), p_role, appearance_params.art_cell_size, hit_near);
	r_full_hit = hit_near;
	r_any_hit = hit_near;
	if (appearance_params.mode == 2u) {
		float blend = smoothstep(appearance_params.lod_near, appearance_params.lod_far, length(position - draw_state.camera_position.xyz));
		bool hit_far;
		vec3 far_appearance = square_appearance(p_surface, position, pixel_center, vec2(p_size), p_role, min(appearance_params.art_cell_size * 4u, 16u), hit_far);
		appearance = mix(appearance, far_appearance, blend);
		r_full_hit = (blend >= 1.0 || hit_near) && (blend <= 0.0 || hit_far);
		r_any_hit = (blend < 1.0 && hit_near) || (blend > 0.0 && hit_far);
	}
	return appearance;
}

vec3 role_color(uint p_role) {
	if (p_role == SOURCE_CURRENT) {
		return vec3(1.0, 0.12, 0.72);
	}
	if (p_role == SOURCE_PREVIOUS) {
		return vec3(1.0, 0.88, 0.05);
	}
	return vec3(0.0, 0.82, 1.0);
}

void resolve_screen_coverage(ivec2 p_origin, int p_cell, ivec2 p_size, uint p_debug) {
	// Use current-eye visibility at each physical coverage_sample, so a thin surface
	// need not pass through the one coarse centre ray to remain visible.
	// This is coverage of the existing splat support, not exact mesh coverage.
	ivec2 representative_pixel = min(p_origin + ivec2(p_cell / 2), p_size - ivec2(1));
	Candidate representative = load_coverage_eye(representative_pixel, p_size);
	float representative_distance = representative.valid ? 0.0 : 1e20;
	vec3 raw_sum = vec3(0.0);
	float sample_count = 0.0;
	float covered_count = 0.0;
	float nearest_depth = 0.0;
	for (int y = 0; y < p_cell; y++) {
		for (int x = 0; x < p_cell; x++) {
			ivec2 sample_pixel = p_origin + ivec2(x, y);
			if (any(greaterThanEqual(sample_pixel, p_size))) {
				continue;
			}
			sample_count += 1.0;
			Candidate coverage_sample = load_coverage_eye(sample_pixel, p_size);
			if (!coverage_sample.valid) {
				continue;
			}
			covered_count += 1.0;
			raw_sum += coverage_sample.color.rgb;
			nearest_depth = max(nearest_depth, coverage_sample.depth);
			vec2 delta = vec2(sample_pixel - (p_origin + ivec2(p_cell / 2)));
			float distance = dot(delta, delta);
			if (distance < representative_distance) {
				representative = coverage_sample;
				representative_pixel = sample_pixel;
				representative_distance = distance;
			}
		}
	}
	if (covered_count <= 0.0 || !representative.valid) {
		discard;
	}
	// Keep a single sharp world-cell appearance over the main same-surface
	// region. Only already-visible, distinct surfaces at the block boundary
	// retain their physical coverage_sample colours; never fetch hidden neighbour taps.
	float same_count = 0.0;
	vec3 same_sum = vec3(0.0);
	vec3 representative_origin = captured_surface_position(representative);
	float plane_tolerance = max(0.001, min(0.03, appearance_params.world_lattice_spacing * 0.125));
	for (int y = 0; y < p_cell; y++) {
		for (int x = 0; x < p_cell; x++) {
			ivec2 sample_pixel = p_origin + ivec2(x, y);
			if (any(greaterThanEqual(sample_pixel, p_size))) {
				continue;
			}
			Candidate coverage_sample = load_coverage_eye(sample_pixel, p_size);
			if (coverage_sample.valid && coverage_sample.object_id == representative.object_id && dot(coverage_sample.base_normal, representative.base_normal) >= 0.8 &&
					abs(dot(captured_surface_position(coverage_sample) - representative_origin, representative.base_normal)) <= plane_tolerance &&
					abs(dot(captured_surface_position(coverage_sample) - representative_origin, coverage_sample.base_normal)) <= plane_tolerance) {
				same_count += 1.0;
				same_sum += coverage_sample.color.rgb;
			}
		}
	}
	bool full_hit = true;
	bool any_hit = true;
	vec3 appearance = representative.color.rgb;
	if (appearance_params.mode != 0u && (p_debug == 0u || p_debug == 11u)) {
		appearance = surface_appearance(representative, representative, SOURCE_EYE, representative_pixel, p_size, full_hit, any_hit);
	}
	vec3 color = (raw_sum - same_sum + same_count * appearance) / covered_count;
	if (p_debug == 7u) {
		color = role_color(SOURCE_EYE);
	} else if (p_debug == 11u) {
		color = full_hit ? vec3(0.05, 1.0, 0.1) : (any_hit ? vec3(1.0, 0.8, 0.05) : vec3(1.0, 0.1, 0.6));
	}
	frag_color = vec4(color, covered_count / sample_count);
	// A single coarse depth cannot encode fractional layers. The opt-in path
	// uses conservative nearest Eye depth; partial transparent intersections
	// and mixed Forward+ depth require a separate multisample contract.
	gl_FragDepth = nearest_depth;
}

void main() {
	ivec2 pixel = ivec2(gl_FragCoord.xy);
	ivec2 size = textureSize(eye_color, 0);
	if (any(lessThan(pixel, ivec2(0))) || any(greaterThanEqual(pixel, size))) {
		discard;
	}
	// One fixed display cell uses one ray for every role, visibility, color and
	// depth. Unlike appearance-only quantization this also coarsens silhouettes.
	// Normal Forward+/transparent surfaces remain outside this opt-in experiment.
	int display_cell = int(clamp(appearance_params.screen_grid_size, 1u, 8u));
	if ((appearance_params.anchor_flags & 64u) != 0u && uint(clamp(round(draw_state.reprojection_control.w), 0.0, 3.0)) == 0u) {
		resolve_screen_coverage((pixel / display_cell) * display_cell, display_cell, size, uint(clamp(round(draw_state.debug_params.x), 0.0, 15.0)));
		return;
	}
	pixel = min((pixel / display_cell) * display_cell + ivec2(display_cell / 2), size - ivec2(1));

	Candidate eye = load_candidate(eye_color, eye_depth, eye_meta, pixel);
	Candidate current = load_candidate(current_color, current_depth, current_meta, pixel);
	Candidate previous = load_candidate(previous_color, previous_depth, previous_meta, pixel);
	Candidate selected = eye;
	selected.color = vec4(0.0);
	selected.depth = 0.0;
	selected.meta = 0u;
	selected.valid = false;
	uint selected_role = SOURCE_INVALID;
	uint source_mode = uint(clamp(round(draw_state.reprojection_control.w), 0.0, 3.0));

	if (source_mode == 1u) {
		selected = eye;
		selected_role = eye.valid ? SOURCE_EYE : SOURCE_INVALID;
	} else if (source_mode == 2u) {
		selected = current;
		selected_role = current.valid ? SOURCE_CURRENT : SOURCE_INVALID;
	} else if (source_mode == 3u) {
		selected = previous;
		selected_role = previous.valid ? SOURCE_PREVIOUS : SOURCE_INVALID;
	} else {
		current.valid = visible_against_eye(current, eye, pixel, size);
		previous.valid = visible_against_eye(previous, eye, pixel, size);
		bool transition_active = draw_state.transition_params.w > 0.5 && draw_state.probe_masks.z != 0u;
		if (transition_active) {
			float threshold = draw_state.probe_masks.w == 0u ?
					// Spread ownership over display cells; using physical pixels
					// would collapse every P=4 cell to the same Bayer threshold.
					screen_bayer4_threshold(pixel / display_cell) :
					meta_hash_threshold(current.valid ? current.meta : previous.meta);
			bool prefer_current = threshold < clamp(draw_state.transition_params.x, 0.0, 1.0);
			if (prefer_current && current.valid) {
				selected = current;
				selected_role = SOURCE_CURRENT;
			} else if (!prefer_current && previous.valid) {
				selected = previous;
				selected_role = SOURCE_PREVIOUS;
			} else if (current.valid) {
				selected = current;
				selected_role = SOURCE_CURRENT;
			} else if (previous.valid) {
				selected = previous;
				selected_role = SOURCE_PREVIOUS;
			}
		} else if (current.valid) {
			selected = current;
			selected_role = SOURCE_CURRENT;
		}

		if (selected_role == SOURCE_INVALID && eye.valid) {
			selected = eye;
			selected_role = SOURCE_EYE;
		}
	}

	if (selected_role == SOURCE_INVALID || !selected.valid) {
		discard;
	}

	frag_color = selected.color;
	uint debug_view = uint(clamp(round(draw_state.debug_params.x), 0.0, 15.0));
	if (debug_view == 7u) {
		frag_color = vec4(role_color(selected_role), 1.0);
	}
	if (appearance_params.mode != 0u && (debug_view == 0u || debug_view == 11u)) {
		bool full_hit;
		bool any_hit;
		vec3 appearance;
		bool blend_sources = source_mode == 0u && draw_state.transition_params.w > 0.5 &&
				draw_state.probe_masks.z != 0u && current.valid && previous.valid;
		if (source_mode == 0u && (appearance_params.anchor_flags & 32u) != 0u && eye.valid) {
			// A single live Eye capture supplies world-cell colour and all misses.
			// Probe ownership can change without also changing the material sample
			// camera. Eye still refreshes on movement and material/geometry edits.
			appearance = surface_appearance(eye, eye, SOURCE_EYE, pixel, size, full_hit, any_hit);
		} else if (blend_sources) {
			// Both candidates have passed the same Eye visibility guard. Blend only
			// their surface colors, avoiding a fine Bayer mesh across coarse cells.
			// Geometry ownership/depth remains exactly the mode-0 result.
			bool current_full;
			bool current_any;
			bool previous_full;
			bool previous_any;
			vec3 current_appearance = surface_appearance(current, eye, SOURCE_CURRENT, pixel, size, current_full, current_any);
			vec3 previous_appearance = surface_appearance(previous, eye, SOURCE_PREVIOUS, pixel, size, previous_full, previous_any);
			float fade = clamp(draw_state.transition_params.x, 0.0, 1.0);
			appearance = mix(previous_appearance, current_appearance, fade);
			full_hit = (fade >= 1.0 || previous_full) && (fade <= 0.0 || current_full);
			any_hit = (fade < 1.0 && previous_any) || (fade > 0.0 && current_any);
		} else {
			appearance = surface_appearance(selected, eye, selected_role, pixel, size, full_hit, any_hit);
		}
		// Green: every contributing level hit. Yellow: partial baseline fallback.
		// Magenta: no contributing square. Zero-weight levels never count.
		frag_color.rgb = debug_view == 11u ? (full_hit ? vec3(0.05, 1.0, 0.1) : (any_hit ? vec3(1.0, 0.8, 0.05) : vec3(1.0, 0.1, 0.6))) : appearance;
	}
	gl_FragDepth = selected.depth;
}
