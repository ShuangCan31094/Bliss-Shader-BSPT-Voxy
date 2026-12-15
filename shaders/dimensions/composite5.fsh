#include "/lib/settings.glsl"
#include "/lib/res_params.glsl"
#include "/lib/util.glsl"

/*
const int colortex0Format = RGBA16F;				// low res clouds (deferred->composite2) + low res VL (composite5->composite15)
const int colortex1Format = RGBA16;				// terrain gbuffer (gbuffer->composite2)
const int colortex2Format = RGBA16F;				// forward + transparencies (gbuffer->composite4)
const int colortex3Format = R11F_G11F_B10F;			// frame buffer + bloom (deferred6->final)
const int colortex4Format = RGBA16F;				// light values and skyboxes (everything)
const int colortex6Format = R11F_G11F_B10F;			// additionnal buffer for bloom (composite3->final)
const int colortex7Format = RGBA8;					// Final output, transparencies id (gbuffer->composite4)
const int colortex8Format = RGBA8;					// Specular Texture
const int colortex9Format = RGBA8;					// rain in alpha
const int colortex10Format = RGBA16F;				// resourcepack Skies
const int colortex11Format = RGBA16; 				// unchanged translucents albedo, alpha and tangent normals
const int colortex12Format = RGBA16F;				// DISTANT HORIZONS + VANILLA MIXED DEPTHs
const int colortex13Format = RGBA16F;				// low res VL (composite5->composite15)
const int colortex14Format = RGBA16;				// rg = SSAO and SS-SSS. a = skylightmap for translucents.
const int colortex15Format = RGBA8;				// flat normals and vanilla AO
*/

//no need to clear the buffers, saves a few fps
const bool colortex0Clear = false;
const bool colortex1Clear = false;
const bool colortex2Clear = true;
const bool colortex3Clear = false;
const bool colortex4Clear = false;
const bool colortex5Clear = false;
const bool colortex6Clear = false;
const bool colortex7Clear = false;
const bool colortex8Clear = false;
const bool colortex9Clear = true;
const bool colortex10Clear = false;
const bool colortex11Clear = true;
const bool colortex12Clear = false;
const bool colortex13Clear = false;
const bool colortex14Clear = true;
const bool colortex15Clear = false;

// Voxy LOD translucent forward color (voxy_translucent patch -> deferred1
// transplant). Must be cleared every frame: stale LOD water pixels would
// keep compositing the previous frame's forward color.
//
// NOTE: format declarations live inside a comment ON PURPOSE: Iris parses
// buffer-format directives from comment text after preprocessing (same way
// it parses RENDERTARGETS comments), but RGBA16F is an OpenGL enum name that
// does not exist as a GLSL identifier - an active declaration here fails to
// compile with C1503 "undefined variable RGBA16F". Same convention as the
// commented format block above and as the Eclipse reference pack.
/*
#ifdef VOXY
	const int colortex16Format = RGBA16F;
#endif
*/
#ifdef VOXY
	const bool colortex16Clear = true;
#endif

#ifdef SCREENSHOT_MODE
	/*
	const int colortex5Format = RGBA32F;			//TAA buffer (everything)
	*/
#else
	/*
	const int colortex5Format = RGBA16F;			//TAA buffer (everything)
	*/
#endif

in vec2 texcoord;
flat in float tempOffsets;
uniform sampler2D colortex0;
uniform sampler2D colortex1;
uniform sampler2D colortex3;
uniform sampler2D colortex5;
uniform sampler2D colortex6;
uniform sampler2D depthtex0;
uniform sampler2D depthtex1;

uniform vec2 texelSize;
uniform float frameTimeCounter;
uniform float viewHeight;
uniform float viewWidth;

uniform mat4 gbufferPreviousModelViewInverse;

uniform int hideGUI;

#ifdef DAMAGE_TAKEN_EFFECT
	uniform float CriticalDamageTaken;
#endif

#include "/lib/tonemaps.glsl"
#include "/lib/projections.glsl"

uniform int framemod8;
#include "/lib/TAA_jitter.glsl"

float interleaved_gradientNoise(){
	return fract(52.9829189*fract(0.06711056*gl_FragCoord.x + 0.00583715*gl_FragCoord.y)+tempOffsets);
}

float triangularize(float dither){
	float center = dither*2.0-1.0;
	dither = center*inversesqrt(abs(center));
	return clamp(dither-fsign(center),0.0,1.0);
}

vec4 fp10Dither(vec4 color ,float dither){
	const vec3 mantissaBits = vec3(6.,6.,5.);
	vec3 exponent = floor(log2(color.rgb));
	return vec4(color.rgb + dither*exp2(-mantissaBits)*exp2(exponent), color.a);
}

void convertHandDepth(inout float depth){
	float ndcDepth = depth * 2.0 - 1.0;
	ndcDepth /= MC_HAND_DEPTH;
	depth = ndcDepth * 0.5 + 0.5;
}

float convertHandDepth2( float depth){
	float ndcDepth = depth * 2.0 - 1.0;
	ndcDepth /= MC_HAND_DEPTH;
	return ndcDepth * 0.5 + 0.5;
}

#ifdef DISTANT_HORIZONS
	uniform sampler2D dhDepthTex;
#endif
uniform float near;
uniform float far;

#include "/lib/DistantHorizons_projections.glsl"

float ld(float dist) {
	return (2.0 * near) / (far + near - dist * (far - near));
}

float linearizeDepthFast(const in float depth, const in float near, const in float far) {
	return (near * far) / (depth * (near - far) + far);
}

//Modified texture interpolation from inigo quilez
vec4 smoothfilter(in sampler2D tex, in vec2 uv){
	vec2 textureResolution = vec2(viewWidth,viewHeight);
	uv = uv*textureResolution + 0.5;
	vec2 iuv = floor( uv );
	vec2 fuv = fract( uv );

	uv = iuv + (fuv*fuv)*(3.0-2.0*fuv);
	uv = (uv - 0.5)/textureResolution;

	return texture2D(tex, uv);
}

vec2 smoothfilterUV(in vec2 uv){
	vec2 textureResolution = vec2(viewWidth,viewHeight);
	uv = uv*textureResolution + 0.5;
	vec2 iuv = floor( uv );
	vec2 fuv = fract( uv );

	uv = iuv + (fuv*fuv)*(3.0-2.0*fuv);
	uv = (uv - 0.5)/textureResolution;

	return uv;
}

//approximation from SMAA presentation from siggraph 2016
vec3 FastCatmulRom(sampler2D colorTex, vec2 texcoord, vec4 rtMetrics, float sharpenAmount){
	vec2 position = rtMetrics.zw * texcoord;
	vec2 centerPosition = floor(position - 0.5) + 0.5;
	vec2 f = position - centerPosition;
	vec2 f2 = f * f;
	vec2 f3 = f * f2;

	float c = sharpenAmount;
	vec2 w0 =        -c  * f3 +  2.0 * c         * f2 - c * f;
	vec2 w1 =  (2.0 - c) * f3 - (3.0 - c)        * f2         + 1.0;
	vec2 w2 = -(2.0 - c) * f3 + (3.0 -  2.0 * c) * f2 + c * f;
	vec2 w3 =         c  * f3 -                c * f2;

	vec2 w12 = w1 + w2;
	vec2 tc12 = rtMetrics.xy * (centerPosition + w2 / w12);
	vec3 centerColor = texture2D(colorTex, vec2(tc12.x, tc12.y)).rgb;
	vec2 tc0 = rtMetrics.xy * (centerPosition - 1.0);
	vec2 tc3 = rtMetrics.xy * (centerPosition + 2.0);
	vec4 color =   vec4(texture2D(colorTex, vec2(tc12.x, tc0.y )).rgb, 1.0) * (w12.x * w0.y ) +
	vec4(texture2D(colorTex, vec2(tc0.x,  tc12.y)).rgb, 1.0) * (w0.x  * w12.y) +
	vec4(centerColor,                                      1.0) * (w12.x * w12.y) +
	vec4(texture2D(colorTex, vec2(tc3.x,  tc12.y)).rgb, 1.0) * (w3.x  * w12.y) +
	vec4(texture2D(colorTex, vec2(tc12.x, tc3.y )).rgb, 1.0) * (w12.x * w3.y );

	return color.rgb/color.a;
}

vec3 closestToCamera5taps(vec2 texcoord, sampler2D depth){
	vec2 du = vec2(texelSize.x*2., 0.0);
	vec2 dv = vec2(0.0, texelSize.y*2.);

	vec3 dtl = vec3(texcoord,0.) + vec3(-texelSize, 				texture2D(depth, texcoord - dv - du).x);
	vec3 dtr = vec3(texcoord,0.) + vec3( texelSize.x, -texelSize.y, texture2D(depth, texcoord - dv + du).x);
	vec3 dmc = vec3(texcoord,0.) + vec3( 0.0, 0.0, 					texture2D(depth, texcoord).x);
	vec3 dbl = vec3(texcoord,0.) + vec3(-texelSize.x, texelSize.y, 	texture2D(depth, texcoord + dv - du).x);
	vec3 dbr = vec3(texcoord,0.) + vec3( texelSize.x, texelSize.y, 	texture2D(depth, texcoord + dv + du).x);

	vec3 dmin = dmc;
	dmin = dmin.z > dtr.z ? dtr : dmin;
	dmin = dmin.z > dtl.z ? dtl : dmin;
	dmin = dmin.z > dbl.z ? dbl : dmin;
	dmin = dmin.z > dbr.z ? dbr : dmin;

	#ifdef TAA_UPSCALING
		dmin.xy = dmin.xy/RENDER_SCALE;
	#endif

	return dmin;
}

vec3 closestToCamera5taps_DH(vec2 texcoord, sampler2D depth, sampler2D dhDepth, bool depthCheck){
	vec2 du = vec2(texelSize.x*2., 0.0);
	vec2 dv = vec2(0.0, texelSize.y*2.);

	vec3 dtl = vec3(texcoord,0.);
	vec3 dtr = vec3(texcoord,0.);
	vec3 dmc = vec3(texcoord,0.);
	vec3 dbl = vec3(texcoord,0.);
	vec3 dbr = vec3(texcoord,0.);

	dtl += vec3(-texelSize, 					depthCheck ? texture2D(dhDepth, texcoord - dv - du).x	:	texture2D(depth, texcoord - dv - du).x);
	dtr += vec3( texelSize.x, -texelSize.y, 	depthCheck ? texture2D(dhDepth, texcoord - dv + du).x	:	texture2D(depth, texcoord - dv + du).x);
	dmc += vec3( 0.0, 0.0, 				   		depthCheck ? texture2D(dhDepth, texcoord).x				:	texture2D(depth, texcoord).x);
	dbl += vec3(-texelSize.x, texelSize.y, 		depthCheck ? texture2D(dhDepth, texcoord + dv - du).x	:	texture2D(depth, texcoord + dv - du).x);
	dbr += vec3( texelSize.x, texelSize.y, 		depthCheck ? texture2D(dhDepth, texcoord + dv + du).x	:	texture2D(depth, texcoord + dv + du).x);

	vec3 dmin = dmc;
	dmin = dmin.z > dtr.z ? dtr : dmin;
	dmin = dmin.z > dtl.z ? dtl : dmin;
	dmin = dmin.z > dbl.z ? dbl : dmin;
	dmin = dmin.z > dbr.z ? dbr : dmin;

	#ifdef TAA_UPSCALING
		dmin.xy = dmin.xy/RENDER_SCALE;
	#endif

	return dmin;
}

// Sundial Lite style YCoCg + ellipsoid variance clipping TAA
vec3 sundialRGBToYCoCg(vec3 c) {
	c.y *= 0.5;
	c.xz = vec2(c.x + c.z, c.x - c.z);
	return vec3(c.x * 0.25 + c.y, c.z * 0.5, c.y + c.x * (-0.25));
}

vec3 sundialYCoCgToRGB(vec3 c) {
	return clamp(vec3(
		c.x + c.y - c.z,
		c.x + c.z,
		c.x - c.y - c.z
	), vec3(0.0), vec3(1.0));
}

vec3 sundialClipToEllipse(vec3 avgColor, vec3 variance, vec3 prevColor) {
	vec3 colorDiff = prevColor - avgColor;
	vec3 norm = colorDiff / (variance + 0.0001);
	colorDiff *= clamp(inversesqrt(max(dot(norm, norm), 1e-8)), 0.0, 1.0);
	return avgColor + colorDiff;
}

vec4 computeTAA(vec2 texcoord, bool hand){

	vec2 jitter = offsets[framemod8]*texelSize*0.5;
	vec2 adjTC = clamp(texcoord*RENDER_SCALE - texelSize*0.5, vec2(0.0), RENDER_SCALE- texelSize*1.5);
	vec2 adjTC_noJitter = adjTC + jitter;

	// get previous frames position stuff for UV
	// use velocity from the nearest texel from camera in a 3x3 box in order to improve edge quality in motion
	#ifdef DISTANT_HORIZONS
		bool depthCheck = texture2D(depthtex0,texcoord*RENDER_SCALE).x >= 1.0;
		vec3 closestToCamera = closestToCamera5taps_DH(texcoord*RENDER_SCALE, depthtex0, dhDepthTex, depthCheck);
		vec3 viewPos = toScreenSpace_DH_special(closestToCamera, depthCheck);
	#else
		vec3 closestToCamera = closestToCamera5taps(texcoord*RENDER_SCALE, depthtex0);
		vec3 viewPos = toScreenSpace(closestToCamera);
	#endif

	vec3 previousPosition = toPreviousPos(viewPos);

	#ifdef DISTANT_HORIZONS
		previousPosition = toClipSpace3Prev_DH(previousPosition, depthCheck);
	#else
		previousPosition = toClipSpace3Prev(previousPosition);
	#endif

	vec2 velocity = previousPosition.xy - closestToCamera.xy;

	previousPosition.xy = texcoord + (hand ? vec2(0.0) : velocity);

	ivec2 texel = ivec2(gl_FragCoord.xy);
	ivec2 maxTexel = ivec2(viewWidth, viewHeight) - 1;

	// sample current frame directly at pixel center (Sundial Lite style, avoiding integer-truncation snap)
	#ifdef TAA_UPSCALING
		vec3 currentFrame = smoothfilter(colortex3, adjTC_noJitter).rgb;
	#else
		vec3 currentFrame = texelFetch2D(colortex3, clamp(texel, ivec2(0), maxTexel), 0).rgb;
	#endif

	// reject history if off-screen and early exit
	if (previousPosition.x < 0.0 || previousPosition.y < 0.0 || previousPosition.x > 1.0 || previousPosition.y > 1.0) return vec4(currentFrame, 1.0);

	#ifdef DAMAGE_TAKEN_EFFECT
		////// when this triggers, use current frame UV to sample history, for a funny trailing effect.
		if(CriticalDamageTaken > 0.01) previousPosition.xy = texcoord;
	#endif

	vec3 frameHistory = max(FastCatmulRom(colortex5, previousPosition.xy, vec4(texelSize, 1.0/texelSize), 0.5).xyz, 0.0);

	vec3 currentTM = tonemap(max(currentFrame, 0.0));
	vec3 historyTM = tonemap(frameHistory);
	vec3 currentYCoCg = sundialRGBToYCoCg(currentTM);
	vec3 historyYCoCg = sundialRGBToYCoCg(historyTM);

	#ifdef TAA_UPSCALING
		vec3 colMax = sundialRGBToYCoCg(tonemap(max(texture2D(colortex0, adjTC).rgb, 0.0)));
		vec3 colMin = sundialRGBToYCoCg(tonemap(max(texture2D(colortex6, adjTC).rgb, 0.0)));
		vec3 avgColor = 0.5 * (colMin + colMax);
		vec3 variance = 0.5 * (colMax - colMin);
	#else
		// Sundial Lite resolverAABB: 3x3 neighborhood variance in YCoCg space
		vec3 m1 = vec3(0.0);
		vec3 m2 = vec3(0.0);
		for (int i = -1; i <= 1; i++) {
			for (int j = -1; j <= 1; j++) {
				vec3 s = texelFetch2D(colortex3, clamp(texel + ivec2(i, j), ivec2(0), maxTexel), 0).rgb;
				vec3 sy = sundialRGBToYCoCg(tonemap(max(s, 0.0)));
				m1 += sy;
				m2 += sy * sy;
			}
		}
		m1 /= 9.0;
		m2 /= 9.0;

		vec3 sampleVariance = sqrt(max(m2 - m1 * m1, vec3(0.0))) * 2.0;
		vec3 minColor = min(m1 - sampleVariance, currentYCoCg);
		vec3 maxColor = max(m1 + sampleVariance, currentYCoCg);
		vec3 avgColor = 0.5 * (minColor + maxColor);
		vec3 variance = 0.5 * (maxColor - minColor);
	#endif

	vec3 clippedHistoryYCoCg = sundialClipToEllipse(avgColor, variance, historyYCoCg);

	// Sundial Lite history weight (0.95 stationary, smoothly reduced on velocity)
	float velMag = length(velocity);
	float historyWeight = 0.95 - 0.95 * min(0.8, 4.5 * sqrt(max(velMag, 0.0))) * step(closestToCamera.z, 0.999999);
	if (hand) historyWeight = clamp(historyWeight, 0.0, 1.0 - clamp(length(velocity/texelSize), 0.0, 1.0));

	vec3 blendedYCoCg = mix(currentYCoCg, clippedHistoryYCoCg, historyWeight);
	vec3 blendedTM = sundialYCoCgToRGB(blendedYCoCg);
	float bLuma = luma(blendedTM);
	if (bLuma > 0.999) blendedTM *= 0.999 / bLuma;
	vec3 finalResult = invTonemap(blendedTM);

	#ifdef DAMAGE_TAKEN_EFFECT
		////// when this triggers, do a funny trailing effect.
		if(CriticalDamageTaken > 0.01) finalResult = mix(finalResult, frameHistory, sqrt(CriticalDamageTaken)*0.8);
	#endif
	#ifdef SCREENSHOT_MODE
		// when this is on, do "infinite frame accumulation"
		if (hideGUI == 0) return vec4(finalResult, 1.0);

		vec4 superSampledHistory = texture2D(colortex5, previousPosition.xy);
		vec3 superSampledResult = superSampledHistory.rgb * superSampledHistory.a + currentFrame;

		return vec4(superSampledResult/(superSampledHistory.a+1.0), superSampledHistory.a+1.0);
	#endif

	return vec4(finalResult, 1.0);
}

void main() {
/* DRAWBUFFERS:5 */
	#ifdef TAA
		vec2 taauTC = clamp(texcoord*RENDER_SCALE, vec2(0.0), RENDER_SCALE - texelSize*2.0);

		float dataUnpacked = decodeVec2(texelFetch2D(colortex1,ivec2(gl_FragCoord.xy*RENDER_SCALE),0).w).y; 

		bool hand = abs(dataUnpacked-0.75) < 0.01 && texture2D(depthtex1,taauTC).x < 1.0;

		vec4 color = computeTAA(texcoord, hand);

		#ifdef SCREENSHOT_MODE
			gl_FragData[0] = clamp(color, 0.0, 65000.0);
		#else
			gl_FragData[0] = clamp(fp10Dither(color, triangularize(interleaved_gradientNoise())), 0.0, 65000.0);
		#endif
	#else
		vec3 color = clamp(fp10Dither(vec4(texture2D(colortex3,texcoord).rgb,1.0), triangularize(interleaved_gradientNoise())).rgb,0.0,65000.);
		gl_FragData[0].rgb = color;
	#endif
}