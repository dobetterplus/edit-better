# Motion template

The starting folder Edit Better copies when the Claude panel builds a new animated title from scratch. It is the
sample project HyperFrames 0.8.123 creates (`hyperframes init sample`), with three changes:

- `index.html` is a one-title sample with two knobs (`title` and `color`) that draws inside the `#eb-stage` box and
  reads the frame size from `window.__eb`, the same way the titles in `Resources/PanelKit` do
  (see `Resources/PanelKit/VENDOR.md`, "Stage contract").
- `vendor/gsap.min.js` is a local copy of GSAP 3.14.2, so a title never loads anything from the web while it renders.
- `eb-hf-preload.mjs` is loaded into the Node processes HyperFrames starts. It keeps them on the one local port
  Edit Better assigned and drives the browser over a pipe. It is never copied into a title's folder.

`package.json` keeps the sample's `npx` scripts for reference. The app doesn't run them.

HyperFrames is licensed under Apache-2.0 (`LICENSE-hyperframes.txt`). GSAP has its own license; see
`THIRD-PARTY-NOTICES.md` at the top of this repository.
