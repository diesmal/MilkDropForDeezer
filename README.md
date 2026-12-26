# MilkDrop for Deezer

A small tweak that adds full-screen [MilkDrop](https://en.wikipedia.org/wiki/MilkDrop) visuals to the Deezer iOS app. It reacts to the music Deezer is playing, on speakers or headphones, without using the microphone.

> [!IMPORTANT]
> This is an unofficial project, not affiliated with or endorsed by Deezer. It contains no Deezer code and no app downloads: you need your own decrypted IPA and your own Deezer account. It does not unlock paid features, block ads, or save or download music.

| | |
|---|---|
| ![Visuals with the control bar](docs/screenshot-1.png) | ![Colorful preset](docs/screenshot-2.png) |
| ![Waveform preset](docs/screenshot-3.png) | ![Particle preset](docs/screenshot-4.png) |

<sub>Captured in the iOS Simulator with a test sound and a placeholder song. The simulator is much slower than a phone, so ignore the fps shown.</sub>

## Features

- 245 presets, rendered by [Butterchurn](https://github.com/jberg/butterchurn) and bundled for offline use
- Previous, play/pause and next buttons, with the current song and cover
- Shows the new song briefly when the track changes
- Up to 120 fps on ProMotion screens, 30 fps in Low Power Mode
- Prepares the next preset in the background so switching is smooth

## Usage

Open the full-screen player and tap the round waveform button. Drag the button if it covers something.

The picture is always landscape: turn the phone sideways with its top pointing right.

| Action | Result |
|---|---|
| Tap | Show or hide the controls |
| Swipe left or right (phone sideways) | Next or previous preset |
| Tap the fps number | Switch between 60 fps and the screen's maximum |
| Tap **X** | Close |

Presets also change every 30 seconds. Many of them move a little on every frame, so they run faster at 120 fps. Use 60 if that feels too quick.

## Build on a Mac

You need Xcode, a **decrypted** Deezer IPA, and [cyan](https://github.com/asdfzxcvbn/pyzule-rw):

```bash
brew install ldid pipx
pipx install https://github.com/asdfzxcvbn/pyzule-rw/archive/refs/tags/v1.4.4.zip
./build-ipa.sh /path/to/Deezer.ipa
```

The patched IPA is written to `packages/`. It is **not signed**: install it with the sideloading or signing tool you normally use. Your original IPA is not changed.

To build only the tweak, run `./build.sh`. It creates `DZMilk.dylib` and `DZMilk.bundle` in `build/`.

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

Tested with Deezer 11.29.0 on an iPhone 15 Pro Max. Other versions may work, but a Deezer update can break the tweak at any time.

In a 2-minute test at 2436×1125, 18 of 22 preset changes stayed at 110 fps or above. The 4 heaviest dropped to about 50 fps while two presets were blending.

**Known limits**

- Push notifications, widgets, Siri and Sign in with Apple do not work in the re-signed app. CarPlay probably does not either.
- App extensions are removed, because they need Deezer's own app group.
- The visuals cannot react while casting, as the sound is not played on the phone.
- Radio and podcasts are untested.

## How it works

- **Sound:** Deezer plays through `AVAudioEngine`. The tweak listens on its output and keeps under a second of sound in memory for drawing.
- **Picture:** Butterchurn runs in a `WKWebView` and draws with WebGL.
- **Controls:** the buttons call the same handlers Deezer registers for the lock screen.
- **Sideloading:** calls that need Deezer's keychain group, app group or Siri entitlement are redirected or stubbed so the re-signed app can start.

Some of this relies on private iOS APIs, so it is not suitable for the App Store.

**Troubleshooting:** the tweak logs to `Library/Caches/dzmilk.log` in the app's data. It contains preset names, frame rates and errors, but no account details or song titles. To measure performance, launch the app with the environment variable `DZMILK_BENCH=1`: the visualizer opens by itself and changes preset every 5 seconds.

## License

The code in this repository is under the [MIT License](LICENSE). Butterchurn and its preset packs are also MIT licensed, © Jordan Berg; see [NOTICE](NOTICE). These licenses do not cover the Deezer app. Modifying it may break Deezer's terms of use, and you are responsible for how you use this project.

## Credits

- [Ryan Geiss](https://www.geisswerks.com/milkdrop/) for MilkDrop
- [Jordan Berg](https://github.com/jberg) for Butterchurn
- The MilkDrop community for the presets
- [cyan](https://github.com/asdfzxcvbn/pyzule-rw) for IPA patching

Deezer is a trademark of its owner, used here only to say which app this works with.
