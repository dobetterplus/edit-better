# Icon Drop

**What it's for:** a row of one to five icons that fall in from above the frame, draw their gold lines on the way down, squash as they land on a gold line, fill with blue and give one happy hop. Uses Lucide icons (ISC license). Converted from the motion add-ons example `ic-draw-fill-bounce`.

**On the timeline:** an overlay clip above the footage. With three icons it settles about 3.4 s in, holds perfectly still for `hold`, then the icons spring up and out the top. About 6.3 s with the defaults. Three-piece: you can stretch the still middle without a new render.

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `icons` | Names separated by `\|`, left to right, 1 to 5 of: shield-check, heart-pulse, calendar-check, mail-check, file-check, badge-check, piggy-bank, clock, circle-check | shield-check\|heart-pulse\|calendar-check |
| `lineColor`, `fillColor` | Icon lines and fill | gold, bright blue |
| `ground`, `groundColor` | The line they land on | on, gold |
| `size` | Icon size (shrinks to fit when there are many) | 250 |
| `y` | Where they land, % of frame height (75 puts them just above the captions, below the face) | 75 |
| `hop` | The hop after landing (part of the intro) | on |
| `hold` | Seconds it stays still after it settles | 2 |
| `exit` | Spring away at the end | on |
| `captionSafe` | On: the landing line stays above the caption zone | on |

The example's hop happened in the middle; here it comes right after landing so the hold is still.
