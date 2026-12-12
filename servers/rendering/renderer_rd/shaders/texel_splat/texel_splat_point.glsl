#[vertex]

#version 450

#VERSION_DEFINES

layout(set = 0, binding = 0) uniform sampler2DArray probe_albedo;
layout(set = 0, binding = 1) uniform sampler2DArray probe_normal;
layout(set = 0, binding = 2) uniform sampler2DArray probe_radial;
layout(set = 0, binding = 3) uniform usampler2DArray probe_object_id;

layout(set = 0, binding = 4, std430) restrict readonly buffer VisibleRefs {
	uint data[];
}
visible_refs;

layout(set = 0, binding = 5, std430) restrict readonly buffer SplatFlags {
	uint data[];
}
splat_flags;

layout(set = 0, binding = 6, std430) restrict readonly buffer DrawState {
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

layout(set = 0, binding = 7, std430) restrict buffer PointCounters {
	uint visible_count;
	uint classified_count;
	uint edge_count;
	uint cross_face_sample_count;
	uint cross_face_resolved_count;
	uint cross_face_empty_suppressed_count;
	uint cross_face_edge_count;
	uint cross_object_continuity_count;
	uint invalid_base_surface_normal_count;
	uint pre_raster_splat_count;
}
point_counters;

layout(push_constant, std430) uniform PointParams {
	uint target_probe_index;
	uint source_role;
	uint art_cell_size;
	uint max_footprint_pixels;
}
point_params;

layout(location = 0) flat out vec4 point_color;
layout(location = 1) flat out vec4 support_plane_0;
layout(location = 2) flat out vec4 support_plane_1;
layout(location = 3) flat out vec4 support_plane_2;
layout(location = 4) flat out vec4 support_plane_3;
layout(location = 5) flat out uint point_valid;
layout(location = 6) flat out uvec2 point_meta;
layout(location = 7) flat out uint edge_only;
layout(location = 8) flat out uint point_debug_view;

const uint FLAG_VISIBLE = 1u;
const uint FLAG_DEBUG_EDGE = 2u;
const uint META_VALID = 1u;
const uint SOURCE_EYE = 0u;
const uint SOURCE_CURRENT = 1u;
const uint SOURCE_PREVIOUS = 2u;

const vec2 QUAD[6] = vec2[](
	vec2(0.0, 0.0),
	vec2(1.0, 0.0),
	vec2(0.0, 1.0),
	vec2(0.0, 1.0),
	vec2(1.0, 0.0),
	vec2(1.0, 1.0)
);

const ivec2 NEIGHBOR_OFFSETS[4] = ivec2[](
	ivec2(-1, 0),
	ivec2(1, 0),
	ivec2(0, -1),
	ivec2(0, 1)
);

vec3 octahedral_decode(vec2 p_encoded) {
	vec2 encoded = p_encoded * 2.0 - 1.0;
	vec3 normal = vec3(encoded, 1.0 - abs(encoded.x) - abs(encoded.y));
	if (normal.z < 0.0) {
		vec2 sign_not_zero = vec2(normal.x >= 0.0 ? 1.0 : -1.0, normal.y >= 0.0 ? 1.0 : -1.0);
		normal.xy = (vec2(1.0) - abs(normal.yx)) * sign_not_zero;
	}
	return normalize(normal);
}

uint hash_u32(uint p_value) {
	p_value ^= p_value >> 16u;
	p_value *= 0x7feb352du;
	p_value ^= p_value >> 15u;
	p_value *= 0x846ca68bu;
	p_value ^= p_value >> 16u;
	return p_value;
}

vec3 hash_color(uint p_value) {
	p_value = hash_u32(p_value);
	return vec3(
			float(p_value & 255u),
			float((p_value >> 8u) & 255u),
			float((p_value >> 16u) & 255u)) / 255.0;
}

uint world_hash(vec3 p_world_position) {
	ivec3 cell = ivec3(floor(p_world_position * 128.0));
	uvec3 bits = uvec3(cell);
	return hash_u32(bits.x * 0x8da6b343u ^ bits.y * 0xd8163841u ^ bits.z * 0xcb1ab31fu);
}

vec4 probe_world_position(uint p_layer, vec2 p_uv, float p_radial_depth) {
	vec2 face_xy = p_uv * 2.0 - 1.0;
	vec3 raw_direction = vec3(face_xy.x, face_xy.y, -1.0);
	float max_component = max(abs(raw_direction.x), max(abs(raw_direction.y), abs(raw_direction.z)));
	vec3 probe_view_position = raw_direction * (p_radial_depth / max(max_component, 0.00001));
	return draw_state.probe_transforms[p_layer] * vec4(probe_view_position, 1.0);
}

vec3 face_normal(uint p_face) {
	if (p_face == 0u) {
		return vec3(1.0, 0.0, 0.0);
	} else if (p_face == 1u) {
		return vec3(-1.0, 0.0, 0.0);
	} else if (p_face == 2u) {
		return vec3(0.0, 1.0, 0.0);
	} else if (p_face == 3u) {
		return vec3(0.0, -1.0, 0.0);
	} else if (p_face == 4u) {
		return vec3(0.0, 0.0, 1.0);
	}
	return vec3(0.0, 0.0, -1.0);
}

vec3 face_up(uint p_face) {
	if (p_face == 2u) {
		return vec3(0.0, 0.0, 1.0);
	} else if (p_face == 3u) {
		return vec3(0.0, 0.0, -1.0);
	}
	return vec3(0.0, -1.0, 0.0);
}

vec3 face_right(uint p_face) {
	vec3 normal = face_normal(p_face);
	vec3 up = face_up(p_face);
	return normalize(cross(up, -normal));
}

vec3 face_direction(uint p_face, vec2 p_face_xy) {
	vec3 normal = face_normal(p_face);
	vec3 up = face_up(p_face);
	vec3 right = face_right(p_face);
	return normalize(normal + right * p_face_xy.x + up * p_face_xy.y);
}

uint direction_face(vec3 p_direction) {
	vec3 absolute_direction = abs(p_direction);
	if (absolute_direction.x >= absolute_direction.y && absolute_direction.x >= absolute_direction.z) {
		return p_direction.x >= 0.0 ? 0u : 1u;
	} else if (absolute_direction.y >= absolute_direction.x && absolute_direction.y >= absolute_direction.z) {
		return p_direction.y >= 0.0 ? 2u : 3u;
	}
	return p_direction.z >= 0.0 ? 4u : 5u;
}

vec2 direction_face_xy(vec3 p_direction, uint p_face) {
	vec3 normal = face_normal(p_face);
	vec3 up = face_up(p_face);
	vec3 right = face_right(p_face);
	float denominator = max(dot(p_direction, normal), 0.00001);
	return vec2(dot(p_direction, right) / denominator, dot(p_direction, up) / denominator);
}

ivec3 resolve_neighbor_coord(ivec3 p_coord, ivec2 p_offset, uint p_probe_size) {
	ivec2 neighbor_xy = p_coord.xy + p_offset;
	if (neighbor_xy.x >= 0 && neighbor_xy.y >= 0 && neighbor_xy.x < int(p_probe_size) && neighbor_xy.y < int(p_probe_size)) {
		return ivec3(neighbor_xy, p_coord.z);
	}

	uint probe_index = uint(p_coord.z) / 6u;
	uint current_face = uint(p_coord.z) % 6u;
	vec2 uv = (vec2(neighbor_xy) + vec2(0.5)) / float(p_probe_size);
	vec3 direction = face_direction(current_face, uv * 2.0 - 1.0);
	uint neighbor_face = direction_face(direction);
	vec2 neighbor_uv = direction_face_xy(direction, neighbor_face) * 0.5 + 0.5;
	ivec2 resolved_xy = ivec2(clamp(floor(neighbor_uv * float(p_probe_size)), vec2(0.0), vec2(float(p_probe_size - 1u))));
	return ivec3(resolved_xy, int(probe_index * 6u + neighbor_face));
}

bool selected_debug_layer(uint p_layer, uint p_probe_index, uint p_current_probe_index, uint p_previous_probe_index) {
	int selected_layer = int(round(draw_state.debug_params.y));
	if (selected_layer >= 0) {
		return uint(selected_layer) == p_layer;
	}
	if (selected_layer == -2) {
		return p_probe_index == 0u;
	}
	if (selected_layer == -3) {
		return p_probe_index == p_current_probe_index;
	}
	if (selected_layer == -4) {
		return p_probe_index == p_previous_probe_index;
	}
	return true;
}

bool project_world(vec4 p_world_position, vec2 p_viewport_size, out vec4 r_clip, out vec2 r_screen, out float r_depth) {
	r_clip = draw_state.view_projection * p_world_position;
	if (any(isnan(r_clip)) || any(isinf(r_clip)) || r_clip.w <= 0.000001) {
		return false;
	}
	vec3 ndc = r_clip.xyz / r_clip.w;
	if (ndc.z < 0.0 || ndc.z > 1.0 || any(isnan(ndc)) || any(isinf(ndc))) {
		return false;
	}
	r_screen = (ndc.xy * 0.5 + 0.5) * p_viewport_size;
	r_depth = ndc.z;
	return true;
}

bool continuous_neighbor(
		ivec3 p_center_coord,
		ivec2 p_offset,
		uint p_probe_size,
		uint p_role_face_mask,
		uint p_object_id,
		float p_radial_depth,
		vec3 p_base_normal,
		vec3 p_world_center,
		vec2 p_viewport_size,
		out vec2 r_screen,
		out float r_depth,
		out uint r_neighbor_ref) {
	ivec3 neighbor_coord = resolve_neighbor_coord(p_center_coord, p_offset, p_probe_size);
	uint neighbor_layer = uint(neighbor_coord.z);
	uint neighbor_face = neighbor_layer % 6u;
	if ((p_role_face_mask & (1u << neighbor_face)) == 0u) {
		return false;
	}

	uint neighbor_ref = neighbor_layer * p_probe_size * p_probe_size + uint(neighbor_coord.y) * p_probe_size + uint(neighbor_coord.x);
	r_neighbor_ref = neighbor_ref;
	if ((splat_flags.data[neighbor_ref] & FLAG_VISIBLE) == 0u) {
		return false;
	}

	vec4 neighbor_albedo = texelFetch(probe_albedo, neighbor_coord, 0);
	float neighbor_radial = texelFetch(probe_radial, neighbor_coord, 0).r;
	uint neighbor_object_id = texelFetch(probe_object_id, neighbor_coord, 0).r;
	if (neighbor_albedo.a <= 0.0 || neighbor_radial <= 0.0 || neighbor_object_id != p_object_id) {
		return false;
	}

	vec4 neighbor_encoded_normals = texelFetch(probe_normal, neighbor_coord, 0);
	vec3 neighbor_base_normal = octahedral_decode(neighbor_encoded_normals.ba);
	if (dot(p_base_normal, neighbor_base_normal) < 0.55) {
		return false;
	}

	vec2 neighbor_uv = (vec2(neighbor_coord.xy) + vec2(0.5)) / float(p_probe_size);
	vec4 neighbor_world = probe_world_position(neighbor_layer, neighbor_uv, neighbor_radial);
	vec3 world_delta = neighbor_world.xyz - p_world_center;
	float world_distance = length(world_delta);
	float distance_limit = max(0.02, max(p_radial_depth, neighbor_radial) * (12.0 / float(p_probe_size)));
	if (isnan(world_distance) || isinf(world_distance) || world_distance > distance_limit) {
		return false;
	}
	if (abs(dot(world_delta, p_base_normal)) > max(0.02, world_distance * 0.75)) {
		return false;
	}

	vec4 neighbor_clip;
	return project_world(neighbor_world, p_viewport_size, neighbor_clip, r_screen, r_depth);
}

bool valid_appearance_representative(
		ivec3 p_center_coord,
		ivec3 p_candidate_coord,
		uint p_probe_size,
		uint p_object_id,
		float p_radial_depth,
		vec3 p_base_normal,
		vec3 p_world_center,
		uint p_level) {
	vec4 candidate_albedo = texelFetch(probe_albedo, p_candidate_coord, 0);
	float candidate_radial = texelFetch(probe_radial, p_candidate_coord, 0).r;
	uint candidate_object_id = texelFetch(probe_object_id, p_candidate_coord, 0).r;
	if (candidate_albedo.a <= 0.0 || candidate_radial <= 0.0 || candidate_object_id != p_object_id) {
		return false;
	}

	vec4 candidate_encoded_normals = texelFetch(probe_normal, p_candidate_coord, 0);
	vec3 candidate_base_normal = octahedral_decode(candidate_encoded_normals.ba);
	if (dot(p_base_normal, candidate_base_normal) < 0.65) {
		return false;
	}

	vec2 candidate_uv = (vec2(p_candidate_coord.xy) + vec2(0.5)) / float(p_probe_size);
	vec4 candidate_world = probe_world_position(uint(p_candidate_coord.z), candidate_uv, candidate_radial);
	float world_distance = length(candidate_world.xyz - p_world_center);
	float distance_limit = max(0.04, max(p_radial_depth, candidate_radial) * (float(p_level) * 8.0 / float(p_probe_size)));
	return !isnan(world_distance) && !isinf(world_distance) && world_distance <= distance_limit;
}

ivec3 appearance_coord(
		ivec3 p_center_coord,
		uint p_probe_size,
		uint p_object_id,
		float p_radial_depth,
		vec3 p_base_normal,
		vec3 p_world_center) {
	uint level = clamp(point_params.art_cell_size, 1u, 16u);
	while (level > 1u) {
		ivec2 cell_origin = (p_center_coord.xy / int(level)) * int(level);
		ivec2 representative_xy = cell_origin + ivec2(int(level / 2u));
		representative_xy = clamp(representative_xy, ivec2(0), ivec2(int(p_probe_size) - 1));
		ivec3 candidate_coord = ivec3(representative_xy, p_center_coord.z);
		if (valid_appearance_representative(p_center_coord, candidate_coord, p_probe_size, p_object_id, p_radial_depth, p_base_normal, p_world_center, level)) {
			return candidate_coord;
		}
		level >>= 1u;
	}
	return p_center_coord;
}

vec3 debug_or_lit_color(uint p_debug_view, vec4 p_albedo, vec4 p_encoded_normals, uint p_object_id, uint p_layer, uint p_texel_ref, uint p_flags, vec2 p_uv, vec3 p_world_center, uint p_source_role) {
	vec3 shading_normal = octahedral_decode(p_encoded_normals.rg);
	vec3 base_surface_normal = octahedral_decode(p_encoded_normals.ba);

	if (p_debug_view == 1u) {
		return vec3(1.0, 0.35, 0.05);
	} else if (p_debug_view == 2u) {
		float camera_distance = length(p_world_center - draw_state.camera_position.xyz);
		float luma = clamp(log2(1.0 + camera_distance) / log2(1.0 + max(draw_state.params.w, 0.001)), 0.0, 1.0);
		return vec3(luma);
	} else if (p_debug_view == 3u) {
		return shading_normal * 0.5 + 0.5;
	} else if (p_debug_view == 4u) {
		return hash_color(p_object_id);
	} else if (p_debug_view == 5u) {
		return hash_color(p_layer + 1u);
	} else if (p_debug_view == 6u) {
		return vec3(0.0, 0.75, 1.0);
	} else if (p_debug_view == 7u) {
		return p_source_role == SOURCE_CURRENT ? vec3(1.0, 0.12, 0.72) : (p_source_role == SOURCE_PREVIOUS ? vec3(1.0, 0.88, 0.05) : vec3(0.0, 0.82, 1.0));
	} else if (p_debug_view == 8u) {
		return base_surface_normal * 0.5 + 0.5;
	} else if (p_debug_view == 9u || p_debug_view == 11u) {
		return vec3(1.0, 0.0, 1.0);
	} else if (p_debug_view == 10u) {
		return hash_color(p_texel_ref + 1u);
	} else if (p_debug_view == 12u) {
		return vec3(0.0, 1.0, 0.08);
	} else if (p_debug_view == 13u) {
		return vec3(p_uv, float(p_layer % 6u) / 5.0);
	} else if (p_debug_view == 14u) {
		return p_source_role == SOURCE_EYE ? vec3(0.0, 0.82, 1.0) : (p_source_role == SOURCE_PREVIOUS ? vec3(1.0, 0.88, 0.05) : vec3(0.1, 1.0, 0.2));
	} else if (p_debug_view == 15u) {
		return abs(p_albedo.a - 128.0 / 255.0) < 0.001 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 1.0, 0.0);
	}

	vec3 color = p_albedo.rgb;
	if (draw_state.directional_light_direction.w > 0.5) {
		vec3 light_direction = normalize(draw_state.directional_light_direction.xyz);
		float diffuse = max(dot(shading_normal, light_direction), 0.0);
		vec3 lighting = vec3(draw_state.directional_light_color.a) + draw_state.directional_light_color.rgb * diffuse;
		color = clamp(color * lighting, vec3(0.0), vec3(1.0));
	}
	return color;
}

vec4 support_plane(vec2 p_center, vec2 p_support_point, vec2 p_fallback_direction, float p_margin) {
	vec2 delta = p_support_point - p_center;
	if (dot(delta, delta) < 0.0001) {
		delta = p_fallback_direction;
	}
	vec2 normal = normalize(delta);
	return vec4(normal, dot(p_support_point, normal) + p_margin, 0.0);
}

void reject_point() {
	gl_Position = vec4(-2.0, -2.0, 0.0, 1.0);
	point_color = vec4(0.0);
	support_plane_0 = vec4(0.0);
	support_plane_1 = vec4(0.0);
	support_plane_2 = vec4(0.0);
	support_plane_3 = vec4(0.0);
	point_valid = 0u;
	point_meta = uvec2(0u);
	edge_only = 0u;
	point_debug_view = 0u;
}

void main() {
	uint probe_size = uint(draw_state.params.x);
	uint texel_ref = visible_refs.data[gl_InstanceIndex];
	uint layer = texel_ref / (probe_size * probe_size);
	uint layer_texel = texel_ref - layer * probe_size * probe_size;
	uint y = layer_texel / probe_size;
	uint x = layer_texel - y * probe_size;
	uint probe_index = layer / 6u;
	uint face = layer % 6u;
	uint current_probe_index = uint(round(draw_state.transition_params.y));
	uint previous_probe_index = uint(round(draw_state.transition_params.z));
	uint role_face_mask = point_params.source_role == SOURCE_EYE ? draw_state.probe_masks.x : (point_params.source_role == SOURCE_CURRENT ? draw_state.probe_masks.y : draw_state.probe_masks.z);
	uint flags = splat_flags.data[texel_ref];

	if (probe_index != point_params.target_probe_index ||
			(role_face_mask & (1u << face)) == 0u ||
			(flags & FLAG_VISIBLE) == 0u ||
			!selected_debug_layer(layer, probe_index, current_probe_index, previous_probe_index)) {
		reject_point();
		return;
	}

	ivec3 probe_coord = ivec3(int(x), int(y), int(layer));
	vec4 geometry_albedo = texelFetch(probe_albedo, probe_coord, 0);
	vec4 geometry_encoded_normals = texelFetch(probe_normal, probe_coord, 0);
	float radial_depth = texelFetch(probe_radial, probe_coord, 0).r;
	uint object_id = texelFetch(probe_object_id, probe_coord, 0).r;
	vec2 uv = (vec2(x, y) + vec2(0.5)) / float(probe_size);
	vec4 world_center = probe_world_position(layer, uv, radial_depth);
	vec2 viewport_size = max(draw_state.params.yz, vec2(1.0));

	vec4 clip_center;
	vec2 screen_center;
	float center_depth;
	if (radial_depth <= 0.0 || geometry_albedo.a <= 0.0 || object_id == 0u ||
			any(isnan(world_center)) || any(isinf(world_center)) ||
			!project_world(world_center, viewport_size, clip_center, screen_center, center_depth)) {
		reject_point();
		return;
	}

	vec3 base_normal = octahedral_decode(geometry_encoded_normals.ba);
	vec2 support_points[4];
	vec2 neighbor_screens[4];
	float neighbor_depths[4];
	uint neighbor_refs[4];
	bool neighbor_valid[4];
	vec4 support_planes[4];
	vec2 bbox_min = screen_center;
	vec2 bbox_max = screen_center;
	float min_depth = center_depth;
	float max_depth = center_depth;

	for (uint i = 0u; i < 4u; i++) {
		vec2 neighbor_screen = vec2(0.0);
		float neighbor_depth = center_depth;
		bool continuous = continuous_neighbor(
				probe_coord,
				NEIGHBOR_OFFSETS[i],
				probe_size,
				role_face_mask,
				object_id,
				radial_depth,
				base_normal,
				world_center.xyz,
				viewport_size,
				neighbor_screen,
				neighbor_depth,
				neighbor_refs[i]);
		neighbor_valid[i] = continuous;
		neighbor_screens[i] = neighbor_screen;
		neighbor_depths[i] = neighbor_depth;

		vec2 fallback_direction = vec2(NEIGHBOR_OFFSETS[i]);
		if (continuous) {
			support_points[i] = (screen_center + neighbor_screen) * 0.5;
			float ownership_margin = texel_ref < neighbor_refs[i] ? 0.25 : -0.25;
			support_planes[i] = support_plane(screen_center, support_points[i], fallback_direction, ownership_margin);
			min_depth = min(min_depth, neighbor_depth);
			max_depth = max(max_depth, neighbor_depth);
		} else {
			vec2 edge_uv = uv + vec2(NEIGHBOR_OFFSETS[i]) * (0.5 / float(probe_size));
			vec4 edge_world = probe_world_position(layer, edge_uv, radial_depth);
			vec4 edge_clip;
			float edge_depth;
			if (!project_world(edge_world, viewport_size, edge_clip, support_points[i], edge_depth)) {
				support_points[i] = screen_center + fallback_direction * 0.5;
			}
			support_planes[i] = support_plane(screen_center, support_points[i], fallback_direction, 0.15);
		}
		bbox_min = min(bbox_min, support_points[i]);
		bbox_max = max(bbox_max, support_points[i]);
	}

	for (uint corner = 0u; corner < 4u; corner++) {
		vec2 corner_sign = vec2((corner & 1u) != 0u ? 0.5 : -0.5, (corner & 2u) != 0u ? 0.5 : -0.5);
		vec2 corner_uv = uv + corner_sign / float(probe_size);
		vec4 corner_world = probe_world_position(layer, corner_uv, radial_depth);
		vec4 corner_clip;
		vec2 corner_screen;
		float corner_depth;
		if (project_world(corner_world, viewport_size, corner_clip, corner_screen, corner_depth)) {
			bbox_min = min(bbox_min, corner_screen);
			bbox_max = max(bbox_max, corner_screen);
		}
	}

	bbox_min -= vec2(1.0);
	bbox_max += vec2(1.0);
	float max_footprint = float(clamp(point_params.max_footprint_pixels, 2u, 64u));
	vec2 max_half_extent = vec2(max_footprint * 0.5);
	bbox_min = max(bbox_min, screen_center - max_half_extent);
	bbox_max = min(bbox_max, screen_center + max_half_extent);
	bbox_min = min(bbox_min, screen_center - vec2(0.5));
	bbox_max = max(bbox_max, screen_center + vec2(0.5));

	float a00 = 0.0;
	float a01 = 0.0;
	float a11 = 0.0;
	vec2 atb = vec2(0.0);
	uint gradient_sample_count = 0u;
	for (uint i = 0u; i < 4u; i++) {
		if (!neighbor_valid[i]) {
			continue;
		}
		vec2 delta = neighbor_screens[i] - screen_center;
		float depth_delta = neighbor_depths[i] - center_depth;
		a00 += delta.x * delta.x;
		a01 += delta.x * delta.y;
		a11 += delta.y * delta.y;
		atb += delta * depth_delta;
		gradient_sample_count++;
	}

	vec2 depth_gradient = vec2(0.0);
	float determinant = a00 * a11 - a01 * a01;
	if (gradient_sample_count >= 2u && abs(determinant) > 0.000001) {
		depth_gradient = vec2(
				(a11 * atb.x - a01 * atb.y) / determinant,
				(a00 * atb.y - a01 * atb.x) / determinant);
	} else if (gradient_sample_count > 0u) {
		for (uint i = 0u; i < 4u; i++) {
			if (!neighbor_valid[i]) {
				continue;
			}
			vec2 delta = neighbor_screens[i] - screen_center;
			float denominator = max(dot(delta, delta), 0.0001);
			depth_gradient += delta * ((neighbor_depths[i] - center_depth) / denominator);
		}
		depth_gradient /= float(gradient_sample_count);
	}
	if (any(isnan(depth_gradient)) || any(isinf(depth_gradient))) {
		depth_gradient = vec2(0.0);
	}

	vec2 screen_position = mix(bbox_min, bbox_max, QUAD[gl_VertexIndex]);
	float vertex_depth = center_depth + dot(depth_gradient, screen_position - screen_center);
	vertex_depth = clamp(vertex_depth, max(min_depth - 0.0005, 0.0), min(max_depth + 0.0005, 1.0));
	vec2 ndc = screen_position / viewport_size * 2.0 - 1.0;
	gl_Position = vec4(ndc * clip_center.w, vertex_depth * clip_center.w, clip_center.w);

	ivec3 sample_coord = appearance_coord(probe_coord, probe_size, object_id, radial_depth, base_normal, world_center.xyz);
	vec4 appearance_albedo = texelFetch(probe_albedo, sample_coord, 0);
	vec4 appearance_encoded_normals = texelFetch(probe_normal, sample_coord, 0);
	uint debug_view = uint(clamp(round(draw_state.debug_params.x), 0.0, 15.0));
	point_color = vec4(debug_or_lit_color(debug_view, appearance_albedo, appearance_encoded_normals, object_id, layer, texel_ref, flags, uv, world_center.xyz, point_params.source_role), 1.0);
	support_plane_0 = support_planes[0];
	support_plane_1 = support_planes[1];
	support_plane_2 = support_planes[2];
	support_plane_3 = support_planes[3];
	point_valid = 1u;
	uint world_key = world_hash(world_center.xyz) & 0xffu;
	uint owner_key = hash_u32(texel_ref) & 0x7fffffu;
	// Preserve the lossless geometry ref independently of the appearance sample.
	// The composite uses it to validate the currently visible surface against Eye.
	point_meta = uvec2(META_VALID | (world_key << 1u) | (owner_key << 9u), texel_ref + 1u);
	edge_only = debug_view == 1u && (flags & FLAG_DEBUG_EDGE) == 0u ? 1u : 0u;
	point_debug_view = debug_view;
	if (gl_VertexIndex == 0) {
		atomicAdd(point_counters.pre_raster_splat_count, 1u);
	}
}

#[fragment]

#version 450

#VERSION_DEFINES

layout(location = 0) flat in vec4 point_color;
layout(location = 1) flat in vec4 support_plane_0;
layout(location = 2) flat in vec4 support_plane_1;
layout(location = 3) flat in vec4 support_plane_2;
layout(location = 4) flat in vec4 support_plane_3;
layout(location = 5) flat in uint point_valid;
layout(location = 6) flat in uvec2 point_meta;
layout(location = 7) flat in uint edge_only;
layout(location = 8) flat in uint point_debug_view;

layout(location = 0) out vec4 frag_color;
layout(location = 1) out uvec2 frag_meta;

float support_distance(vec4 p_plane, vec2 p_pixel) {
	return p_plane.z - dot(p_plane.xy, p_pixel);
}

void main() {
	if (point_valid == 0u || edge_only != 0u) {
		discard;
	}

	vec2 pixel = gl_FragCoord.xy;
	float distance_0 = support_distance(support_plane_0, pixel);
	float distance_1 = support_distance(support_plane_1, pixel);
	float distance_2 = support_distance(support_plane_2, pixel);
	float distance_3 = support_distance(support_plane_3, pixel);
	float minimum_distance = min(min(distance_0, distance_1), min(distance_2, distance_3));
	if (minimum_distance < 0.0) {
		discard;
	}

	frag_color = point_color;
	if (point_debug_view == 6u) {
		frag_color = vec4(minimum_distance < 1.0 ? vec3(1.0) : point_color.rgb, 1.0);
	}
	frag_meta = point_meta;
	uint depth_bits = floatBitsToUint(clamp(gl_FragCoord.z, 0.0, 1.0));
	depth_bits = (depth_bits & ~0x1fu) | ((point_meta.x >> 9u) & 0x1fu);
	gl_FragDepth = min(uintBitsToFloat(depth_bits), 1.0);
}
