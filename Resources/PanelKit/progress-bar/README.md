# Progress Bar

**What it's for:** an overlay. A thin gold bar fills left to right once per shot and starts over on each cut, which gives a run of quick cuts a countdown feel. Lifted from Trailer A v6, 1.0-10.0 s (the cold opens).

**On the timeline:** an overlay clip that starts on the first cut of a run. Give it the shot lengths in `segments` and it restarts on each cut. Its length is the sum of the segments (5.3 s with the defaults).

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `segments` | Seconds per shot, comma separated | 2, 1.5, 1.8 (Trailer A's cold opens) |
| `x`, `width` | Left end and length, % of frame width | 15.1, 69.8 (Trailer A: 1340 px, centred) |
| `y` | Top of the bar, % of frame height. -1 = automatic: just above the caption zone (captionSafe on) or Trailer A's own spot, 932 px down (captionSafe off) | -1 (automatic) |
| `thickness` | Bar thickness | 18 px (Trailer A on screen) |
| `color` | Bar color | gold `#fcbc04` |
| `captionSafe` | On: the bar stays above the caption zone (LinkedIn cuts). Off: full frame (YouTube has no burned-in captions), and the automatic spot goes back to Trailer A's, near the bottom edge | on |

**Where the motion comes from:** `from-scratch/index.html`, `drawPre` lines 327-329: ease-in-out cubic over the shot length minus 0.1 s, full for the last 0.1 s, then empty again on the cut. In the trailer it ran just under a boxed picture. Over full-frame footage it sits just above the caption zone instead, or at the trailer's own height with `captionSafe` off.
