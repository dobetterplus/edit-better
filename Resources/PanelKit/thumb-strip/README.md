# Thumbnail Strip

**What it's for:** an overlay. A row of thumbnails rises into view low in the frame, scrolls left, and drops away, to show "here's a bunch of the work." Lifted from **Trailer B** (end card, 48.8-52.5 s), which Chris never approved. It was kept as a template anyway. Trailer A's tilted wall (`tile-wall`) is the approved cousin.

**On the timeline:** an overlay clip above the footage. It rises in 0.9 s, scrolls for `hold`, then drops in 0.45 s. That is 3.9 s with the defaults. B's strip sat inside the caption zone. With `captionSafe` on (the default), it sits just above the caption line, rising out of it and dropping back behind it, so the bottom 22% stays clear. With it off, it goes back to B's spot and rises from the frame bottom.

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `images` | Thumbnails, separated by `\|` (up to 16; repeated to fill the strip) | Trailer B's 8 tool thumbnails |
| `y` | Top of the strip, % of frame height. -1 = automatic: just above the caption line (captionSafe on) or Trailer B's own spot, 848 px down (captionSafe off) | -1 (automatic) |
| `tileHeight` | Thumbnail height; width follows at 16:9 and everything scales with it | 160 px (Trailer B) |
| `speed` | Scroll speed | 430 px/s (Trailer B) |
| `hold` | Seconds it scrolls before dropping | 2.55 s (Trailer B) |
| `exit` | Drop away at the end | on |
| `captionSafe` | On: the strip rises out of the caption line and stays above it (LinkedIn cuts). Off: Trailer B's own spot along the bottom, rising from the frame edge (YouTube has no burned-in captions) | on |

**Pictures:** copy them into this template folder first, then give paths like `assets/img/a.jpg`. The renderer only loads files from inside the template folder; a full /Users/... path does not load (tested on the tile wall). Each is centre-cropped to 16:9.

**Where the motion comes from:** Trailer B `hyperframes/trailer/compositions/outro.html`. The styling is lines 22-23: 284 x 160, 22 px gaps, shadow 0 16 40 at 45%. The motion is lines 68-71: rise 260 px while sliding 1100 px (power3.out), steady scroll, then drop 320 px (power3.in). The slight slow-down where the rise hands over to the steady scroll is B's own.
