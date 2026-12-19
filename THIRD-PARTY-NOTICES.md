# Third-party notices

Edit Better's own code is MIT-licensed. The files below were written by others and stay under their own licenses. The MIT license of this repository does not cover them.

Paths are relative to the repository root. Checked 2026-12-19 against each project's official license text.

## JavaScript libraries

| Piece | Version | Source | License | License text in repo |
|---|---|---|---|---|
| GSAP core (`gsap.min.js`, 49 copies, all one file) | 3.14.2 | https://gsap.com, npm `gsap` | GSAP Standard "No Charge" License (Webflow), effective 2025-04-30, https://gsap.com/standard-license | Not copied here. Each file keeps its header comment, which points at https://gsap.com/standard-license. |
| GSAP plugins: SplitText (11 copies), DrawSVGPlugin (10), MorphSVGPlugin (2), MotionPathPlugin (2), CustomEase (2), CustomWiggle (1) | 3.14.2 | https://gsap.com | GSAP Standard "No Charge" License (same as above) | Same as above. |
| three.js (`three.module.min.js`, `three.core.min.js`, 3 copies of each) | 0.181.2 | https://github.com/mrdoob/three.js, npm `three` | MIT | `Resources/PanelKit/3d-card-depth/vendor/LICENSE-three.txt`, `.../3d-plus-hero/vendor/LICENSE-three.txt`, `.../3d-particle-plus/vendor/LICENSE-three.txt` |
| lottie-web SVG player (`lottie_svg.min.js`, 7 copies) | 5.12.2 | https://github.com/airbnb/lottie-web, npm `lottie-web` | MIT (Copyright 2015 Bodymovin) | `LICENSE-lottie-web.md` in each of the 7 `vendor/` folders that hold the player (animated-icon, lt-check-type, lt-email-count, lt-grid-nine, lt-piggy-savings, lt-signature-type, lt-status-check) |

## Icons and animations

| Piece | Version | Source | License | License text in repo |
|---|---|---|---|---|
| Lucide icons (2,118 SVGs plus generated 64 px thumbnails) | lucide-static 1.48.0 | https://github.com/lucide-icons/lucide, npm `lucide-static` | ISC; the icons derived from Feather are also MIT (Copyright 2013-present Cole Bemis) | `Resources/PanelKit/MotionAssets/lucide/LICENSE`; `LICENSE-lucide.txt` in `icon-drop/vendor/` and five `ic-*/vendor/` folders |
| 29 LottieFiles animations (`Resources/PanelKit/MotionAssets/lottie/animations/*.json`, plus 29 generated thumbnails and the `lottie-data.js` wrappers) | n/a (fetched 2026-10-10) | https://lottiefiles.com free animations; per-file page, creator and SHA-256 in `Resources/PanelKit/MotionAssets/lottie/animations/MANIFEST.md` | Lottie Simple License (FL 9.13.21), Copyright 2021 Design Barn Inc., https://lottiefiles.com/page/license | `Resources/PanelKit/MotionAssets/lottie/LICENSE-Lottie-Simple-License.txt` |

## Fonts

| Piece | Version | Source | License | License text in repo |
|---|---|---|---|---|
| Sora (Regular, Medium, Bold, SemiBold, ExtraBold in `Resources/Fonts/`; Bold, SemiBold, ExtraBold in template `assets/fonts/` folders) | not stated in the files | https://github.com/sora-xor/sora-font, Copyright 2019 The Sora Project Authors | SIL Open Font License 1.1 | `Resources/Fonts/OFL.txt`, plus an identical `OFL.txt` beside the fonts in every PanelKit folder that holds Sora. |

Sora counts: 5 files in `Resources/Fonts/`, 105 files in 38 PanelKit template folders (35 each of Bold, SemiBold, ExtraBold, byte-identical to the `Resources/Fonts/` copies). 110 files in all.

## Machine-learning models (`Resources/TeethModels/`)

| Piece | Version | Source | License | License text in repo |
|---|---|---|---|---|
| EdgeTAM, converted to Core ML in parts (`edgetam_*.mlpackage` and `.mlmodelc`) | checkpoint `edgetam.pt` | https://github.com/facebookresearch/EdgeTAM | Apache-2.0 | `Resources/TeethModels/EdgeTAM-LICENSE`. The files are converted, so a "changed" statement belongs with it; `Resources/TeethModels/ATTRIBUTION.txt` describes the conversion. |
| EasyPortrait SegFormer-B0, 1024 px, converted to Core ML (`easyportrait_1024_fp32.mlpackage` and `.mlmodelc`) | segformer_b0_fp_1024 | https://github.com/hukenovs/easyportrait (Kapitanov et al., arXiv:2304.13509) | EasyPortrait public license: a reworking of CC BY-SA 4.0, "not a Creative Commons license" | `Resources/TeethModels/EasyPortrait-LICENSE-en_us.pdf` (byte-identical to the upstream file) |

## Derived from HyperFrames (HeyGen)

| Piece | Version | Source | License | License text in repo |
|---|---|---|---|---|
| `Resources/ClaudePanel/guides/*.md` (copied from the HyperFrames skill) and `Resources/MotionTemplate/` seed files (`hyperframes.json`, `package.json`, index scaffold from `hyperframes init`) | HyperFrames 0.8.123 | https://github.com/heygen-com/hyperframes, npm `hyperframes` | Apache-2.0 | `Resources/ClaudePanel/guides/LICENSE-hyperframes.txt` and `Resources/MotionTemplate/LICENSE-hyperframes.txt`. The HyperFrames runtime itself is not bundled; `tools/install-titles.sh` installs it from npm. |

## Pictures

The stand-in pictures in `Resources/PanelKit/thumb-strip/assets/img/` and `Resources/PanelKit/tile-wall/assets/img/`, and all title posters, were made for Edit Better and are covered by its MIT license.

## Notes on each license

- **GSAP.** The grant covers "use, reproduce, display, and implement" GSAP Products for Permitted Uses, which include any website, web application or digital interface. It restricts use in tools that let users build visual animations without code and compete with Webflow, and forbids removing proprietary notices. The header comment in each file must stay intact. If you build on Edit Better, read the GSAP license for your own use.
- **Lottie Simple License.** Any distribution of the files "must contain (and be subject to) the same terms and conditions of this license." Modified files (recolors) are derivative works under the same terms. Attribution of creators is optional.
- **OFL 1.1.** The fonts may be bundled with software. The copyright line and license text must travel with them, and the fonts may not be sold on their own.
- **EdgeTAM / Apache-2.0.** Keep the license text and a notice of changes.
- **EasyPortrait.** Its Section 3(b) requires adapted material to carry the same license elements or a BY-SA-compatible license. The converted model files here stay under the EasyPortrait license, not MIT.
- **MIT and ISC pieces.** Keep the copyright line and permission text with each copy.
