# Panel kit: vendored files

Lane K, 2026-10-06. Ten templates only (listicle-a, arrows, subscribe-click, plus-swell, plus-stamp, keyword-slam, progress-bar, tile-wall, focus-brackets, thumb-strip). keyword-echo, plus-wipe, listicle-b, listicle-c are not part of the kit and were not touched.

## GSAP 3.14.2 (the only third-party file)

- File in every template: `<template>/vendor/gsap.min.js`, loaded by `<script src="vendor/gsap.min.js">`. Replaces the old `https://cdn.jsdelivr.net/npm/gsap@3.14.2/dist/gsap.min.js` line (all ten had it).
- SHA-256: `c174bfce53a729418d57a8ad8625e7247c793a22fef8e2851e3cfa3de9cd8280` (72,779 bytes), identical in all ten folders.
- Source: the copy inside the P7 HyperFrames 0.8.123 install (`<Library>/Tools/hyperframes-0.8.123/node_modules/gsap/dist/gsap.min.js`, package.json version 3.14.2). Checked 2026-10-06 against the CDN file `https://cdn.jsdelivr.net/npm/gsap@3.14.2/dist/gsap.min.js` fetched the same day: same SHA-256.
- Never a newer GSAP. To check: `shasum -a 256 */vendor/gsap.min.js` prints that one hash ten times.

Other files: Sora fonts (`subscribe-click`, `keyword-slam`, `listicle-a` under `assets/fonts/`) and tile/thumb JPEGs (`assets/img/`) were already local. No template references any http(s) URL (checked: grep for `http` outside the SVG namespace finds nothing).

## Sidecar `edit-better.json` (read by the app, never by HyperFrames)

Keys: purpose, lengthKnob, lengthMode (add | lastSegment | fixed), minSeconds, maxSeconds (the knob's declared range), captionSafeKnob.
Length knob is exact: +1 s on the knob = +30 frames at 30 fps in all ten (measured 10/6, check-ledger KT-C5).

## Stage contract (K2, 10/6): what the app's copy step does (MotionGraphics.prepareFolder, lane L3b)

Policy: WO-08 delta §3.1 item 5, "height-scaled, width-extended". Every one of the ten templates draws inside ONE transform
root, `<div id="eb-stage">`, the only child of `#root`. The stage is `designW x 1080` stage px, scaled uniformly by `s` from
its top-left corner. Templates place everything in stage px (CSS), SVG user units = stage px (`viewBox` set by the
script to `0 0 W 1080`), and their scripts read the frame size from `window.__eb` (never a 1920 / 960 / 1080 / 540 literal).

For a canvas `canvasW x canvasH` (pixels):
- `designH = 1080`, `designW = 1080 * canvasW / canvasH` (1920 at 16:9; 2049.795918367347 at 5952 x 3136), `s = canvasH / 1080`.
- Numbers are written in shortest round-trip form (what JavaScript prints for a double), whole numbers without a point.

The copy step copies the template folder and edits only `index.html`, four edits, nothing else:
1. `#root`'s `data-width` / `data-height` = `canvasW` / `canvasH` (HyperFrames sizes the viewport and the render from these).
2. `<meta name="viewport" content="width=canvasW, height=canvasH" />` (metadata only; keeps `hyperframes check` quiet).
3. `<div id="eb-stage">` becomes `<div id="eb-stage" style="--eb-w:<designW>px;--eb-h:1080px;--eb-s:<s>">`.
   Templates ship that tag bare (no attributes); the copy step refuses a template that doesn't.
4. `<script>window.__eb = {W:<designW>,H:1080,s:<s>,canvasW:<canvasW>,canvasH:<canvasH>};</script>` inserted
   directly in front of the first `<script` tag in the file (before GSAP and before the template's own script).

Reference implementation: `eb-inject.py` (this folder), `python3 eb-inject.py <template> <new folder> <canvasW> <canvasH>`.
The app must produce byte-for-byte the same `index.html` as this script for the same input (a check can diff them).

Without the copy step (template opened on its own, `hyperframes preview`, Studio), every template falls back to
`{W:1920, H:1080, s:1, canvasW:1920, canvasH:1080}` and the CSS fallbacks `var(--eb-w, 1920px)` etc. `html, body` are
`100%`, so they follow the viewport HyperFrames sets from `data-width/data-height`.

What it means on screen (policy rules i-iii): heights, sizes and vertical positions are identical in units of frame height
at every aspect; an element placed at a % of frame width keeps that normalized x; an element anchored a fixed distance from
the left or right edge keeps that distance in height units; things that come in from past a frame edge still do (their
start points use `__eb.W`). Circles and the "+" never stretch (one uniform scale). At 1920 x 1080 the stage is the identity:
K2 measured every frame of all ten templates decode-identical to their pre-K2 renders. Vertical canvases are not tuned yet.

Per template, what follows the frame width at a wider aspect (everything else is stage px, i.e. height units):
listicle-a (outer edge, right side mirrors with W), arrows (tipX % of W; canvas bitmap = the real canvas size, ink painted
at full resolution), subscribe-click (row centred; side margins from the edges), plus-swell (spots % of W; full-frame solid
= W), plus-stamp (x % of W), keyword-slam (x % of W, 10% push about the frame centre), progress-bar (x and width % of W),
tile-wall (920 px region hugs the outer edge), focus-brackets (x % of W), thumb-strip (band and strip span the full W).

listicle-a determinism (K2): its spinning "+" is drawn with `force3D: false`, so it is painted on Chrome's normal path and
every render is decode-identical (before: 14-34 of 274 frames varied run to run in the "+" column).

Rewind copy of the ten before K2: `_backup-10-6-k2/` (before lane K: `_backup-10-6/`).

## GFX-2b bundled motion library (2026-10-28)

The original ten titles remain. Added: Icon Drop, all thirty motion-addons examples, and one Animated Icon picker title.
Source material was copied from graphics/motion-addons; originals were never edited. Source meta.json files have no
purpose/description field, so the copies carry plain English purpose descriptions. Plus Transition is a full-frame title overlay;
the remaining additions are titles.

All references in composition HTML are local (SVG namespace identifiers are not fetched). The app CSP stays in force.
The complete file-by-file SHA-256 inventory is `GFX2b-SHA256SUMS`, including every SVG, animation JSON, generated local
asset script, thumbnail, poster, font, licence and composition. Paths are relative to this PanelKit folder.

Pinned third-party files, unchanged from the source library:

| File name (within each title) | Bytes | SHA-256 |
|---|---:|---|
| `CustomEase.min.js` | 7143 | `2dae8ef6daba66ce7b527b1f46a5695ba325b21ad5b4d73e4a843753c65415f6` |
| `CustomWiggle.min.js` | 2274 | `4ae543c4cc88e7ef28365985425bd5d0f43229eee0c4b6b290e57baf272ce300` |
| `DrawSVGPlugin.min.js` | 4351 | `2d2b28b7b1ad56cd5ca0d3032ed0f56503d0aaba6b5467169dc596d96e1125e3` |
| `MorphSVGPlugin.min.js` | 21195 | `40e4246c7f898f5204a9d3f02c34672e7da589c297c157cdff714e87a362b045` |
| `MotionPathPlugin.min.js` | 22002 | `aa5f955ca4ce3095ebe5726f43a46b72532230edb3501b28fb853f189f023cab` |
| `Sora-Bold.ttf` | 57724 | `138eff238a16b6723cdb21ad585d1bf21cefc1dec75098248d969c738af7d18c` |
| `Sora-ExtraBold.ttf` | 57764 | `5bd874246e3edc6c7228b64af5fefe7e06c498fe270ecbad516072393cf395ec` |
| `Sora-SemiBold.ttf` | 57812 | `bd4871d7a688cb6a610dcc488c07d319ae336c2d9551bbc9b003fab0049e6b80` |
| `SplitText.min.js` | 7779 | `3c38c97c364b3048ed6f7756388d2aa32580b81cf42932ea251b77fc626b3831` |
| `gsap.min.js` | 72779 | `c174bfce53a729418d57a8ad8625e7247c793a22fef8e2851e3cfa3de9cd8280` |
| `lottie_svg.min.js` | 242469 | `c9cf6870d0cc66451d2d653063ddbf6f16b3f579425d7b6122c48987211385ed` |
| `three.core.min.js` | 380264 | `295a28f4a9786dd24a2a357a4ce90921eb041127e53a508335b9a0556c1e0875` |
| `three.module.min.js` | 355035 | `979c1ae4b0579c9901eacf797602c0b46df129d87102c6443d14be4a1f790b70` |

Lucide: lucide-static 1.48.0, 2,118 original SVG files, ISC and Feather-derived MIT; full notice in
`icon-drop/vendor/LICENSE-lucide.txt` and the icon examples' vendor folders. The local icons.js payload
contains the original SVG bodies; 64 px picker thumbnails are generated from those same SVGs with a light stroke.
Names are stored as strings. The renderer payload loads before timeline registration; unknown names draw a crossed-square placeholder.
Original SVGs and picker thumbnails ship once in MotionAssets/lucide, outside per-render composition copies.

Lottie: lottie-web 5.12.2 SVG player, MIT (`vendor/LICENSE-lottie-web.md` in each title that uses it).
All 29 top-level source animations are included byte-for-byte in Animated Icon; the source has 29, not 32.
`MotionAssets/lottie/animations/MANIFEST.md` retains each animation's source, creator, licence and original hash,
including Chris's 2026-10-27 clearance. Local data scripts wrap those JSON bytes without changing animation values.
Their picker thumbnails are timeline-seeked stills shipped once under MotionAssets/lottie/thumbnails. There is no autoplay or independent animation clock.
The six composite Lottie examples retain their source recolours and frame-based loop behavior.

Three.js: 0.181.2, both module/core files, MIT (`vendor/LICENSE-three.txt`). Original renderAt math is unchanged;
a paused GSAP main timeline drives it. Sora: local source font files, SIL Open Font License copied beside the fonts.
GSAP 3.14.2 and plugins retain their embedded licence notices. Generated composition/metadata/picker glue is Edit Better code.

## Glass titles (GLASS, 2026-11-05)

Chris's Look E "ice" (glass3d.py `ice2`): Edit Better draws the glass LIVE over the picture beneath (GlassTitles.swift, in MetalFrameEngine.composed()).
- A glass title declares the reserved boolean variable `ebGlassMask` (default false). The app hides it from the inspector and Claude, and refuses it as a command value.
- Glass bodies are elements with `data-eb-glass`: capsules (radius = half height), unrotated, not overlapping. The normal render draws NO fill on them (words, plus, text shadow only).
- With `ebGlassMask` true the template draws ONLY the bodies, filled opaque, with no fades or opacity, on `#stage` scaled 0.5 about the frame centre (a body up to half a frame past an edge stays whole).
- The app renders twice into the job folder: `<movie name>.mov` and `<movie name>.glass.mov` (same stage, values identical but `ebGlassMask: true`, `values-glass.json`); a cached render is reused only when both exist.
- First template: `listicle-glass` "Listicle (Glass)" (glass3d.py's 1920x1080 layout exactly; truth fixtures in edit-better-runs/fixtures/glass/).
