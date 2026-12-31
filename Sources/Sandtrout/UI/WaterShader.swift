/// The water effect, from nokeep's Mac app. It stays as source because Metal compiles it at
/// launch, so the build needs no shader step. Its grain is lower: Sandtrout draws it small and stretches it.
enum WaterShader {
    static let source = """
    // The Metal version of nokeep's light effect
    #include <metal_stdlib>
    using namespace metal;
    vertex float4 fullscreen(uint id [[vertex_id]]) {
        return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
    }
    constant float TAU = 6.28318530718;

    /* One caustic field: the classic iterated water pattern, sharpened into
       thin filaments (pow 8), tiling every TAU. */
    float caustic(float2 p, float t) {
      float2 i = p;
      float c = 1.0;
      float inten = 0.005;
      for (int n = 0; n < 5; n++) {
        float tt = t * (1.0 - (3.5 / float(n + 1)));
        i = p + float2(cos(tt - i.x) + sin(tt + i.y), sin(tt - i.y) + cos(tt + i.x));
        c += 1.0 / length(float2(p.x / (sin(i.x + tt) / inten), p.y / (cos(i.y + tt) / inten)));
      }
      c /= 5.0;
      c = 1.17 - pow(c, 1.4);
      return clamp(pow(abs(c), 8.0), 0.0, 1.0);
    }

    /* The house spectrum: peach, lemon, mint, sky, lilac, round again. */
    float3 hues(float x) {
      float3 peach = float3(0.949, 0.706, 0.604);
      float3 lemon = float3(0.925, 0.824, 0.478);
      float3 mint  = float3(0.624, 0.839, 0.722);
      float3 sky   = float3(0.596, 0.769, 0.918);
      float3 lilac = float3(0.749, 0.682, 0.902);
      float f = fract(x) * 5.0;
      float3 c = mix(peach, lemon, clamp(f, 0.0, 1.0));
      c = mix(c, mint, clamp(f - 1.0, 0.0, 1.0));
      c = mix(c, sky, clamp(f - 2.0, 0.0, 1.0));
      c = mix(c, lilac, clamp(f - 3.0, 0.0, 1.0));
      return mix(c, peach, clamp(f - 4.0, 0.0, 1.0));
    }

    /* The same, softened toward white. */
    float3 spectrum(float x) { return mix(hues(x), float3(1.0), 0.35); }

    float grain(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }

    /* The water glowing while the composer is in use: the same filaments pick up
       the spectrum, broad bands of hue drift slowly across the whole field, and
       the wall lifts out of its shade, nearly evenly from edge to edge. A send
       adds one soft ring that runs out from the dock across the field. */
    float3 glowLight(float2 q, float2 toFocus, float mask, float3 rgb, float deep, float pools, float t, float uGlow, float uPulse, float uNight) {
      float even = 0.70 + 0.30 * mask;
      float3 band = hues(q.x * 0.7 - q.y * 0.9 + t * 0.55);
      /* Colour only (no light of its own), the lemon held back: it is the loudest of the five on plaster. */
      float3 tint = (band - float3((band.r + band.g + band.b) / 3.0)) * float3(0.8, 0.8, 0.65);
      float ring = 0.0;
      if (uPulse > 0.0) {
        float d = length(toFocus) - uPulse * 2.2;
        ring = exp(-d * d * 10.0) * sin(3.14159265 * uPulse);
      }
      float e = uGlow * even + ring * 0.8;
      float3 day = float3(0.030, 0.034, 0.040) * mask * 0.25
        + rgb * (float3(0.02) + tint * 0.75) * mask
        + tint * (0.035 + 0.05 * deep);
      float3 moon = rgb * (float3(0.03, 0.034, 0.045) + tint * 0.35) * mask
        + tint * (0.02 + 0.025 * deep)
        + float3(0.008, 0.009, 0.013) * (0.4 + mask)
        + band * pools * 0.015;
      return mix(day, moon, uNight) * e;
    }

    fragment float4 aurora(float4 pos [[position]], constant float4 *args [[buffer(0)]]) {
      float2 uRes = args[0].xy;
      float uTime = args[0].z, uNight = args[0].w;
      float uPx = args[1].x, uGlow = args[1].y, uPulse = args[1].z, uFade = 1.0;
      float2 uLean = args[2].xy, uFocus = float2(0.5, 0.42);
      float3 uBase = mix(float3(0.937, 0.910, 0.875), float3(0.110, 0.090, 0.078), uNight);
      float2 gl_FragCoord = float2(pos.x, uRes.y - pos.y);
      float2 uv = gl_FragCoord.xy / uRes;
      float aspect = uRes.x / uRes.y;
      /* The pattern's own units are CSS pixels / 900, so a filament is the same
         size on a phone as on a wide screen, whatever the canvas's resolution. */
      float2 css = gl_FragCoord.xy * uPx;
      float2 q = float2(css.x - uRes.x * uPx * 0.5, css.y) / 900.0 + uLean;

      /* The wall is lit from below, where the dock is, and stays calm up where the words are. */
      float lift = 1.0 - smoothstep(0.12, 0.92, uv.y);
      float2 toFocus = (uv - uFocus) * float2(aspect, 1.0);
      float proximity = exp(-dot(toFocus, toFocus) * 2.6);
      float mask = 0.16 + 0.66 * lift + 0.32 * proximity;

      /* Filaments, a touch apart per colour: the faint chromatic split at their edges. */
      float2 p = q * 4.8 * TAU / 3.0 - 250.0;
      float t = uTime;
      float2 split = float2(0.022, 0.012);
      float r = caustic(p + split, t);
      float g = caustic(p, t);
      float b = caustic(p - split, t);
      float3 hue = spectrum(q.x * 0.18 + q.y * 0.11 + t * 0.012);
      float3 lines = float3(r, g, b) * mix(float3(1.0), hue, 0.7);

      /* The depth of the water: a slow, broad swell of light under the filaments
         (two sines, not a fourth caustic pass, which cost a third of the frame). */
      float deep = 0.5 + 0.5 * sin(q.x * 3.1 + t * 0.4) * sin(q.y * 2.3 - t * 0.3);

      /* Pools of light that wander and breathe. */
      float2 w1 = float2(0.35 * sin(t * 0.21), 0.18 + 0.12 * cos(t * 0.17));
      float2 w2 = float2(-0.45 * cos(t * 0.13 + 1.7), 0.30 + 0.10 * sin(t * 0.19 + 0.4));
      float pools = exp(-dot(q - w1, q - w1) * 3.2) * (0.75 + 0.25 * sin(t * 0.5))
                  + exp(-dot(q - w2, q - w2) * 4.0) * (0.75 + 0.25 * cos(t * 0.43));

      /* By day the wall sits a shade into shadow and only the filaments carry the
         light, so they read as sun through water, not a wash of white. */
      float3 day = uBase
        - float3(0.030, 0.034, 0.040) * mask
        + lines * 0.17 * mask
        + hue * deep * 0.025 * mask
        + float3(1.0, 0.88, 0.80) * pools * 0.014 * (0.4 + mask);
      float3 moon = uBase
        + lines * float3(0.70, 0.80, 0.95) * 0.11 * mask
        + hue * deep * 0.030 * mask
        + float3(0.55, 0.62, 0.80) * pools * 0.030 * (0.4 + mask);
      float3 lit = mix(day, moon, uNight);

      /* The composer in use: the whole water glows, as if light refracted through
         all of it. Added on top of the calm light, so at uGlow 0 the room is
         exactly the calm water. */
      if (uGlow > 0.0 || uPulse > 0.0) lit += glowLight(q, toFocus, mask, float3(r, g, b), deep, pools, t, uGlow, uPulse, uNight);

      /* Very fine grain, still. */
      lit += (grain(floor(gl_FragCoord.xy)) - 0.5) * 0.006;

      return float4(mix(uBase, lit, uFade), 1.0);
    }
    """
}
