/*
	Bliss (BSPT edition) v1.9 - Voxy LOD translucent patch
	------------------------------------------------------
	Ported from the pack's own Distant Horizons water/translucent program
	(dimensions/DH_translucent.fsh + DH_translucent.vsh), but writing the FULL
	near-terrain translucent G-buffer contract of dimensions/all_translucent.fsh
	using the same architecture as the Eclipse reference pack:

	  - the forward-rendered water/translucent color (the colortex2 payload:
	    rgb stored as color/10, alpha = fresnel blend factor) goes to the clean
	    Voxy-only buffer CORTEX16 (translucentDrawBuffers [16,7,11,14])
	  - deferred1 then transplants colortex16 back into colortex2 at LOD pixels
	    (depthtex0 >= 1.0), restoring the exact near-water contract before the
	    composite stages (composite3 blendForwardRendering) consume it.
	    This is required because the Voxy translucent patch runs BEFORE every
	    Iris stage: writing colortex2 directly conflicts with the deferred
	    pipeline and produced flat-white LOD water.
	  - colortex7  albedo + material mask (1.0 water / 0.7 other translucent)
	  - colortex11 tangent-space wave normal + glass tint (for composite3 refraction)
	  - colortex14 lightmap (for composite1 deferred specular)

SSR on LOD water (Voxy Settings -> Screen-Space Reflections, mapped to
DH_SCREENSPACE_REFLECTIONS under VOXY): ray marches against depthtex1
(vanilla OPAQUE depth, same source the near pipeline stores in colortex4.a)
and vxDepthTexOpaque (LOD opaque depth), then reprojects the hit into the
previous frame's colortex5 TAA history using the gbuffer matrices finished
with vxProjPrev. Vanilla opaque hits are converted back into Voxy clip depth
so the reprojection stays valid. Disabled under TAA_UPSCALING.

Dimension macros are defined per patch file: Voxy itself only injects VOXY,
so without these the #ifdef OVERWORLD_SHADER lighting/sun-specular block
never compiled and LOD water had no sun glint at all.

Color parity with near water: every reflection term is now ported from
lib/specular.glsl's water path (roughness = 0, f0 = 0.02): the same
shlickFresnelRoughness curve, the same GGX D/F/k2 form, the same
skyCloudsFromTex background, the same SUN_SPECULAR_MULT sun/moon glitter and
the same lightmap.y background mask. No extra tint or procedural sky fallback.

	Voxy constraints honored here:
	  - entry point is voxy_emitFragment(VoxyFragmentParameters)
	  - no discard, no derivatives
	  - no uniform declarations (Voxy injects them from voxy.json)
	  - outputs are layout(location=N), N = index into translucentDrawBuffers

	NOTE: this program shadows the global name `parameters` (scene_controller's
	struct). The Voxy entry argument therefore must stay last in scope: helpers
	below access the scene-controller global through separate functions.
*/

// Voxy only injects the `VOXY` define. Declare the dimension macro here so
// settings.glsl and this patch compile the same light/source branch as the
// matching non-LOD dimension program.
#define OVERWORLD_SHADER

#define VOXY_PROGRAM
// Voxy patches compile inside a #version 460 core shader: alias the
// compatibility texture builtins the Bliss codebase was written against
#define texture2D texture
#define texture2DLod textureLod
#define texelFetch2D texelFetch

/* RENDERTARGETS:16,7,11,14 */

#include "/lib/settings.glsl"
#include "/lib/res_params.glsl"
// NOTE: util.glsl must come before tonemaps.glsl below:
// tonemaps' functions call luma() and GLSL has no forward references
#include "/lib/util.glsl"
#include "/lib/tonemaps.glsl"
#include "/lib/projections.glsl"
#include "/lib/sky_gradient.glsl"
#include "/lib/waterBump.glsl"

#ifdef OVERWORLD_SHADER
	#include "/lib/scene_controller.glsl"
	#define CLOUDSHADOWSONLY
	#include "/lib/volumetricClouds.glsl"
#endif

// ---- LOD SSR (Eclipse scheme), gated by Voxy Settings -> Screen-Space
//      Reflections (remapped to DH_SCREENSPACE_REFLECTIONS under VOXY)
#define FORWARD_SSR_QUALITY 30 // [0 8 16 20 25 30 40 50 60 80 100]

#if FORWARD_SSR_QUALITY > 0 && defined DH_SCREENSPACE_REFLECTIONS && !defined TAA_UPSCALING
	#define LOD_SSR_ACTIVE
#endif

layout(location = 0) out vec4 lodForwardColor; // -> colortex16 (deferred1 transplants it into colortex2)
layout(location = 1) out vec4 lodMaterialData; // -> colortex7
layout(location = 2) out vec4 lodTangentData;  // -> colortex11
layout(location = 3) out vec4 lodLightmapData; // -> colortex14

// Exact port of lib/specular.glsl's GGX for the water case (roughness 0,
// scalar F0, no metal tint). The old DH-variant GGX used a different D
// denominator and therefore produced a different sun glint on LOD water.
vec3 voxyGetParallaxDisplacement(vec3 waterPos, vec3 playerPos, float faceSignY) {
	float largeWaves = texture2D(noisetex, waterPos.xy / 600.0).b;
	float largeWavesCurved = pow(1.0 - pow(1.0 - largeWaves, 2.0), 2.5);

	float waterHeight = getWaterHeightmap(waterPos.xy, largeWaves, largeWavesCurved);
	waterHeight = exp(-7.0 * exp(-7.0 * waterHeight)) * 0.25;

	vec3 viewVec = normalize(vec3(playerPos.x, playerPos.z, playerPos.y * faceSignY));
	vec3 parallaxPos = waterPos;
	if (abs(viewVec.z) > 1e-4) {
		parallaxPos.xy += (viewVec.xy / -viewVec.z) * waterHeight;
	}
	return parallaxPos;
}

vec3 waterGGX(vec3 n, vec3 v, vec3 l, float r, vec3 f0) {
	float r2 = max(r * r, 0.0001);

	vec3 h = normalize(l + v);
	float HdotL = clamp(dot(h, l), 0.0, 1.0);
	float NdotH = clamp(dot(n, h), 0.0, 1.0);
	float NdotL = clamp(dot(n, l), 0.0, 1.0);

	float denom = NdotH * (r2 - 1.0) + 1.0;
	denom *= PI * denom;
	float D = r2 / denom;

	vec3 F = f0 + (1.0 - f0) * exp2((-5.55473 * HdotL - 6.98316) * HdotL);
	float k2 = 0.25 * r2;

	return NdotL * D * F / (HdotL * HdotL * (1.0 - k2) + k2);
}

// Exact port of shlickFresnelRoughness() from lib/specular.glsl. The old
// pow(1 + NdotV, 5) approximation reached 1.0 at grazing angles, while the
// near-water pipeline saturates at ~0.954 for roughness 0.
float waterFresnel(float XdotN, float roughness) {
	float shlickFresnel = clamp(1.0 + XdotN, 0.0, 1.0);

	float curves = exp(-4.0 * pow(1.0 - roughness, 2.5));
	float brightness = exp(-3.0 * pow(1.0 - sqrt(roughness), 3.5));

	shlickFresnel = pow(1.0 - pow(1.0 - shlickFresnel, mix(1.0, 1.9, curves)), mix(5.0, 2.6, curves));
	shlickFresnel = mix(0.0, mix(1.0, 0.065, brightness), clamp(shlickFresnel, 0.0, 1.0));

	return shlickFresnel;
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

#ifdef LOD_SSR_ACTIVE
	vec3 lodToClipSpace3(vec3 viewSpacePosition) {
		return projMAD(vxProj, viewSpacePosition) / -viewSpacePosition.z * 0.5 + 0.5;
	}

	vec3 lodToScreenSpace(vec3 p) {
		vec4 iProjDiag = vec4(vxProjInv[0].x, vxProjInv[1].y, vxProjInv[2].zw);
		vec3 feetPlayerPos = p * 2.0 - 1.0;
		vec4 viewPos = iProjDiag * feetPlayerPos.xyzz + vxProjInv[3];
		return viewPos.xyz / viewPos.w;
	}

	float interleaved_gradientNoise_temporal() {
		#ifdef TAA
			return fract(52.9829189*fract(0.06711056*gl_FragCoord.x + 0.00583715*gl_FragCoord.y) + 1.0/1.6180339887 * frameCounter);
		#else
			return fract(52.9829189*fract(0.06711056*gl_FragCoord.x + 0.00583715*gl_FragCoord.y) + 1.0/1.6180339887);
		#endif
	}

	// returns vec3(screenUV, voxyDepth) of the closest hit, or vec3(1.1) on miss.
	//
	// Hit sources, in priority order:
	//   1) depthtex1  - vanilla OPAQUE depth. This is exactly what the near
	//      pipeline stores into colortex4.a in deferred1 and ray-marches in
	//      lib/specular.glsl, so vanilla buildings/trees within render distance
	//      now reflect in LOD water too (the missing continuity in the screenshot).
	//   2) vxDepthTexOpaque - LOD opaque depth for everything beyond render distance.
	//
	// The crossing test stays in VIEW space: project the sampled surface with
	// the matching inverse matrix (gbufferProjectionInverse for vanilla,
	// vxProjInv for LOD) and require it to lie between the previous and current
	// ray sample. Vanilla hits are then projected back with vxProj so the
	// caller's lodToScreenSpace(rtPos) reprojection remains correct.
	vec3 lodRayTrace(vec3 dir, vec3 position, float dither) {
		float quality = float(FORWARD_SSR_QUALITY);
		vec3 clipPosition = lodToClipSpace3(position);

		float rayLength = ((position.z + dir.z * dhVoxyFarPlane*sqrt(3.)) > -dhVoxyNearPlane)
			? (-dhVoxyNearPlane - position.z) / dir.z
			: dhVoxyFarPlane*sqrt(3.);

		vec3 direction = lodToClipSpace3(position + dir * rayLength) - clipPosition;

		vec3 maxLengths = (step(0.0, direction) - clipPosition) / direction;
		float mult = min(min(maxLengths.x, maxLengths.y), maxLengths.z);
		vec3 stepv = direction * mult / quality;

		clipPosition.xy *= RENDER_SCALE;
		stepv.xy *= RENDER_SCALE;

		ivec2 maxDepthCoord = textureSize(depthtex1, 0) - ivec2(1);
		vec3 prevView = position;

		// Near-shore fine steps so rays don't jump over thin shoreline banks on step 0
		float nearOffsets[2] = float[2](0.10 + 0.08 * dither, 0.30 + 0.12 * dither);
		for (int n = 0; n < 2; n++) {
			vec3 nspos = clipPosition + stepv * nearOffsets[n] + vec3(0.5 * texelSize, 0.0);
			if (nspos.x >= 0.0 && nspos.x <= 1.0 && nspos.y >= 0.0 && nspos.y <= 1.0) {
				vec2 nUV = nspos.xy / RENDER_SCALE;
				vec3 nCurView = lodToScreenSpace(vec3(nUV, nspos.z));
				ivec2 nCoord = clamp(ivec2(nspos.xy / texelSize), ivec2(0), maxDepthCoord);
				float nVanilla = texelFetch(depthtex1, nCoord, 0).r;
				float nHit = -1.0;
				vec3 nSurf = vec3(0.0);
				if (nVanilla > 0.0 && nVanilla < 1.0) {
					nSurf = toScreenSpace(vec3(nUV, nVanilla));
					vec4 nClip = vxProj * vec4(nSurf, 1.0);
					nHit = nClip.z / nClip.w * 0.5 + 0.5;
				} else {
					float nLod = texelFetch(vxDepthTexOpaque, nCoord, 0).r;
					if (nLod > 0.0 && nLod < 1.0) {
						nSurf = lodToScreenSpace(vec3(nUV, nLod));
						nHit = nLod;
					}
				}
				if (nHit >= 0.0) {
					float nThick = max(1.0, abs(nCurView.z - prevView.z));
					if (nSurf.z <= nCurView.z + nThick && nSurf.z >= nCurView.z - nThick) {
						return vec3(nUV, nHit);
					}
				}
				prevView = nCurView;
			}
		}

		vec3 spos = clipPosition + stepv * (0.5 + dither) + vec3(0.5 * texelSize, 0.0);
		vec2 screenUV = spos.xy / RENDER_SCALE;

		for (int i = 0; i <= int(quality); i++) {
			if (spos.x < 0.0 || spos.x > 1.0 || spos.y < 0.0 || spos.y > 1.0) return vec3(1.1);

			screenUV = spos.xy / RENDER_SCALE;
			vec3 curView = lodToScreenSpace(vec3(screenUV, spos.z));
			ivec2 depthCoord = clamp(ivec2(spos.xy / texelSize), ivec2(0), maxDepthCoord);

			float vanillaDepth = texelFetch(depthtex1, depthCoord, 0).r;
			float hitDepthVoxy = -1.0;
			vec3 surfView = vec3(0.0);

			if (vanillaDepth > 0.0 && vanillaDepth < 1.0) {
				surfView = toScreenSpace(vec3(screenUV, vanillaDepth));
				vec4 vanillaClip = vxProj * vec4(surfView, 1.0);
				hitDepthVoxy = vanillaClip.z / vanillaClip.w * 0.5 + 0.5;
			} else {
				float lodDepth = texelFetch(vxDepthTexOpaque, depthCoord, 0).r;
				if (lodDepth > 0.0 && lodDepth < 1.0) {
					surfView = lodToScreenSpace(vec3(screenUV, lodDepth));
					hitDepthVoxy = lodDepth;
				}
			}

			if (hitDepthVoxy >= 0.0) {
				float stepDelta = abs(curView.z - prevView.z);
				float thickness = min(stepDelta, max(1.5, -curView.z * 0.06));
				if (surfView.z <= curView.z + thickness && surfView.z >= curView.z - thickness) {
					return vec3(screenUV, hitDepthVoxy);
				}
			}

			prevView = curView;
			spos += stepv;
		}
		return vec3(1.1);
	}
#endif

#if defined OVERWORLD_SHADER
// the Voxy entry argument shadows the scene-controller global `parameters`,
// so the texture read must happen in a helper where the global is visible
void voxyReadSceneControllerParameters() {
	readSceneControllerParameters(colortex4, parameters.smallCumulus, parameters.largeCumulus, parameters.altostratus, parameters.fog);
}
#endif

void voxy_emitFragment(VoxyFragmentParameters parameters) {
	// initialize every output unconditionally so no undefined channel can leak
	// into the LOD translucent G-buffer
	vec4 out16 = vec4(0.0);
	vec4 out7  = vec4(0.0);
	vec4 out11 = vec4(0.0);
	vec4 out14 = vec4(0.0);

	// ---- water detection -------------------------------------------------
	// block.8 in block.properties (water) == Iris mc_Entity.x == customId.
	// Fallback when a mapping is missing (customId == -1): in vanilla
	// translucent terrain only water carries a biome tint; glass/ice keep
	// pure-white tinting. Never subdivide by hue (swamp water is greenish).
	float tinted = float(any(notEqual(parameters.tinting.rgb, vec3(1.0))));
	bool iswater = (parameters.customId == 8u) || (parameters.customId == 0xFFFFFFFFu && tinted > 0.5);
	bool isIce = (parameters.customId == 320u || parameters.customId == 80u);

	float material = 0.7;
	if(iswater) material = 1.0;
	else if(isIce) material = 0.5;

	// ---- position rebuild ------------------------------------------------
	vec2 fragCoordUV = gl_FragCoord.xy * texelSize;
	vec4 lodClip = vec4(fragCoordUV, gl_FragCoord.z, 1.0) * 2.0 - 1.0;
	vec4 lodView4 = vxProjInv * lodClip;
	vec3 viewPos = lodView4.xyz / lodView4.w;
	vec3 playerPos = mat3(vxModelViewInv) * viewPos;

	// ---- normals ----------------------------------------------------------
	vec3 worldSpaceNormals = faceToWorldNormal(parameters.face);

	// tangent-space wave normal for composite3's refraction effect
	vec2 TangentNormal = vec2(0.0);

	// water surface normals aligned with all_translucent.fsh (parallax + rainStrength + normalized world normal)
	if((iswater || isIce) && abs(worldSpaceNormals.y) > 0.1){
		float faceSignY = worldSpaceNormals.y >= 0.0 ? 1.0 : -1.0;
		vec3 worldPos = playerPos + cameraPosition;
		vec3 waterPos = playerPos;
		waterPos.xy = worldPos.xz;
		waterPos = voxyGetParallaxDisplacement(waterPos, playerPos, faceSignY);

		vec3 bump = normalize(getWaveNormal(waterPos, playerPos, false));

		float bumpmult = WATER_WAVE_STRENGTH + 0.5 * rainStrength;

		bump = bump * bumpmult + vec3(0.0f, 0.0f, 1.0f - bumpmult);
		TangentNormal = bump.xy;

		worldSpaceNormals = normalize(vec3(bump.x, bump.z * faceSignY, bump.y));
	}

	// Voxy view space is orientation-compatible with the main camera view space
	vec3 normals = normalize(mat3(vxModelView) * worldSpaceNormals); // view space

	// ---- albedo -----------------------------------------------------------
	vec4 gcolor = parameters.sampledColour * parameters.tinting;

	float UnchangedAlpha = gcolor.a;

	vec3 Albedo = toLinear(gcolor.rgb);

	if(iswater){
		#ifdef Vanilla_like_water
			Albedo *= sqrt(luma(Albedo));
		#else
			Albedo = vec3(0.0);
			gcolor.a = 1.0/255.0;
		#endif
	}

	#ifdef WhiteWorld
		gcolor.rgb = vec3(1.0);
		gcolor.a = 1.0;
	#endif

	// glass tint payload for composite3 (packed into colortex11 downstream)
	vec4 GLASS_TINT_COLORS = vec4(Albedo, UnchangedAlpha);

	out16 = gcolor;

	// ---- lighting ----------------------------------------------------------
	vec3 Indirect_lighting = vec3(0.0);
	vec3 Direct_lighting = vec3(0.0);

	vec3 WsunVec = vec3(0.0, 1.0, 0.0);
	vec3 WsunVec2 = vec3(0.0, 1.0, 0.0);
	vec3 DirectLightColor = vec3(0.0);
	float Shadows = 1.0;

	#ifdef OVERWORLD_SHADER
		voxyReadSceneControllerParameters();

		// Exact near-water day/night switch: sun by day, moon by night.
		// sunElevation is injected through voxy.json so this matches
		// all_translucent.vsh instead of approximating it from worldTime.
		float lightColA = float(sunElevation > 1e-5) * 2.0 - 1.0;

		// light colors live in the last-frame sky atlas (this patch runs before
		// every Iris stage of this frame); sky changes slowly, so this is fine
		vec3 lightCol = texelFetch(colortex4, ivec2(6,37), 0).rgb;

		DirectLightColor = lightCol/2400.0;

		// WsunVec2 = view-space light direction used by GGX with view normals;
		// WsunVec  = world-space copy used by NdotL / cloud shadow lookup.
		vec3 sunView = normalize(sunPosition);
		vec3 moonView = normalize(moonPosition);
		vec3 moonAdjustedView = moonView;
		if (dot(-moonView, sunView) < 0.9999) moonAdjustedView = -moonView;

		WsunVec2 = mix(moonAdjustedView, sunView, clamp(lightColA, 0.0, 1.0));
		WsunVec  = normalize(mat3(gbufferModelViewInverse) * WsunVec2);

		float NdotL = clamp(dot(worldSpaceNormals, WsunVec),0.0,1.0);
		NdotL = clamp((-15 + NdotL*255.0) / 240.0  ,0.0,1.0);

		Shadows = getCloudShadow(playerPos + cameraPosition, WsunVec);

		Direct_lighting = DirectLightColor * NdotL * Shadows;

		vec3 AmbientLightColor = texelFetch(colortex4, ivec2(0,37), 0).rgb / 900.0;

		vec3 indirectNormal = worldSpaceNormals.xyz / dot(abs(worldSpaceNormals.xyz), vec3(1.0));
		float SkylightDir = clamp(indirectNormal.y * 0.7 + 0.3, 0.0, 1.0);

		float skyLight = min(max(parameters.lightMap.y, 0.0) * 1.05, 1.0);
		if(isIce){
			float skylight = mix(0.2 + 2.3*(1.0-skyLight), 2.5, SkylightDir)/2.5;
			AmbientLightColor *= skylight;
			float lightmapCurve = pow(skyLight, 15.0) + pow(skyLight, 2.5) / 3.0;
			Indirect_lighting = AmbientLightColor * lightmapCurve * ambient_brightness + (MIN_LIGHT_AMOUNT * 0.2 * 0.02);
		}else{
			float skylight = mix(0.08, 1.0, SkylightDir);
			AmbientLightColor *= skylight;
			Indirect_lighting = AmbientLightColor;
		}
	#else
		float skyLight = min(max(parameters.lightMap.y, 0.0) * 1.05, 1.0);
		vec3 AmbientLightColor = vec3(0.5);
		Indirect_lighting = AmbientLightColor;
	#endif

	float indoors = min(max(skyLight-0.5,0.0)/0.4,1.0);
	vec3 FinalColor = (Indirect_lighting + Direct_lighting*indoors) * Albedo;

	// ---- specular ----------------------------------------------------------
	{
		vec3 Reflections_Final = vec3(0.0);
		vec4 Reflections = vec4(0.0); // rgb = TAA history color, a = hit flag
		vec3 BackgroundReflection = FinalColor;
		vec3 SunReflection = vec3(0.0);

		float roughness = 0.0;
		float f0 = 0.02;

		vec3 viewDirNorm = normalize(viewPos);
		vec3 reflectedVector = reflect(viewDirNorm, normals);

		// Same VdotN / F0 / reflectanceForAlpha chain as specularReflections().
		float VdotN = dot(normals, viewDirNorm);
		float shlickFresnel = waterFresnel(VdotN, roughness);
		vec3 F0 = vec3(f0) + (1.0 - f0) * shlickFresnel;
		float fresnel = clamp(dot(F0, vec3(0.3333333)), 0.0, 1.0);

		#ifdef SNELLS_WINDOW
			if(isEyeInWater == 1 && iswater){
				float snellsWindow = min(max(0.54 - clamp(1.0 + VdotN, 0.0, 1.0), 0.0) / 0.1, 1.0);
				snellsWindow = 1.0 - snellsWindow * snellsWindow;
				snellsWindow *= snellsWindow * snellsWindow;
				fresnel = f0 + (1.0 - f0) * snellsWindow;
			}
		#endif

		// Sky background reflection, EXACTLY the same source the near-terrain
		// water uses (lib/specular.glsl: skyCloudsFromTex(worldDir, colortex4)
		// / 1200.0, world direction from the main camera's inverse). Do NOT
		// add procedural fallbacks or extra sky samples here - any deviation
		// from the near-water formula is directly visible as a color seam
		// between near and LOD water.
		vec3 reflectedWorldDir = mat3(gbufferModelViewInverse) * reflectedVector;
		BackgroundReflection = skyCloudsFromTex(reflectedWorldDir, colortex4).rgb / 1200.0;
		#ifdef SNELLS_WINDOW
			if(isEyeInWater == 1) BackgroundReflection *= exp(-vec3(Water_Absorb_R, Water_Absorb_G, Water_Absorb_B) * 15.0) * 2.0;
		#endif

		// Exact near-water background mask: FORWARD_SPECULAR transforms
		// lightmap.y as pow(clamp((y-0.6)*2.5,0,1),2) before using it.
		float backgroundReflectMask = isIce ? 0.0 : pow(clamp((skyLight-0.6)*2.5,0.0,1.0),2.0);

		#ifdef LOD_SSR_ACTIVE
			vec3 rtPos = lodRayTrace(reflectedVector, viewPos, interleaved_gradientNoise_temporal());
			if (rtPos.z >= 0.99999 && rtPos.z <= 1.0) {
				backgroundReflectMask = 1.0;
			} else if (rtPos.z < 0.99999) {
				// reproject the hit into the previous frame's TAA history (using gbufferPreviousProjection to match colortex5)
				vec3 previousPosition = mat3(gbufferModelViewInverse) * lodToScreenSpace(rtPos) + gbufferModelViewInverse[3].xyz + cameraPosition - previousCameraPosition;
				previousPosition = mat3(gbufferPreviousModelView) * previousPosition + gbufferPreviousModelView[3].xyz;
				previousPosition.xy = projMAD(gbufferPreviousProjection, previousPosition).xy / -previousPosition.z * 0.5 + 0.5;
				if (previousPosition.x > 0.0 && previousPosition.y > 0.0 && previousPosition.x < 1.0 && previousPosition.y < 1.0) {
					Reflections.a = 1.0;
					Reflections.rgb = texture(colortex5, previousPosition.xy).rgb;
				}
			}
		#endif

		#ifdef WATER_SUN_SPECULAR
			// Exact near-water lightSourceReflection: SUN_SPECULAR_MULT * lightColor
			// * GGX(normal, -viewRay, lightDir, roughness, reflectance). Added
			// unmasked by skylight, exactly like lib/specular.glsl.
			if(!isIce){
				SunReflection = SUN_SPECULAR_MULT * (DirectLightColor * Shadows) *
					waterGGX(normals, -viewDirNorm, normalize(WsunVec2), roughness, vec3(f0));
			}
		#endif

		if(isIce) backgroundReflectMask = 0.0;
		vec3 diffuseBase = FinalColor;
		#if defined LOD_SSR_ACTIVE
			vec3 backgroundTerm = mix(mix(diffuseBase, BackgroundReflection, backgroundReflectMask), Reflections.rgb, Reflections.a);
		#else
			vec3 backgroundTerm = mix(diffuseBase, BackgroundReflection, backgroundReflectMask);
		#endif

		Reflections_Final = mix(diffuseBase, backgroundTerm, fresnel);
		Reflections_Final += SunReflection;

		float alphaFresnel = isIce ? (fresnel * Reflections.a) : fresnel;
		out16.a = out16.a + (1.0-out16.a) * alphaFresnel;

		float colorFactor = 1.0;
		out16.rgb = clamp(Reflections_Final / out16.a * 0.1,0.0,65000.0) * colorFactor;

		if (out16.r > 65000.) out16.rgba = vec4(0.0);
	}

	// ---- G-buffer outputs ---------------------------------------------------
	out7 = vec4(Albedo, material);

	out11 = vec4(encodeVec2(TangentNormal*0.5+0.5), encodeVec2(GLASS_TINT_COLORS.rg), encodeVec2(GLASS_TINT_COLORS.ba), encodeVec2(0.0, 0.0));

	out14 = vec4(encodeVec2(parameters.lightMap.x, parameters.lightMap.y), 1.0, 1.0, 1.0);

	if (isIce && parameters.face >= 2u) {
		out16 = vec4(0.0);
		out7  = vec4(0.0);
		out11 = vec4(0.0);
		out14 = vec4(0.0);
	}

	lodForwardColor = out16;
	lodMaterialData = out7;
	lodTangentData  = out11;
	lodLightmapData = out14;
}
