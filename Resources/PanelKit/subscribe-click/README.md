# Subscribe Click

A see-through YouTube end card: a row of square buttons (Like, Bell, Subscribe) pops in at the bottom centre of the frame, a white arrow cursor rises from below the frame and clicks each one, and each button flips to its clicked state. Subscribe turns into "+ Subscribed".

- **Look:** Trailer A v6's approved subscribe button and cursor click (`edits/channel-trailer-ab/from-scratch/index.html` lines 596-625): square button, Sora Bold, white arrow cursor with a navy edge; on the click the colours flip, an outline appears and a "+" lands before the label. Like and Bell use the same square button with an icon (the thumb pumps up, the bell rings). **No gold** (Chris, 10/6: it disappears into the yellow in the Pollock behind him) and no YouTube red.
- **Rhythm and path:** measured frame by frame from the two cursor clips on Chris's drive (`neon-subscribe-element.mov`, `creative-subscribe-and-like-lower-thirds.mov`): the cursor rises straight up from below the frame and slows as it lands, about 0.2 s press down, short hold, about 0.25 s back up, short hop to the next button, clicks 1 s apart, then it drops straight back down out of frame. Reference only: none of their media is used.
- **Captions:** Chris's YouTube cuts have no burned-in captions, so by default the row sits at the bottom. For a cut that does have captions (LinkedIn), turn on `captionSafe`: the row moves up out of the bottom 22%, the cursor comes in from the nearer side edge instead of from below, and it fades as it drops away after the last click, so nothing crosses the caption zone.

1920x1080, transparent, HyperFrames 0.8.91. Defaults are in `example-variables.json`.

## Knobs

| Knob | What it does | Default |
|---|---|---|
| `buttons` | Which buttons, in click order: any of `like`, `bell`, `subscribe` (commas). | `like, bell, subscribe` |
| `position` | Where the row sits: percent of frame height to the row's middle. 85 = bottom of frame (the lowest it goes; keeps the row inside the title-safe edge). With `captionSafe` on, about 70 is the lowest. | `85` |
| `side` | `left`, `center` or `right`. | `center` |
| `clickTimes` | Seconds from the start of the overlay, one per button, comma separated, so each click lands on Chris's word. Empty = 1.5 s, then 1 s apart. Clicks closer than 1 s get a quicker cursor; 0.45 s apart is the minimum; the first click is never before 0.6 s. | empty |
| `fill` | Button color before the click. | `#a2c2e3` |
| `ink` | Icon and text color before the click. | `#08488f` |
| `clickedFill` | Button color after the click. | `#08488f` |
| `clickedInk` | Icon, text, outline and "+" color after the click. | `#a2c2e3` |
| `hold` | Seconds the buttons stay up after the last click (0.75 minimum). | `2.5` |
| `exit` | Pop out at the end (`false` = it just ends, buttons still up). | `true` |
| `captionSafe` | Keep everything out of the bottom 22% for burned-in captions (LinkedIn cuts). Off for YouTube. | `false` |
| `subscribedLabel` | Subscribe button text after the click. Long text shrinks to fit. | `Subscribed` |

## Color presets (Chris picked Light to Navy, 10/6)

Light blue `#a2c2e3` is a 60% tint of DoBetter bright blue `#1666ba`, checked on Chris's footage against the Pollock, his navy shirt and the white wall.

| Scheme | `fill` | `ink` | `clickedFill` | `clickedInk` |
|---|---|---|---|---|
| Navy to Light | `#08488f` | `#a2c2e3` | `#a2c2e3` | `#08488f` |
| **Light to Navy (default)** | `#a2c2e3` | `#08488f` | `#08488f` | `#a2c2e3` |
| Blue to Navy | `#1666ba` | `#ffffff` | `#08488f` | `#a2c2e3` |

## On a timeline

The click time is the instant a button flips. To land a click on a word, put the overlay on a track above Chris's clip and set `clickTimes` to (word time minus overlay start). Give the overlay at least about 0.9 s before the first click so the buttons can pop in and the cursor can travel. Length = last click + `hold` + about 0.5 s for the exit (with defaults: 6.5 s).

## Check and render

```
npx --yes hyperframes@0.8.91 check
npx --yes hyperframes@0.8.91 render . --format mov --fps 30 --variables '{"side":"right"}' --output out.mov
```
