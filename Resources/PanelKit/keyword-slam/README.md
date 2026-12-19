# Keyword Slam

**What it's for:** an overlay that puts one or two emphasis words on screen hard. Lifted from Trailer A v6, 21.0-22.5 s ("+ Real work."). **The panel uses this only when Chris asks for it**, because big on-screen words fight his captions. Use it for emphasis, never to repeat what he is saying.

**On the timeline:** an overlay clip above the footage. Word 1 slams at 0.1 s, each next word one `beat` later, the line holds, then the whole frame pushes in 10% over 0.6 s and cuts out (Trailer A's exit into its next shot). That is 2.0 s with the defaults ("Real work."). With `captionSafe` on, the text stays above the caption zone even after the push.

**Knobs:**

| Knob | What it does | Default |
|---|---|---|
| `words` | The words; each word slams on its own beat (up to 6) | Real work. |
| `size` | Text size (shrinks on its own to fit) | 250 px (Trailer A) |
| `x`, `y` | Line start and baseline, % of frame | 17.2, 58.3 (Trailer A) |
| `beat` | Seconds between slams | 0.42 (Trailer A) |
| `slam` | How big each word starts | 1.9 (Trailer A) |
| `plus` | Gold + spins in ahead of the first word | on |
| `goldWord` | Colors the key word gold (Trailer A's end-card "real") | off |
| `underline` | Gold underline draws under the key word (Trailer B's underline) | off |
| `keyWord` | Which word is the key word: 1 = first, 0 = last | 0 |
| `textColor`, `accent` | White text, gold accents | `#ffffff`, `#fcbc04` |
| `shadow` | Soft navy shadow so white words read over footage | on |
| `hold` | Seconds from the last slam to the exit | 0.88 (Trailer A) |
| `exit` | Push in and cut (on) or just cut (off) | on |
| `captionSafe` | On: the line stays above the caption zone, even after the push (LinkedIn cuts). Off: it may sit lower (YouTube has no burned-in captions) | on |

**Where the motion comes from:** `from-scratch/index.html`, `drawTitle` lines 337-361: spring(380, 19), 1.9x down to 1x about each word's left baseline, dropping in from 0.24 em above. Sora ExtraBold, tracking -0.02 em, words 0.26 em apart. The gold word is from lines 585-594. The underline is Trailer B `title.html` (0.125 em bar, drawing left to right in 0.3 s). In the trailer the + arrived from the full-frame swell; here it spins in with the trailer's tag-slab spring.

**Entering from past the edge:** at `slam` 1.9, a word near the right side starts bigger than the frame, so the frame edge cuts it off for its first two or three frames, exactly as "work." does in the trailer. That's a feature (Chris, 10/6): it reads as the word coming from behind the camera. The settled line never touches the edges.
