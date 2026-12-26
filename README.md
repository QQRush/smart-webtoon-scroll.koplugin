# Smart Webtoon Scroll for KOReader

<p align="center">
  <img src="Immagine%20ChatGPT%2030%20set%202026,%2010_43_24.png" alt="Smart Webtoon Scroll overview" width="100%">
</p>

A lightweight KOReader plugin for reading **vertical webtoons in CBZ/CBR archives**, especially on e-ink devices.

[![Buy Me a Coffee](https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20coffee&emoji=%E2%98%95&slug=qqrush&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000)](https://buymeacoffee.com/qqrush)

Smart Webtoon Scroll treats the images in an archive as one continuous vertical strip. Instead of advancing by a rigid screen-sized step, it searches near the next screen boundary for white or black separator bands and tries to start the next screen just after a clean boundary. The aim is to reduce awkward cuts through artwork and dialogue while keeping image analysis lightweight.

## 🎬 See it in action

▶️ **[Watch Smart Webtoon Scroll in action on YouTube Shorts](https://www.youtube.com/shorts/S9LCgv_EFD0)**

## Current version

**[v0.3.2 — Single-panel side crop](https://github.com/QQRush/smart-webtoon-scroll.koplugin/releases/tag/v0.3.2)**

Download the latest packaged build from [GitHub Releases](https://github.com/QQRush/smart-webtoon-scroll.koplugin/releases).

## Features

- **Continuous vertical strip** — consecutive CBZ/CBR images are laid out as one long webtoon.
- **Smart separator snapping** — searches for horizontal white or black blank bands near the expected screen boundary.
- **Panel-friendly navigation** — tries to avoid cutting through panels and dialogue; very tall content may still need to be split.
- **Fit-to-Height** — can slightly reduce a section when a nearby safe boundary would otherwise fall just below the screen.
- **Single-panel side crop** — when one complete panel is visible, detects empty side margins and enlarges the panel (up to 18% by default).
- **Adaptive full-screen background** — fills the viewport, including margins, with a matching black or white background.
- **Symmetric sidebar** — optional side space for wider screens; the available reading area remains centered.
- **Configurable render preload** — prepares upcoming pages in advance for smoother navigation.
- **Cross-image continuity** — content can continue naturally across physical images inside the same archive.
- **Chapter navigation** — moving past the final screen can open the next chapter; moving backward from the first screen can return to the previous chapter's final screen.
- **Visual debug overlay** — displays detected separators, the planned next jump, Fit-to-Height state and crop information.
- **Device presets** — quickly apply settings tuned for three common e-ink screen formats.
- **Compact settings** — settings are grouped into Detection, Navigation, and Performance & layout.

## Device presets

Open **KOReader menu → Smart Webtoon Scroll → Preset**.

| Preset | Sidebar | Search range | Max Fit reduction | Preload pages | Top margin |
| --- | ---: | ---: | ---: | ---: | ---: |
| **BOOX Palma 2 Pro** | Off | 40% | 15% | 2 | 5 px |
| **Kobo Libra Colour / BOOX Go 7** | 10% | 40% | 30% | 2 | 3 px |
| **Kobo Clara Colour** | 10% | 40% | 15% | 1 | 3 px |

Presets are starting points, not device restrictions. You can change any value afterward in **Scroll settings**.

## How it works

Each image is scaled to the reading width and positioned in a virtual vertical strip. On a page turn, the plugin estimates the next screen position, searches within the configured range, and chooses a nearby white or black separator when a suitable one is found.

The plugin **does not perform full panel or dialogue recognition**. It uses lightweight horizontal blank-band analysis instead. If no suitable separator is available, long artwork is split using the configured overlap.

Fit-to-Height is deliberately limited: it only reduces content within the maximum reduction configured by the user. Single-panel side cropping is applied only when the plugin detects one complete panel on screen and enough empty space at its sides; it is not combined with Fit-to-Height.

## Installation

1. Download the ZIP from [GitHub Releases](https://github.com/QQRush/smart-webtoon-scroll.koplugin/releases).
2. Extract it into KOReader's `plugins` directory. The plugin folder should be named `smartwebtoonscroll.koplugin`.
3. If upgrading, replace the existing `smartwebtoonscroll.koplugin` folder with the new one.
4. Restart KOReader.
5. Open a fixed-layout CBZ/CBR and enable **Smart Webtoon Scroll** from the KOReader menu.

Expected folder layout:

```text
koreader/
└── plugins/
    └── smartwebtoonscroll.koplugin/
        ├── _meta.lua
        └── main.lua
```

## Main menu

From **KOReader menu → Smart Webtoon Scroll**:

- **Preset** — apply one of the three device profiles.
- **Enable continuous strip** — turn Smart Webtoon Scroll on or off.
- **Fit slightly oversized content to height** — toggle Fit-to-Height.
- **Crop empty sides of single panels** — toggle single-panel enlargement.
- **Visual debug** — show or hide the diagnostic overlay.
- **Sidebar** — enable or disable the symmetric sidebar.
- **Next smart screen / Previous smart screen** — navigate using the plugin's calculated screen boundaries.
- **Scroll settings** — open the Detection, Navigation, or Performance & layout settings.
- **Reset at current CBZ image** — rebuild the strip position from the current archive image.

## Settings

| Group | Setting | Purpose |
| --- | --- | --- |
| Detection | Search range (%) | Search distance around the expected screen boundary. |
| Detection | Min separator (px) | Minimum height of a blank band to count as a separator. |
| Detection | White threshold | Brightness threshold used for white separator detection. |
| Navigation | Panel overlap (%) | Overlap used when long artwork must be split. |
| Navigation | Max Fit reduction (%) | Maximum amount by which Fit-to-Height may shrink content. |
| Performance & layout | Preload pages | Number of upcoming pages to prepare in advance. |
| Performance & layout | Sidebar width (%) | Total reserved side width, split equally between left and right. |
| Performance & layout | Top margin (px) | Small blank margin kept above artwork after a jump. |

## Visual debug

Visual debug is off by default. Enable it from the plugin menu when troubleshooting a webtoon or tuning settings.

The overlay can show:

- Detected separator positions on the current screen.
- The predicted destination of the next screen and its jump type.
- Whether Fit-to-Height is active and its reduction.
- Whether single-panel cropping was applied, including the crop outline or the reason cropping was skipped.

The overlay is intended for diagnosis; turn it off during normal reading.

## What's new in v0.3.2

- Added **single-panel side cropping**: when one complete panel is on screen, empty side margins can be cropped to enlarge it by up to 18% (enabled by default).
- Expanded Visual debug with crop boundaries, zoom information, and reasons why cropping was not applied.
- Added the **Preset** menu with BOOX Palma 2 Pro, Kobo Libra Colour / BOOX Go 7, and Kobo Clara Colour profiles.

## Previous updates

### v0.3.1

- Fixed thin artwork at the top of a panel (such as balloon tips and hair) being mistaken for blank space.
- Previous navigation now restores the exact screen you came from, including its Fit-to-Height state.
- Added Visual debug for detected separators, the next jump, and Fit state.
- Added the **Top margin (px)** setting.

### v0.3

- Improved separator search and added jump-to behavior.
- Improved Previous navigation by remembering earlier screen positions.

## Notes and limitations

- Designed primarily for **fixed-layout vertical webtoons in CBZ/CBR archives**.
- It does not recognize panel contents, characters, or dialogue; it looks for horizontal white/black blank bands.
- Results depend on each webtoon's artwork, separator style, image dimensions, and background texture. Noisy or speckled backgrounds may produce fewer detected separators.
- Some panels will still be split when no suitable separator exists within the search range.
- The plugin is designed to keep processing lightweight for KOReader and e-ink devices.

## Support the project

If you enjoy using Smart Webtoon Scroll, consider [buying me a coffee](https://buymeacoffee.com/qqrush). Your support helps fund development, testing, bug fixes, and future improvements. Every contribution is appreciated — thank you! ❤️

[![Buy Me a Coffee](https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20coffee&emoji=%E2%98%95&slug=qqrush&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000)](https://buymeacoffee.com/qqrush)

## Credits

Smart Webtoon Scroll grew from experiments with continuous webtoon reading in KOReader and incorporates integration/rendering ideas inspired by **Webtoon Helper 2.2.4**.

Feedback, reproducible examples, and bug reports are welcome: [open an issue on GitHub](https://github.com/QQRush/smart-webtoon-scroll.koplugin/issues).
