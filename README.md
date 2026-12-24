<img src="docs/icon.png" width="160" alt="ClipGrade icon: a colour ring around a landscape, grey on the left and graded on the right">

# ClipGrade

A lightweight native macOS media browser + colour grader for drone footage.

This work has not been authorized, sponsored, or otherwise approved by DJI. DJI and its product names
are trademarks of DJI, used here only to say which footage ClipGrade works with.

- **Browse**: folder sidebar, thumbnail grid with hover-scrub, graded thumbnails, metadata.
  A yellow label marks 10-bit D-Cinelike clips. DJI does not write the profile in the file, so this goes
  by 10-bit `DJI_` videos that are not HDR; 10-bit D-Log clips get the label too.
- **Grade live**: LUT + Exposure/Contrast/Highlights/Shadows/Whites/Blacks/Temperature/Tint/
  Vibrance/Saturation, applied on the GPU to the playing 4K video. Split-screen before/after.
- **Crop & trim** (C): drag handles on the picture (free or locked to 16:9, 21:9, 32:9, 4:3, 1:1,
  4:5, 9:16, or the source shape), and yellow handles on a filmstrip for the length. Pixel sizes
  and timecodes can be typed. Nothing touches the original; every render uses the crop and trim.
- **Go**: renders the graded master (HEVC 10-bit, full res) into `graded/` next to the clip.
- **Export**: presets (ProRes 422 HQ, H.264, HEVC 1080p, Lightweight Web AV1+H.264+poster,
  Ultra-light 720p, Web Banner 32:9, Vertical 9:16, GIF) with trim, speed and crop. Banner and
  Vertical cut their fixed shape out of your crop.

Every grade is baked into one 64³ cube that both the preview and the export use, so the
render matches the preview (verified: ≤0.5 of an 8-bit level at p99).

## Why I built it

I wanted a lightweight way to grade my 10-bit D-Cinelike drone footage. DaVinci Resolve is great
software, but far more than I need for browsing a folder of clips, giving them a look and exporting
them. I also tried Kyno and liked how it works, but its updates have become rare. So I built my own app
with [Claude Code](https://claude.com/claude-code), around exactly that workflow.

## Requirements

| | To run the built app | To build it |
|---|---|---|
| Mac | Apple silicon (M1 or later) | Apple silicon |
| macOS | **27.2 or later** for a build made on macOS 27 | 15 or later |
| Software | nothing else, ffmpeg is inside the app | Xcode Command Line Tools with Swift 6, and `brew install ffmpeg` |

ClipGrade's own code needs macOS 15. The built app needs more because it contains Homebrew's ffmpeg
libraries, which only run on the macOS version they were made for or later. `build.sh` looks that
version up and records it in the app, so on an older Mac, build ClipGrade there instead of copying the
app over. Only macOS 27 has been tested. Intel Macs are not supported.

## Install

    ./build.sh install               # builds and installs /Applications/ClipGrade.app (no sudo for admins)

The installed app is self-contained: ffmpeg and its libraries are inside it (`Contents/Helpers`,
`Contents/Frameworks`). It is not notarized by Apple, so macOS blocks a copy downloaded from the
internet until you allow it in System Settings ▸ Privacy & Security. See License below before passing
the built app on.

Open clips or folders with File ▸ Open Folder, by dropping them on the window or Dock icon, or with
Finder's Open With.

## Engines

- Preview: AVFoundation (hardware decode) → Core Image on Metal → display, every frame.
- Export (default): AVFoundation decode → Core Image/Metal grade, crop, Lanczos scale →
  10-bit frames piped into ffmpeg, which only encodes (VideoToolbox HEVC/H.264/ProRes on the
  media engines; SVT-AV1/x264 on all CPU cores). Settings can switch to the pure-ffmpeg
  CPU path (`lut3d`), which gives the same result, usually slower.
- ProRes uses the ProRes hardware when the Mac has it, and Apple's software encoder when it does not.

## Finetune for your Mac

The default render settings were measured on an M5 Max. On another Mac, open Settings and press
**Finetune for This Mac**. ClipGrade renders a generated 4K clip in different ways (GPU or CPU grading,
fast HEVC encoding on or off, 1 to 4 renders at once), shows the speeds and keeps the fastest settings
for that Mac. A setting only changes if it is more than 5% faster. The look, size and bitrate of your
renders stay the same. It takes about half a minute on an M5 Max, longer on slower Macs, and needs
3 GB of free disk space. **Restore Defaults** goes back to the original settings.

## Keys

Space play/pause · ←/→/↑/↓ move through clips · C crop & trim (Return or Esc to finish) ·
I / O start / end at this frame · X clear trim ·
, / . step frame · \ cycle Graded/Split/Original · ⌘↩ Go · ⌘E Export ·
⌥⌘C / ⌥⌘V copy/paste grade · ⌥⌘R reset sliders · ⌘O open folder

## Data

- Grades, trims and framing: `.clipgrade.json` in each media folder.
- LUTs: `<folder>/luts`, `~/Library/Application Support/ClipGrade/LUTs`, built-ins.
- Thumbnail cache: `~/Library/Caches/ClipGrade`.

## Built-in LUTs

| Footage | LUT |
|---|---|
| D-Cinelike | `DCinelike_to_Rec709` (neutral), `Look_*`, `Blockbuster_DCinelike*` |
| D-Log M (Mini 4/5 Pro, Air 3/3S, Mavic 3/4 Pro, Flip, Avata 2/360, O4) | `DLogM_to_Rec709` |
| D-Log (Mavic 3, Mavic 4 Pro) | `DLog_to_Rec709` |
| D-Log / D-Gamut (Zenmuse X5S, X7, X9) | `DLog_DGamut_to_Rec709` |
| Normal | `Blockbuster_Normal*` |

DJI's own LUTs may not be redistributed, so they are not included: get them with Grade ▸ Download
DJI's Own LUTs…, then Grade ▸ Import LUT…. Sources and licences:
[Resources/LUTs/LICENSES.md](Resources/LUTs/LICENSES.md).

## Self-tests

    B=.build/app/ClipGrade.app/Contents/MacOS/ClipGrade
    $B --selftest luts                                      # every built-in LUT loads and is sane
    $B --selftest finetune                                  # finetuner; changes no settings
    $B --selftest names                                     # no two renders share a file
    $B --selftest dcinelike                                 # which clips get the D-Cinelike label
    $B --selftest crop-math                                 # crop geometry, timecode, old sidecars
    $B --selftest orientation <clip> <lutDir> <outDir>      # screen and renders are the right way up
    $B --selftest crop-export <clip> <lutDir> <outDir>      # trims frame-exact, crops pixel-exact
    $B --selftest parity      <clip> <lutDir> <outDir>      # preview vs ffmpeg
    $B --selftest gpu         <clip> <lutDir> <outDir>      # GPU vs CPU speed + parity
    $B --selftest export-gpu  <clip> <lutDir> <outDir>      # every preset (CROP=w:h:x:y to crop)

`-demoScript` (see `DebugSnapshot.swift`) drives the real UI with mouse and key events and saves
screenshots.

## License

Copyright (C) 2026 mrtnrey

ClipGrade is free software: you can redistribute it and/or modify it under the terms of the GNU
Affero General Public License as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. It comes with no warranty. See [LICENSE](LICENSE).

This repository holds ClipGrade's own source only. `build.sh` copies your local ffmpeg into the app,
usually a GPL build with x264, x265 and other libraries. Anyone who distributes the built app must
also meet those licences: include their texts and offer the matching source code.

Most built-in LUTs are generated by `Tools/make_luts.py`; the `Blockbuster_*` LUTs are CC0 work by
DJI ISAAC RC / IRCGraphic. See [Resources/LUTs/LICENSES.md](Resources/LUTs/LICENSES.md).
