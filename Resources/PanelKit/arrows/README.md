# Hand Drawn Arrows (panel kit template)

LenoFX "Hand Drawn Arrows 1-7" rebuilt in HyperFrames 0.8.91. One thin tapered pen line, drawn on, held, erased tail to tip. Shapes and easing curves come from LenoFX's `.moti` files; no LenoFX media is used. 1920x1080, transparent, 30 fps.

## Knobs (see example-variables.json)

| Knob | Default | What it does |
|---|---|---|
| shape | 2 | LenoFX arrow 1-7 (1 straight, 2 arc, 3 loop, 4 S-curl, 5 hook, 6 drop-in curve, 7 corkscrew down) |
| tipX, tipY | 62, 40 | Where the tip lands, percent of frame width / height |
| angle | 40 | Direction the head points, degrees clockwise (0 right, 90 down, 180 left, -90 up). As drawn by LenoFX: 1 = 0, 2-4 = 40, 5-7 = 79.3 |
| size | 1 | 1 = LenoFX size (shape 1 is about 600 px long) |
| flip | false | Mirror the curl; the head still points the same way |
| color | #1666ba | Ink color (gold #fcbc04 reads better on dark footage) |
| drawSeconds | 0.75 | Draw-on time. The erase takes two thirds of this |
| hold | 2 | Seconds fully drawn before the erase |
| exit | true | Erase at the end |
| captionSafe | true | On: nothing lands in the bottom 22% of the frame (LinkedIn cuts have burned-in captions). Off: the tip may land anywhere (YouTube videos have no burned-in captions) |

## Speed

Chris, 10/6: draw on twice as fast as LenoFX (0.75 s vs 1.5 s) and erase three times as fast (0.5 s vs 1.5 s). The LenoFX easing curves are unchanged, only compressed. Hold is unchanged.

## Fitting

If the body would cross a frame edge (or the caption zone, when captionSafe is on), the arrow shrinks about its tip so the tip stays on target, down to 45% of the requested size. Past that it slides in, which moves the tip.
