<img src="docs/banner.png" width="100%" alt="Edit Better">

# Edit Better

A full video editor for the Mac with Claude built in as a second editor. It has a Final Cut-style timeline with a main storyline and connected clips, color grading, face retouching, captions and animated titles. The editing, color, face tools, captions and titles all run on your own Mac.

The Claude panel is optional. Ask for an edit and Claude makes it with the same commands you have, and what it places stays an ordinary clip you can move or delete.

Edit Better was built by one person for his own YouTube and LinkedIn videos and is shared as is. It's version 0.1.

<img src="docs/demo.webp" width="100%" alt="A project playing in Edit Better, with captions, a cross dissolve and the color scopes moving.">

## A closer look

### Log footage to finished color

This is a 6K log clip as it came off the camera, then with a camera LUT, automatic balance and a darker background.

<img src="docs/before-after.jpg" width="100%" alt="The same shot before and after color correction">

### Masks

Masks follow a person, their clothing or the background, and you can add or subtract them. The first picture takes everything behind the person to black, with a drawn mask added so the microphone stays. "Skin and hair" is the person mask with the clothing taken out. These masks use Final Cut Pro's own model, so you need Final Cut on the same Mac.

<img src="docs/masks.jpg" width="100%" alt="Four masks on one shot: background removed, skin and hair, clothing, and background">

### The Claude panel

The request here was "Hey, would you mind taking down the highlight level a little bit, please?" The panel lists each step as Claude works, and Esc stops it.

<img src="docs/claude.jpg" width="100%" alt="Edit Better with the Claude panel open while Claude works on a request">

It finished in 21 seconds. The brightest whites came down from about 97 to 90, on all three pieces of that shot so the cuts still match.

<img src="docs/claude-result.png" width="60%" alt="Claude's reply in the panel, saying what it changed and asking whether to go lower">

### Captions and titles

<table>
<tr>
<td width="50%" valign="top"><strong>Captions and color</strong><br><br><img src="docs/color.jpg" width="100%" alt="Captions over a clip, with color controls"><br><br>The caption lights up each word as it&#39;s spoken. The color controls sit on the right.</td>
<td width="50%" valign="top"><strong>Animated titles</strong><br><br><img src="docs/titles.jpg" width="100%" alt="An animated title list and a picture-in-picture box over a clip"><br><br>Titles sit on the timeline like any other clip.</td>
</tr>
</table>

## What it does

- Cutting: blade, trim, roll and ripple delete, connected clips on lanes above and below the main storyline, compound clips and retiming.
- Picture: Transform and Crop with keyframes, saved camera moves (punch in, push in, pan, snap zoom), picture in picture, split layouts, and cross dissolve, whip and zoom-through transitions.
- Color: color wheels, camera LUTs, Match Color from one clip to another, balance, scopes, and saving a look as a LUT.
- Faces: Whiten Teeth, eye and skin touch-ups, and masks that follow a person. See "Face tools and Final Cut Pro" below.
- Sound: your own sound-effect folders, searchable inside the app, plus crossfades and music that dips under speech.
- Export: MOV or MP4 in H.264, HEVC or ProRes 422 LT, Final Cut XML, and a full-size PNG of any frame (File, then Save Frame as PNG).
- Captions, with nothing extra to install: your Mac transcribes the clip, and you pick from several caption looks, burned in or saved as a file.
- Titles and graphics, with an extra install: 49 animated titles, lower thirds, lists, charts and icon animations that you fill in with your own words. You can save your own to My Titles.
- A Claude panel, if you have Claude Code: type or say what you want and Claude makes the edit with the same commands you have. Everything it places stays an ordinary clip you can move or delete.

Your footage stays where it is. Edit Better points to it. Projects, caches and exports go in an Edit Better Library folder you choose the first time you open the app.

## What you need

- A Mac with Apple silicon (M1 or newer) running macOS 26 or newer.
- About 1.5 GB of free space for the download and the build. The optional titles add about 350 MB, and the optional Whisper upgrade for captions about 3.5 GB.
- An external drive is a good home for the library, because the quick-play copies Edit Better makes of your footage get large.

## Install

You don't need to know how to code. It takes about fifteen minutes, most of it waiting.

1. Check your Mac's version: Apple menu, then About This Mac. You need macOS 26 or newer and a chip that starts with "Apple M".
2. Open Terminal (in Applications, inside the Utilities folder).
3. Paste this line and press Return, then click Install on the box that comes up. It installs Apple's free developer tools, which is how Edit Better gets built on your Mac. Wait for it to finish.

   ```
   xcode-select --install
   ```

4. Paste these lines into Terminal one at a time, pressing Return after each. The first downloads about 200 MB. The third builds the app, which takes four to eight minutes depending on your Mac and prints a lot of text while it works. The last one opens the app.

   ```
   git clone https://github.com/dobetterplus/edit-better.git
   cd edit-better
   ./build.sh --install
   open "/Applications/Edit Better.app"
   ```

Edit Better is now in your Applications folder.

## Captions

Captions work as soon as the app is installed. Edit Better uses the speech recognition built into macOS to listen to a clip and write the words, each one timed. The listening happens on your Mac, so your footage isn't uploaded anywhere. A six-minute clip takes about ten seconds.

If your Mac doesn't have Apple's English speech model yet, macOS downloads it the first time you transcribe. It's about 400 MB, so be online for that first run. Captions are English only for now.

If a name comes out misspelled, open Edit Better, then Captions Vocabulary. Add the name under "Words to expect". If it still comes out wrong, add a line under "Always replace", like `Loomix → Lumix`.

### Optional: the Whisper upgrade

Whisper is a larger speech model you can add later. It listens for the names in your Captions Vocabulary, so brand and product names come out right more often, and it times each word a little more tightly. You'll notice the timing most in the caption looks where each word pops as it's spoken. It's a 3.5 GB download, so give it a good connection. It took about three minutes on a fast one. Once it's installed, Edit Better uses it for every new transcript.

1. Install Homebrew if you don't have it. The one line to paste is at https://brew.sh. Then, in Terminal, paste:

   ```
   brew install uv ffmpeg
   ```

2. Then, from the `edit-better` folder:

   ```
   ./tools/install-captions.sh
   ```

It installs into `~/Library/Application Support/Edit Better/Transcriber`, where Edit Better looks.


## First run

1. Edit Better asks you to choose a home for your library. Pick a folder, and it makes an "Edit Better Library" folder inside. If you pick your Mac's internal drive it warns you that space is limited there, and you can still use it.
2. Choose File, then New Project. Name it and pick a format and frame rate. "Automatic" matches your first video.
3. Choose File, then Import Media, and pick a video. The first time you open files from your Desktop, Documents, Downloads or an external drive, macOS asks whether Edit Better may read that place. Click Allow. If you clicked Don't Allow by mistake, turn it back on in System Settings under Privacy & Security.
4. Drag the clip to the timeline and start cutting. File, then Export, makes the finished movie.

Edit Better asks for the Microphone and Speech Recognition only if you talk to Claude in the panel.

Cutting, color, moves, transitions, sound, captions and export work right after the install above. Titles and the Claude panel each need one more step.

## Optional: titles and graphics

The animated titles are drawn by HyperFrames, a free tool from HeyGen. Edit Better keeps its own copy inside your library, so you install it once per library.

1. Install Homebrew if you don't have it. The one line to paste is at https://brew.sh.
2. In Terminal, paste:

   ```
   brew install node@25 ffmpeg
   ```

3. Then run the installer from the `edit-better` folder. Type the line below with a space after it, drag your Edit Better Library folder from Finder into the Terminal window so its path fills in, and press Return. It downloads about 250 MB.

   ```
   ./tools/install-titles.sh
   ```

Until you do this, the titles show in the browser, and placing one tells you HyperFrames isn't installed in this library.

## Optional: the Claude panel

The panel runs Claude Code, Anthropic's command-line tool, on your own Claude plan. Install Claude Code from https://claude.com/claude-code, run `claude` once in Terminal and sign in. Edit Better finds it in `~/.local/bin`, `/opt/homebrew/bin` or `/usr/local/bin`. Without it, the panel says Claude Code wasn't found and the rest of the app works as usual.

Claude changes your timeline only through Edit Better's own commands, and it saves any media it makes in a "Claude Media" folder inside your library.

## Face tools and Final Cut Pro

Whiten Teeth, the eye and skin touch-ups and the masks that follow a person work best when Final Cut Pro is installed on the same Mac. Edit Better reads Final Cut's person-mask model where it sits inside the Final Cut app. It doesn't copy the model, and the model isn't in this repository. This was tested with Final Cut Pro 13.0.

Without Final Cut:

- Whiten Teeth uses the face models bundled with Edit Better (in `Resources/TeethModels`).
- Eyes and Skin use face points, which is less exact.
- Masks that need Final Cut's model (Person, Foreground, Background, Clothes and All Skin) tell you it wasn't found and leave your clip as it was.

## Your own folders

Under the Edit Better menu:

- LUT Folders: where your camera and look LUTs live.
- Sound Folders: your sound-effect folders. Until you add one, Edit Better looks in a "Sounds" folder inside your library.
- Captions Vocabulary: names and terms the captions should spell your way.

## Update

To get the newest version, open Terminal and paste:

```
cd edit-better && git pull && ./build.sh --install
```

Then quit Edit Better and open it again.

## For developers

Edit Better is a Swift package with no outside code packages. `swift build -c release --product EditBetter` builds the app's program, and `--product eb-mcp` builds the bridge the Claude panel talks through. `./build.sh` alone packages `build/Edit Better.app` without installing it.

`build.sh` signs the app with a local certificate named "Notetaker Local Signing" if you have one, and signs ad hoc if you don't. With ad hoc signing, macOS may ask for folder permissions again after each rebuild. The bundle ID is `com.chriscordon.editbetter`. If you fork the app, change it in `build.sh` and `Info.plist`.

Where things are looked up, and the preference that overrides each (set with `defaults write com.chriscordon.editbetter <name> <path>`):

- Node for titles: `/opt/homebrew/opt/node@25/bin/node`, or `EditBetterNodePath`.
- WhisperX for captions: the Transcriber folder above, or `EditBetterWhisperXPath`. Captions use Whisper when it's found there and the Mac's built-in speech when it isn't. To name one outright, set `EditBetterCaptionsEngine` to `builtin` or `whisper`.
- Claude Code: the three folders above, or `EditBetterClaudePath`.

The title renderer is pinned to HyperFrames 0.8.123 and runs inside `sandbox-exec` with the network off, as do the Whisper caption tools. The built-in captions go through macOS's own speech service (`SpeechAnalyzer`).

To walk a first run without touching your own library or putting a window on screen, launch the built program with a fresh home (`CFFIXED_USER_HOME=<an empty folder>`), `EDITBETTER_BACKGROUND=1`, `EDITBETTER_TEST_FIRSTRUN=<a movie file>`, `EDITBETTER_TEST_FIRSTRUN_LIBRARY=<an empty folder>` and `EDITBETTER_TEST_FIRSTRUN_OUT=<where to export>`. It makes a library and a project, imports the movie, exports it, prints `TESTFIRSTRUN` lines and quits. The other `EDITBETTER_TEST_*` switches in `Sources/EditBetter/main.swift` work the same way.

## License

Edit Better's code is MIT licensed (see `LICENSE`). The pieces written by others keep their own licenses, listed in `THIRD-PARTY-NOTICES.md`: the Sora fonts, GSAP, three.js, lottie-web, the Lucide icons, the LottieFiles animations, the HyperFrames guide pages, and the face models in `Resources/TeethModels`. The MIT license doesn't cover those.

The DoBetter name, logo and app icon (`Resources/AppIcon.icns`) are not covered by the license. Please don't use them in your own releases.
