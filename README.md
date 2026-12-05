# AnimeCloud

A native SwiftUI client for discovering, tracking, and watching anime from the Anime Cloud catalog on iPhone and iPad.

[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-0A84FF?logo=apple)](https://developer.apple.com/ios/)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](https://www.swift.org/)
[![Main CI](https://github.com/Lui35/AnimeCloud/actions/workflows/main-ci.yml/badge.svg)](https://github.com/Lui35/AnimeCloud/actions/workflows/main-ci.yml)
[![Latest release](https://img.shields.io/github/v/release/Lui35/AnimeCloud?label=release)](https://github.com/Lui35/AnimeCloud/releases/latest)

## Screenshots

<p align="center">
  <img src="docs/screenshots/home.png" width="23%" alt="AnimeCloud home screen">
  <img src="docs/screenshots/discover.png" width="23%" alt="AnimeCloud discovery catalog">
  <img src="docs/screenshots/details.png" width="23%" alt="AnimeCloud title details">
  <img src="docs/screenshots/schedule.png" width="23%" alt="AnimeCloud weekly schedule">
</p>

## Highlights

- Live home, discovery, weekly schedule, title details, episodes, comments, and playback
- Shared player controls with fullscreen gestures, AirPlay, Picture in Picture in standard mode, and per-episode resume positions
- Optional real-time Anime4K Metal upscaling with all Fast and High Quality presets
- Favorites, Watched, Watch Later, Watching Now, watch history, and legacy-compatible cloud sync
- Episode-level watched state, automatic Up Next handling, replay, and all-caught-up states
- Related series navigation for sequels and prequels
- Optional AniList OAuth sync for library status and highest-watched-episode progress
- Gemini-assisted watch-order research with web sources and saved, on-device watch plans
- Arabic and English content support
- A native SwiftUI codebase using URLSession, AVKit, Metal, SQLite, and CommonCrypto

## Install from LiveContainer Sources

In **LiveContainer → Sources → +**, add:

```text
https://github.com/Lui35/AnimeCloud/releases/latest/download/source.json
```

Or open [Add AnimeCloud to LiveContainer](livecontainer://source?url=https%3A%2F%2Fgithub.com%2FLui35%2FAnimeCloud%2Freleases%2Flatest%2Fdownload%2Fsource.json) on your phone. Confirm the source, then choose Anime Cloud and tap **Install**. Refresh the source to see new published releases.

Each release generates its source metadata from the packaged IPA, including its exact version, build number, download size, and minimum iOS version. The source follows published releases; changes merged into `main` appear after a new release is published.

## Install the unsigned IPA

Each versioned [GitHub Release](https://github.com/Lui35/AnimeCloud/releases) includes:

- `AnimeCloud-vX.Y.Z-unsigned.ipa` — the installable application archive
- `AnimeCloud-vX.Y.Z-unsigned.ipa.sha256` — its SHA-256 checksum

Download the IPA from the latest release and import it into LiveContainer or another compatible sideloading tool. The IPA is intentionally unsigned: its `Payload/AnimeCloud.app` contains no embedded provisioning profile or stale signature, allowing the installation tool to sign it for the target device.

The checksum can be verified on macOS with:

```sh
shasum -a 256 -c AnimeCloud-vX.Y.Z-unsigned.ipa.sha256
```

> The IPA is not an App Store package and cannot be installed directly by tapping it. You are responsible for using an appropriate signing or container solution and complying with Apple’s and the content provider’s terms.

## Build from source

Requirements:

- Xcode 16 or newer
- iOS 17 or newer deployment target
- An Apple Development team when installing directly on a physical device

AnimeCloud vendors its Anime4K Metal package, so no package download is required. Xcode 26 separates the Metal compiler into a downloadable component; install it once if Xcode prompts, or run:

```sh
xcodebuild -downloadComponent MetalToolchain
```

Then:

1. Open `AnimeCloud.xcodeproj` in Xcode.
2. Select the **AnimeCloud** scheme and a compatible iPhone or iPad.
3. Choose your team under **Signing & Capabilities**.
4. Build and run.

No dependency fetch is required; the compatible Anime4K Metal source and notices are kept under `ThirdParty/`.

To produce the same unsigned device archive used by CI:

```sh
Scripts/build-unsigned-ipa.sh
```

The resulting file is written to `Build/Unsigned/AnimeCloud-unsigned.ipa`.

## Rewatch an anime

Open an anime’s **… → Mark all episodes unwatched** action and confirm to clear its watched checkmarks and resume positions. Downloads are kept. A completed library entry moves to Watching Now; favorites keep their category. The action is also available in a downloaded anime. Explicit reset markers prevent old cloud/AniList progress from restoring cleared checkmarks, and linked AniList progress can be reset to zero on the next normal sync.

## Choose episodes to download

The download sheet offers **All episodes** and **Non-filler episodes** presets, each showing the number available. Presets apply to the current episode range and skip completed or active downloads, while allowing failed episodes to be retried. The selection count and filler count stay above the download button. Starting a download opens activity monitoring directly.

## Download activity and missing episodes

**Library → Downloads → Download activity** groups downloads by anime. Series with failures show an error badge and appear first. Open a series for its saved episode ranges, active transfers, failures, and gaps. Filters narrow the list, and **Retry all failed** retries only that series.

Downloaded-anime pages keep placeholders for episodes missing inside the downloaded span, including fillers. **Show full episode list** reveals episodes outside that span. Missing episodes show their actual title/type and a **Download episode** button; failed transfers offer retry. New downloads save the full episode catalog locally, so gaps remain visible offline. Older downloads fill in that metadata when opened online; until then, the app shows the episode information it already knows.

**Download the next episodes** continues after the latest saved episode. Choose a batch size (default 20), toggle fillers, review the episode preview, then download. Already saved or active episodes are skipped, and failures in the next batch can be retried. Downloads always require your confirmation through the button; nothing starts automatically. Offline download/retry controls become available again when connectivity returns.

## Delete an anime’s downloads

In **Downloads**, touch and hold an anime’s cover and choose **Delete all downloads**. The same action is available in the anime’s **…** menu, including its downloaded-anime page. Confirm to remove that series’ saved episodes and cancel its queued/active transfers. Other anime, your library entry, watched flags, and resume positions are kept. If a file cannot be deleted, it stays listed for retry and the other removals continue.

## Export downloaded episodes

Open **Downloads → Export all** to save every completed download, or open an anime and choose **Export all** for that series. An episode’s options menu also has **Export video**. Choose a destination in the Files picker.

Exports contain an **Anime Cloud** folder with one folder per anime and video filenames such as `Series - Episode 1.mp4`. Duplicate names receive a number instead of overwriting another episode. The exported copies remain available after removing downloads from the app, and can be opened from Files in compatible players such as VLC.

Streaming downloads are converted to MP4 when iOS supports it. If conversion fails, the export reports an error and keeps the original downloads intact. Only completed downloads are included; exports need additional free space for the copies.

## Anime4K playback

AnimeCloud can upscale video in real time with Anime4K shaders running on the device's Metal GPU. Open the sparkle menu in the top-right controls to choose **Off**, any **Fast** preset, or any **High Quality** preset. The available presets are A, B, C, A+A, B+B, and C+A in both quality tiers. Selecting **Off** plays the original video with the same controls.

The same menu is available before and during fullscreen playback, so the mode can be changed without leaving fullscreen. Swipe up on the video to enter fullscreen and swipe down in the center to exit. In landscape fullscreen, swipe vertically on the left for playback volume or on the right for brightness. Tap the video to show or hide the controls.

Use the gauge button in the top-left corner to run the device benchmark. It tests all 12 presets at the current display target, pauses playback during the test, and resumes it afterward. The result shows average and worst processing times, recommends the highest-quality preset that can sustain 30 fps with headroom, and provides a **Use Recommended** action.

Run the benchmark on the physical iPhone or iPad you intend to use. A simulator benchmark measures the Mac's GPU and is not representative of performance on the iOS device.

## Watch Plans and Gemini

Open an anime, choose **Related series → Watch order**, then select first-time viewing, story chronology, or main-story viewing. **You → Gemini watch planner** accepts your personal Gemini API key from [Google AI Studio](https://aistudio.google.com/apikey). The key stays in this device's Keychain; it is not included in the IPA or saved in preferences.

Research uses Gemini 3.8 Flash with Google Search and structured output. The request sends only the selected title and related title/year metadata. It does not send your account, library, or watched history to Gemini. Google API usage is charged to your own project and follows Google's data policies. Research requires an internet connection and a project with model and search access. Google Search grounding for Gemini 3.8 Flash is not included in the free tier; a free API key alone does not enable the planner's web research. Check the project's active limits in Google AI Studio. Quotas are project-wide, so another app or key in the same project can consume them.

The app displays the original guide, source citations, and Google's search suggestions. It rejects incomplete or unsourced responses rather than substituting a made-up order. Sources do not guarantee correctness: review the guide, uncertainty, and catalog matches before saving a personal plan. The app does not bulk-generate, share, or automatically cache researched guides.

**Plans** holds the guides you explicitly save, along with local completion choices. Uniquely matched titles can be opened or played; missing or ambiguous matches stay visible and block automatic continuation until you match or explicitly complete them. Optional parts can be included, and watched library titles automatically count as complete unless you choose to rewatch them. Saved progress works offline; new research requires Gemini. **Home** shows the next part of your active plan, and the weekly schedule is available from the calendar button in **Discover**.

## AniList integration

1. Create an AniList API client with `animecloud://anilist-auth` as its redirect URL.
2. In AnimeCloud, open **You → AniList sync**, enter the numeric client ID, and authorize.
3. Connecting downloads existing AniList state, loads episode records for library titles automatically, and uploads merged local statuses and watched progress. You do not need to open each anime. Later local changes synchronize after another download-first merge.

AniList exposes aggregate episode progress, so AnimeCloud sends the highest watched episode while retaining the detailed watched-episode set locally. Favorites remain local. Exact title/year matches are linked automatically; ambiguous matches are skipped. OAuth access tokens are stored in the iOS Keychain.

## Data safety

Cloud synchronization is download-first. The first login for an account is restore-only, preventing an empty local library from replacing an existing cloud backup. Later changes are debounced and merged automatically, including explicit removal tombstones for library and watched-episode state.

## Continuous integration and releases

The `main` branch is protected. Pull requests targeting `main` and pushes to `main` run **Main CI / Build and test**, which builds the app and runs its unit tests on an available iPhone simulator.

Pushing a semantic version tag such as `v1.0.0`, or manually running the release workflow with that tag, builds and validates the unsigned IPA. The workflow uploads the IPA and checksum to the GitHub Release and verifies both assets are present.

## Project structure

```text
AnimeCloud/
├── AI/               Gemini watch-order research
├── Components/       Shared SwiftUI components
├── Design/           Theme and visual system
├── Features/         Home, Discover, Schedule, Library, Profile, Details
├── Infrastructure/   Playback decryption and Anime4K rendering
├── Models/           Domain models
├── Networking/       Legacy API and AniList clients
└── Persistence/      Library and playback state
```

## Home PC enhancement preview

The Windows/NVIDIA companion runs full **Anime4K A+A HQ**, with **Full HD, 2K (1440p) or 4K** output. Pair once using **You → Home PC enhancement → Scan PC QR code**. The app connects automatically after scanning. A **Use Windows hotspot** toggle switches to 192.168.137.1 without losing the home address or pairing; advanced address overrides remain available. **Find best quality** measures PC-to-phone transfer speed and uses A+A HQ render timings to recommend an output with spare capacity. Results stay beside the test and are saved separately for each connection. In the player’s **… Playback settings** menu, choose **Home PC · A+A HQ** to use original phone downloads too, or **Save enhanced copy to phone** for offline viewing with the PC off. Originals remain intact. Recent PC work is reused during the 15-minute idle grace period; otherwise the phone sends only a fresh video link and the PC fetches needed byte ranges directly. Closing or switching stops active PC work; cached files expire after 15 idle minutes. Compatible sources can start without downloading the whole episode.

See [Windows setup, quality settings and storage limits](Companion/README.md). Keep the PC running on the same home network during PC playback and transfers, and the phone app open while saving. Pairing survives normal companion restarts. The terminal lists adapter addresses (press **I** to refresh), including an active hotspot; persistent logs are in **%LOCALAPPDATA%\AnimeCloud\logs**. Direct HTTPS MP4 sources up to 1 GiB are supported; offline HLS conversion depends on iOS. Real-episode 4K performance, long-session audio sync and battery savings need device testing.

## Backend notice

AnimeCloud communicates with the original Anime Cloud servers through a legacy command-based API. Those endpoints are outside this repository’s control and may change or become unavailable without notice. Test account and write operations with non-critical data.

### Playback improvements in v1.16.0

PC episode work now has a **15-minute idle grace period**, including across companion restarts. Exit stops rendering and exports; returning within the grace period reuses cached work. Expired PC episode folders are removed automatically while pairing, logs and phone downloads remain intact. Streaming renders six-second sections on demand and prepares up to three following sections on the PC, redirecting after a seek. AVPlayer controls phone-side buffering.

The anime page's primary button uses the same resume/next-unwatched selection as Home's Continue Watching card. Normal white Play Next buttons use a standard tap; orange filler choices retain their tap/hold alternate actions and the existing preference to swap those actions. A shared **… Playback settings** menu is available in the small player and full screen, including switching to PC rendering at Full HD/2K/4K. Device benchmarks and PC connection testing sit under Tests and setup.

### Contextual player settings (v1.16.1)

**Play on Home PC** uses the saved phone quality in one tap. During PC playback, the three-dot menu offers PC quality, connection testing and switching to original video. During original playback, it offers local Anime4K (Off/Fast/High Quality), the device benchmark and switching to PC. It does not offer the already-active source as a redundant action. Switching sources preserves full screen; explicit original playback bypasses saved enhanced copies. The v1.16.0 companion remains compatible.

### Startup and fullscreen reliability (v1.17.0)

Fixed a compatible AAC audio-tail mismatch that made some episodes scan the entire source before PC playback. Near the end of PC playback (last two minutes), the next selected non-filler episode can prepare metadata and up to 8 MiB of new source ranges in one bounded background slot. It uses no GPU while the current episode plays; the next episode's first section renders when selected. Ordinary close cancels speculative work; advancing can reuse a ready preload. The 15-minute cache grace period remains.

Fullscreen retains a landscape orientation lock through next-episode and original/PC transitions. Temporary view disappearance no longer forces portrait; reopening remembers fullscreen preference and landscape side. Update both phone and companion; pairing remains valid.

### PC transfer recovery (v1.18.0)

Player exit cancels accepted media connections and in-flight PC requests, helping rapid reopening avoid abandoned work. Brief connection errors receive one bounded media retry; total waiting is limited to 30 seconds. Phone stalls/failures now record their position and redacted error in companion.log. Actual Black Clover 42 tail rendering, cached reopening and AVPlayer playback passed; the originally reported physical-phone stop remains unconfirmed. Update both phone and companion for the new diagnostics.

### Intro skipping (v1.18.0)

A manual **Skip intro** button appears during supported openings in the small player and fullscreen, including PC-enhanced and downloaded playback. **AniSkip** provides the first lookup, with **Anime Skip** as a fallback. … → Intro skipping controls visibility and shows timing attribution. Exact anime/episode matching and conservative runtime checks avoid guessing between ambiguous titles or incompatible editions. Missing timings do not delay playback; cached timings can work offline. Timing services receive only public anime metadata, episode numbers and runtime—not video files, source links, pairing data or account tokens.

Anime Skip's [official client documentation](https://github.com/anime-skip/api-client-ts#usage) permits the shared public client ID used by default; it is heavily rate-limited. Builds can override it with an AnimeSkipClientID Info.plist string. AniSkip's [official API client](https://github.com/aniskip/aniskip-extension/blob/main/src/api/aniskip-http-client/aniskip-http-client.ts) documents the MAL/episode/runtime lookup.
