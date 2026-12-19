# Plus Swell

**What it's for:** a transition between two shots. Lifted from Trailer A v6 (20.2-20.9 s, right before "Real work."), the cut Chris approved. The gold "+" grows until it fills the frame, holds solid for a moment while the cut happens underneath, then falls away.

**On the timeline:** a see-through layer above a cut between two clips. Line the cut up with the middle of the solid moment: `growSeconds + solidHold / 2` into the layer (default 0.55 + 0.165 = about 0.72 s). The whole layer runs about 1.5 s with the defaults. While it is solid it covers the whole frame, the caption zone included, like any full-frame transition.

**Knobs** (`example-variables.json` holds the defaults):

| Knob | What it does | Default |
|---|---|---|
| `color` | Plus color | gold `#fcbc04` |
| `growSeconds` | Time to grow until it fills the frame | 0.55 s (Trailer A) |
| `solidHold` | Time the frame stays solid; the cut goes under the middle of this | 0.33 s |
| `fromX`, `fromY` | Where it grows from, % of frame | 50, 50 (centre) |
| `startSize` | Size it starts at | 30 px (Trailer A) |
| `landSize` | Size it falls back to. 0 = falls away to nothing. Trailer A landed at 160 px beside a word | 0 |
| `landX`, `landY` | Where it lands (only when `landSize` > 0) | 50, 50 |
| `landHold` | How long a landed + stays | 1.5 s |
| `exit` | A landed + shrinks away at the end | on |
| `captionSafe` | On: a start or landing spot is held above the caption zone (LinkedIn cuts have burned-in captions). Off: anywhere (YouTube has none). The solid moment covers the whole frame either way | on |

**Where the motion comes from:** `edits/channel-trailer-ab/from-scratch/index.html`. The grow is from `drawPile` lines 266-270 (size 30 + 3600 x easeIn3, a 0.35 rad turn unwinding). The fall is from `drawTitle` lines 357-360 (spring 170/19, a 0.4 rad turn unwinding). The shape is `plusPath` (arms 0.31 of the size). The trailer cut on the one frame where the + filled the screen. The solid hold is the only addition, so the cut has somewhere to land. On the first frame of the fall the + turns 0.4 rad, which opens the corners at once, exactly as it does in the trailer.
