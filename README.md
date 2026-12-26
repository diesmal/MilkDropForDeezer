# MilkDrop for Deezer

A small tweak that adds full-screen [MilkDrop](https://en.wikipedia.org/wiki/MilkDrop) visuals to the Deezer app on iPhone and Apple TV. It reacts to the music Deezer is playing, without using the microphone.

> [!IMPORTANT]
> This is an unofficial project, not affiliated with or endorsed by Deezer. It contains no Deezer code and no app downloads: you need your own decrypted IPA and your own Deezer account. It does not unlock paid features, block ads, or save or download music.

| | |
|---|---|
| ![Visuals with the control bar](docs/screenshot-1.png) | ![Colorful preset](docs/screenshot-2.png) |
| ![Particle preset](docs/screenshot-3.png) | ![Kaleidoscope preset](docs/screenshot-4.png) |

<sub>Captured in the iOS Simulator with a test sound and a placeholder song.</sub>

## Features

- 245 presets, rendered by [Butterchurn](https://github.com/jberg/butterchurn) and bundled for offline use
- Previous, play/pause and next buttons, with the current song and cover
- Shows the new song briefly when the track changes
- iPhone: up to 120 fps on ProMotion screens, 30 fps in Low Power Mode
- Apple TV: native 4K at up to 60 fps on the A15 model (1080p on older ones), lowering the inner detail for heavy presets or when it gets hot, with an optional dim mode for background use and OLED TVs
- Prepares the next preset in the background so switching is smooth

## Usage

### iPhone

Open the full-screen player and tap the round waveform button. Drag the button if it covers something.

The picture is always landscape: turn the phone sideways with its top pointing right.

| Action | Result |
|---|---|
| Tap | Show or hide the controls |
| Swipe left or right (phone sideways) | Next or previous preset |
| Tap **X** | Close |

### Apple TV

Play something, then **hold Play/Pause** on the remote for about a second.

| Remote | Result |
|---|---|
| Left or right | Previous or next preset |
| Press the center | Show the controls, including the moon button for dim mode |
| Play/Pause | Pause or resume the music |
| Back | Close |

On both, presets also change every 30 seconds.

## Build on a Mac

You need Xcode, a **decrypted** Deezer IPA, and [cyan](https://github.com/asdfzxcvbn/pyzule-rw):

```bash
brew install ldid pipx
pipx install https://github.com/asdfzxcvbn/pyzule-rw/archive/refs/tags/v1.4.4.zip
./build-ipa.sh /path/to/Deezer.ipa
```

The script detects whether the IPA is for iPhone or Apple TV. These are two different files, even though they share one App Store page. The patched IPA is written to `packages/`. It is **not signed**: install it with the sideloading or signing tool you normally use. Your original IPA is not changed.

## Build with GitHub Actions

The **Patch Deezer IPA** workflow does the same without a Mac.

1. Make your own **private** copy of this repository. Forks of a public repository are always public, so import or push a copy instead.
2. Provide the IPA in one of two ways:
   - a direct download link, or
   - a **draft** release in your copy with the IPA attached, plus its tag and file name.
3. Open **Actions → Patch Deezer IPA → Run workflow**.
4. Download the result from the new draft release, then delete the draft.

> [!WARNING]
> Never publish a release that contains an IPA, original or patched. It includes Deezer's copyrighted app.

## Compatibility

Tested with Deezer 11.29.0 on an iPhone 15 Pro Max and Deezer 2.2 on an Apple TV 4K (3rd generation). Other versions may work, but a Deezer update can break the tweak at any time.

**Known limits**

- Push notifications, widgets, Siri and Sign in with Apple do not work in the re-signed app. CarPlay probably does not either.
- The visuals cannot react while casting, as the sound is not played on the phone.
- Radio and podcasts are untested.

## How it works

The tweak draws visuals from the sound Deezer is already playing. Nothing is recorded or sent anywhere.

## License

The code in this repository is under the [MIT License](LICENSE). Butterchurn and its preset packs are also MIT licensed, © Jordan Berg; see [NOTICE](NOTICE). These licenses do not cover the Deezer app. Modifying it may break Deezer's terms of use, and you are responsible for how you use this project.

## Credits

- [Ryan Geiss](https://www.geisswerks.com/milkdrop/) for MilkDrop
- [Jordan Berg](https://github.com/jberg) for Butterchurn
- The MilkDrop community for the presets
- [cyan](https://github.com/asdfzxcvbn/pyzule-rw) for IPA patching

Deezer is a trademark of its owner, used here only to say which app this works with.
