# Plus Stamp

**What it's for:** an overlay. A gold "+" pops in with a spin and settles, used as punctuation: a bullet marker, a "done" ping, or a section beat. Lifted from Trailer A v6 (the + spinning into the "+ tag" slab at about 23.0 s, and landing beside "Real" at about 20.9 s).

**On the timeline:** an overlay clip on a track above the footage, starting where the + should land. It lands in about 1.1 s, holds for `hold`, then shrinks away in 0.3 s. That is 3.4 s with the defaults. It stays away from the frame edges, even at its spring overshoot, and out of the bottom 22% while `captionSafe` is on.

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `x`, `y` | Where it lands, % of frame (y is held above the caption zone) | 72, 34 |
| `size` | Size in px. Trailer A: 50 in the slab, 160 beside a word | 160 |
| `spin` | Turns it spins while landing | 0.5 (Trailer A) |
| `color` | Plus color | gold `#fcbc04` |
| `hold` | Seconds it stays after landing | 2 |
| `exit` | Shrink away at the end | on |
| `captionSafe` | On: the + lands above the caption zone (LinkedIn cuts have burned-in captions). Off: anywhere in the frame (YouTube has none) | on |

**Where the motion comes from:** `from-scratch/index.html` lines 425-426: spring(200, 13) drives both the size and the turn (half a turn unwinding). The trailer never shows the stamp leaving. The exit is the one added move: it accelerates down to nothing with another quarter turn, using the same easeIn3 as the trailer's swells.
