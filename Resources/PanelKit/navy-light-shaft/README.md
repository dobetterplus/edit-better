# Navy Light Shaft (DoBetter video background)

**What it is:** the dobetter.plus page background as a looping video background. Deep navy, two soft blue glows, a dark edge vignette, and one wide, soft shaft of light running from top left to bottom right, swaying slowly side to side. It loops seamlessly (the last frame meets the first). Separate from the whiteboard and chalkboard looks; this is the DoBetter (formal/branded) system.

**Where it came from (read only, never edited):**
- `~/Projects/DoBetter Site/site/site.css` lines 2-27: `--deep #040b18` page color, the two `body` radial gradients (blue `#1666ba` at 80%/10%, navy `#08488f` at -5%/60%), and the `body::before` edge vignette.
- `~/Projects/DoBetter Site/site/site.js`, the "depth" block (the `#space` canvas): the `beams` array, "a distant spotlight: one wide, soft beam cutting diagonally across the void". Main beam: angle -28, width 0.78, along 0.36, alpha 0.19, color 120/175/240. Hot core: angle -28, width 0.34, along 0.40, alpha 0.13, color 190/215/250. Same gradient stops (0 / .35 / .5 / .65 / 1), added together like the site's `lighter` mode. The site has no starfield (the CSS comment mentions one, the code draws only the beam), so stars are off by default.
- Checked 10/10/2026 against a headless capture of the live site with the page content hidden: average difference about 1 level out of 255 once the beam's sway lines up.

**Knobs** (HyperFrames variables; pass with `--variables '{"beamStrength":1.3}'`):

| Knob | What it does | Default |
|---|---|---|
| `beamStrength` | Brightness of the shaft. 1 = the website | 1 |
| `beamAngle` | Tilt in degrees from vertical. -28 = the website (top left to bottom right); positive tilts the other way | -28 |
| `driftSpeed` | How fast the shaft sways. 1 = the website's top speed (3.5 px/s, nearly still); 0 = frozen | 3 (about 25 px each way per loop) |
| `stars` | Faint, fixed stars that twinkle in step with the loop. Not on the website | off |
| `goldTint` | Warms the hot core toward DoBetter gold `#fcbc04` and lifts it. 0 = the website. Below about 0.5 it reads silver-warm, at 1 it reads gold | 0 |
| `grain` | Fine film grain that stops the dark gradients from banding in 8-bit video. 0 = off | 1.6 |
| `loopSeconds` | Loop length; the sway always makes exactly one full cycle per loop | 15 |
| `headline` | Optional white Sora headline (the site's weight 600 and tracking). Blank = background only | blank |
| `headlineSize` | Headline size in px at 1080p | 150 |
| `captionSafe` | Keeps the headline centred in the top 78% so the bottom 22% stays clear for captions | on |

**How it's drawn:** pixel by pixel in floating point on one canvas (not with browser gradients), at the full output size (4K renders at 4K), then grain is added before the picture is rounded to 8 bits. Everything else is the site's math. Offline only: GSAP 3.14.2 is in `vendor/` (same file and hash as `graphics/panel-kit/VENDOR.md`), Sora SemiBold is in `assets/fonts/`. No web addresses.

**Renders:** `~/Desktop/Projects and Artifacts/Executive Assistant/Edit Better Motion Add-ons/Backgrounds/`.
