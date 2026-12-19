# Tile Wall

**What it's for:** an overlay. Two tilted columns of pictures scroll past each other in opposite directions on one side of the frame. Use it to show "all of this, running" (screens, tools, results). Lifted from Trailer A v6, 51.0-55.0 s (the end card's right side). It sees little use over a talking head, because it covers about half the frame.

**On the timeline:** an overlay clip above the footage. It slides in over about 1.3 s, scrolls for `hold`, then slides back out in 0.5 s. That is 5.8 s with the defaults.

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `images` | Pictures, separated by `\|` (up to 12; they repeat down each column) | the 7 tool screens from Trailer A |
| `side` | right (Trailer A) or left (mirrored; pictures stay unflipped) | right |
| `tilt` | Tilt in degrees | 9.2 (Trailer A: 0.16 rad) |
| `speed` | 1 = Trailer A: one column up at 95 px/s, the other down at 70 px/s | 1 |
| `dim` | Dim the pictures like Trailer A (62% brightness, 80% color) | on |
| `hold` | Seconds it stays after sliding in | 4 |
| `exit` | Slide back out at the end | on |
| `captionSafe` | On: the wall stops at the caption line with a short fade (LinkedIn cuts). Off: full height, as in the trailer (YouTube has no burned-in captions) | on |

**Pictures:** copy them into this template folder first, then give paths like `assets/img/my-shot.jpg`. The renderer only loads files from inside the template folder; a full /Users/... path does not load (tested: that tile came out empty navy). Any size works; each is centre-cropped to fill its 560 x 315 tile. The defaults in `assets/img/` are stills of the seven tool shots, cropped the way the trailer cropped them.

**Where the motion comes from:** `from-scratch/index.html`, `drawEnd` lines 543-569 (tile size, gaps, hard shadow, column offsets, speeds, picture order, dimming, spring(90, 16) slide-in). Changes a see-through layer needed:
- The trailer's navy fade on the wall's inner edge becomes the wall fading out over the same 330 px.
- With `captionSafe` on, the wall stops at the caption line with a 120 px fade, so the bottom 22% stays clear. With it off, it runs full height as in the trailer.
- It slides in from 1150 px instead of 900, so no sliver shows on the first frame (the trailer hid that under its + wipe).
- The trailer never showed the wall leaving. The exit slides it back out (power3.in).
