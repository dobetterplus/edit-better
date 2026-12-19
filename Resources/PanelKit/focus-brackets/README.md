# Focus Brackets

**What it's for:** an overlay that points at one spot: four gold corners pop in around it and pulse. It works best on screen recordings (a field, a number, a button). Lifted from **Trailer B** (montage, 20.5-32.9 s), which Chris never approved. It was kept as a template anyway.

**On the timeline:** an overlay clip above the footage, starting when the spot should be called out. It pops in over 0.35 s, pulses (0.6 s per pulse), holds for `hold`, then pops back out in 0.3 s. That is 3.4 s with the defaults. At every size they reach, the corners stay away from the frame edges, and out of the bottom 22% while `captionSafe` is on.

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `x`, `y` | Centre of the spot, % of frame | 46, 38 |
| `width`, `height` | Size of the spot in px (the corners sit just outside it) | 340 x 420 |
| `color` | Corner color | gold `#fcbc04` |
| `thickness` | Line thickness | 8 px (Trailer B) |
| `corner` | Corner arm length | 34 px (Trailer B) |
| `pulses` | Pulses after landing | 2 (Trailer B) |
| `hold` | Seconds it stays after the pulses | 1.5 |
| `exit` | Pop back out at the end | on |
| `captionSafe` | On: the corners stay above the caption zone at every size they reach (LinkedIn cuts). Off: anywhere in the frame (YouTube has no burned-in captions) | on |

**Where the motion comes from:** Trailer B `hyperframes/trailer/compositions/montage.html`. The styling is lines 20-25: square corners sitting 12 px outside the spot. The motion is lines 95-96: in from 1.6x with the fade on back.out(2.5) over 0.35 s, then pulses to 1.06x on sine.inOut. If the spot is near an edge or the caption line, the 1.6x start comes down just enough that nothing crosses it. B cut the brackets with the shot, so the exit (the pop in reverse) is added.

**Brand note:** these point at one thing. Don't stretch them around the whole picture: the trailer brief bans frame borders.
