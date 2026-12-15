/*
	Bliss (BSPT edition) v1.9 - Voxy LOD opaque patch
	-------------------------------------------------
	Ported from the pack's own Distant Horizons LOD program
	(dimensions/DH_solid.fsh + DH_solid.vsh), preserving its exact G-buffer
	contract: RENDERTARGETS 1,7,8 (albedo+normals+materials / mask / emissive+SSS).

	Voxy constraints honored here:
	  - entry point is voxy_emitFragment(VoxyFragmentParameters)
	  - no discard, no dFdx/dFdy/fwidth (undefined behavior in Voxy)
	  - no uniform declarations (Voxy injects them from voxy.json)
	  - outputs are layout(location=N), N = index into opaqueDrawBuffers
	  - sampledColour is NOT pre-tinted; multiply by parameters.tinting
	  - quads.frag already flipped `face` for backfacing quads

Known deltas vs the DH program (documented in VOXY-README.txt):
  - DH_OVERDRAW_PREVENTION omitted (it relies on discard)
  - leaf/snow SSS uses Iris block ids (block.properties: 56 = leaves,
    81 = snow material) instead of DH material ids
  - AEROCHROME_MODE leaf/grass tint relied on DH material ids; omitted
*/

#define VOXY_PROGRAM
// Voxy patches compile inside a #version 460 core shader: alias the
// compatibility texture builtins the Bliss codebase was written against
#define texture2D texture
#define texture2DLod textureLod
#define texelFetch2D texelFetch

/* RENDERTARGETS:1,7,8 */

#include "/lib/settings.glsl"
#include "/lib/util.glsl"
#include "/lib/projections.glsl"

layout(location = 0) out vec4 lodColorData;    // -> colortex1 (albedo | normal | lightmap | material)
layout(location = 1) out vec4 lodMaterialData; // -> colortex7 (mask)
layout(location = 2) out vec4 lodEmissData;    // -> colortex8 (emissive / SSS)

const float noiseIntensity = NOISE_INTENSITY;
const int noiseDropoff = NOISE_DROPOFF;

float rand(float co) { return fract(sin(co*(91.3458)) * 47453.5453); }
float rand(vec2 co) { return fract(sin(dot(co.xy ,vec2(12.9898,78.233))) * 43758.5453); }
float rand(vec3 co) { return rand(co.xy + rand(co.z)); }

vec3 quantize(const in vec3 val, const in int stepSize) {
	return floor(val * stepSize) / stepSize;
}

// DH-style dithering noise, ported from dimensions/DH_solid.fsh
vec4 applyNoise(in vec4 fragColor, const in vec3 viewPos, const in float viewDist) {
	float noiseAmplification = noiseIntensity * 0.01;
	float lum = (fragColor.r + fragColor.g + fragColor.b) / 3.0;
	noiseAmplification = (1.0 - pow(lum * 2.0 - 1.0, 2.0)) * noiseAmplification;
	noiseAmplification *= fragColor.a;

	float highestSteps = NOISE_RESOLUTION;
	float lowestSteps = 2.0;
	float transitionLength = 16.0 * 16.0;

	float transitionGradient = clamp((length(viewPos - cameraPosition) - (far+32.0)) / transitionLength,0.0,1.0);
	transitionGradient = sqrt(transitionGradient);

	int dynamicNoiseSteps = int(mix(highestSteps, lowestSteps, transitionGradient));

	float randomValue = rand(quantize(viewPos, dynamicNoiseSteps)) * 2.0 * noiseAmplification - noiseAmplification;

	vec3 newCol = fragColor.rgb + (1.0 - fragColor.rgb) * randomValue;
	newCol = clamp(newCol, 0.0, 1.0);

	if (noiseDropoff != 0) {
		float distF = min(viewDist / noiseDropoff, 1.0);
		newCol = mix(newCol, fragColor.rgb, distF);
	}

	return vec4(newCol,1.0);
}

// decode the Voxy face id (0..5 = down/up/north/south/west/east) into a
// world-space normal; quads.frag already flipped it for backfacing quads
vec3 faceToWorldNormal(uint face) {
	return vec3(
			float((face >> 2u) & 1u),
			float((face >> 1u) == 0u),
			float((face >> 1u) & 1u)
		) * uintBitsToFloat((face << 31u) ^ 0xbf800000u);
}

void voxy_emitFragment(VoxyFragmentParameters parameters) {
	// initialize every output unconditionally (some branches only touch parts)
	vec4 out1 = vec4(0.0);
	vec4 out7 = vec4(0.0);
	vec4 out8 = vec4(0.0);

	// rebuild view-space and player-space position from the LOD fragment depth
	vec2 fragCoordUV = gl_FragCoord.xy * texelSize;
	vec4 lodClip = vec4(fragCoordUV, gl_FragCoord.z, 1.0) * 2.0 - 1.0;
	vec4 lodView4 = vxProjInv * lodClip;
	vec3 viewPos = lodView4.xyz / lodView4.w;
	vec3 playerPos = mat3(vxModelViewInv) * viewPos;

	vec3 normals = faceToWorldNormal(parameters.face); // world space
	// Cross-shaped plants (grass/flowers/saplings/vines/bamboo) use an up-facing
	// normal in vanilla, so skylight lights all their faces evenly. Voxy bakes
	// them as 6-face boxes; the face-decoded side normal leaves their sides dark.
	// Restore the up normal for these blocks to match the non-LOD shader.
	if ((parameters.customId >= 11u && parameters.customId <= 16u) || (parameters.customId >= 54u && parameters.customId <= 55u)) normals = vec3(0.0, 1.0, 0.0);
	vec2 PackLightmaps = parameters.lightMap;

	// PackLightmaps.y *= 1.05;
	PackLightmaps = min(max(PackLightmaps,0.0)*1.05,1.0);

	vec4 data1 = clamp( encode(normals, PackLightmaps), 0.0, 1.0);

	// alpha is the material mask; 0.65 marks LOD terrain, same as DH_solid.vsh
	float MATERIALS = 0.65;

	#ifdef DH_NOISE_TEXTURE
		vec4 Albedo = applyNoise(parameters.sampledColour * parameters.tinting, playerPos+cameraPosition, length(playerPos));
	#else
		vec4 Albedo = vec4((parameters.sampledColour * parameters.tinting).rgb, 1.0);
	#endif

	#ifdef WhiteWorld
		Albedo.rgb = vec3(0.5);
	#endif

	// emissive: DH's material id is unavailable for Voxy LODs, keep the
	// lightmap heuristic from DH_solid.vsh (dhMaterialId == DH_BLOCK_ILLUMINATED
	// || gl_MultiTexCoord1.x >= 0.95)
	#if EMISSIVE_TYPE == 0
		out8.a = 0.0;
	#else
		out8.a = parameters.lightMap.x >= 0.95 ? 0.5 : 0.0;
	#endif

	// SSS for leaves/snow: under VOXY the DH_SUBSURFACE_SCATTERING gate is
	// driven by Voxy Settings -> Sub-Surface Scattering (settings.glsl remap).
	// Iris block ids from block.properties: 56 = leaves, 81 = snow material.
	// Amounts match DH_solid.vsh (DH_BLOCK_LEAVES = 1.0, DH_BLOCK_SNOW = 0.5)
	// and the payload goes to colortex8.b exactly like DH_solid.fsh.
	#if SSS_TYPE == 0
		out8.b = 0.0;
	#else
		out8.b = 0.0;
		#if defined DH_SUBSURFACE_SCATTERING
			if (parameters.customId == 56u) out8.b = 1.0;
			if (parameters.customId == 81u) out8.b = 0.5;
		#endif
	#endif

	out1 = vec4(encodeVec2(Albedo.x,data1.x),	encodeVec2(Albedo.y,data1.y),	encodeVec2(Albedo.z,data1.z),	encodeVec2(data1.w, MATERIALS));

	lodColorData = out1;
	lodMaterialData = out7;
	lodEmissData = out8;
}
