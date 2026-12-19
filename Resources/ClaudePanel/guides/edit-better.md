# Writing a graphic for Edit Better (read this before the other guides)

Edit Better renders your HTML with the pinned HyperFrames (0.8.123) inside a locked sandbox. These rules come from that.

1. **No web addresses, ever.** No `http:`/`https:`/`file:` links, no CDN scripts, no Google Fonts, no remote images.
   A composition that names one is refused before it renders (`external_reference`). Built-in local files:
   - GSAP 3.14.2: `<script src="vendor/gsap.min.js"></script>`
   - Sora: `assets/fonts/Sora-Regular.ttf`, `-Medium`, `-SemiBold`, `-Bold`, `-ExtraBold` through `@font-face` with those
     relative URLs. A still from the project goes in with `motion_asset_add`, then `assets/images/<file>`.
2. **No page policy of your own** (`<meta http-equiv="Content-Security-Policy">`): Edit Better inserts its own as the
   first element of `<head>`; a second one is refused (`csp_override`).
3. **Size, rate and length are set for you.** The root element (`data-composition-id`) gets `data-width`/`data-height`
   = the project canvas (for example 5952 x 3136 on a 6K camera project) and `data-duration` = the `seconds` you asked for; the
   render rate is the HyperFrames rate nearest the project's (24, 30 or 60). Renders are ProRes 4444 with transparency:
   leave the background transparent for a title.
4. **Draw for any canvas: the stage.** Put everything inside ONE `<div id="eb-stage">` (no attributes) that is the only
   child of the root, size things in stage px (1080 high; the stage is `1080 * W / H` wide), and read the frame size
   from `window.__eb` = `{W, H, s, canvasW, canvasH}` (W = stage width, H = 1080), never a 1920/1080 literal:
   `#eb-stage { position:absolute; left:0; top:0; width:var(--eb-w,1920px); height:var(--eb-h,1080px); transform-origin:0 0; transform:scale(var(--eb-s,1)); }`
   and `const EB = window.__eb || {W:1920,H:1080,s:1,canvasW:1920,canvasH:1080};`. Things that fly in from past the
   frame edge should start beyond `EB.W` (that reads as coming from behind the camera).
5. **Values the person can change later** are declared on `<html data-composition-variables='[...]'>` (string, number with
   min/max/step, color as "#rrggbb", boolean, enum with options) and read with
   `window.__hyperframes.getVariables()`. Each becomes a field in the inspector and a key for `motion_graphic_set`.
6. **Captions.** Add a boolean `captionSafe` when the graphic could reach the bottom 22 % of the frame: true keeps that
   band clear for burned-in captions (LinkedIn cuts). My Titles get it set from the project's caption track.
7. Register `window.__timelines["main"]` at the END of any async setup (after the tweens are added). `check` failures
   come back to you word for word; fix and send again.
