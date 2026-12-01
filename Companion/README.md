# AnimeCloud Home PC — experimental prototype

This companion runs on a Windows PC with an NVIDIA GPU. The iPhone sends an episode source to the PC; the PC downloads it, enhances requested six-second sections with Anime4K, and returns H.264/AAC HLS over encrypted local-network connections. The standard iOS player handles controls, seeking and watch progress. On-phone Anime4K is disabled for PC streams.

The PC can remain off while developing the iOS app. It must be on, connected to the same reachable home network, and running the companion for Windows testing and every PC-enhanced viewing session. Ethernet on the PC is useful; the phone can use Wi-Fi.

## Windows setup

1. Extract the `AnimeCloud-HomePC-Preview.zip` package on the PC, or copy this repository including `Companion` and `ThirdParty` (the shader keeps its existing MIT notice).
2. Install Python 3.11+ from [python.org](https://www.python.org/downloads/windows/) with the Python launcher (`py`).
3. Update the NVIDIA driver. Install a Windows FFmpeg build containing **libplacebo**, **Vulkan**, **h264_nvenc**, **ffprobe**, and **libx264**. The [FFmpeg download page](https://ffmpeg.org/download.html#build-windows) links Windows build providers. Some minimal builds omit libplacebo. Add the build's `bin` directory to your user PATH, or supply `--ffmpeg` and `--ffprobe` absolute paths below.
4. Open `Companion/Start-Companion.cmd`, or in PowerShell open the package's `Companion` directory and run:

   ```powershell
   .\Start-Companion.ps1
   ```

   If your normal script policy blocks it, run this invocation from that directory:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\Start-Companion.ps1
   ```

   This invocation changes the policy for that process only. The launcher creates a local virtual environment and installs the certificate-generation dependency; it does not install FFmpeg or change firewall/router settings.

5. Allow the virtual environment's Python executable through Windows Defender Firewall on **Private networks only** if prompted. If necessary, add an inbound TCP rule for that executable and port **47991**, scoped to the local subnet and Private profile. Do not open router ports.
6. The companion checks for required FFmpeg components and runs a one-second NVIDIA/Anime4K smoke check. Once it prints a pairing link, it opens a private QR pairing page in your browser. Keep the terminal window open and the PC awake. If the browser does not open, open the local pairing.html path printed in the terminal. This check is not a sustained performance benchmark.
7. In the new iPhone build, open **You → Home PC enhancement**, tap **Scan PC QR code**, allow camera access, scan the PC pairing page, then tap **Pair PC**. You can also privately paste the complete pairing link. Pairing verifies and pins the PC's certificate and saves the credentials in the iPhone Keychain. No Windows account login or certificate installation on iOS is needed.
8. Turn on **Use Home PC for streamed episodes**, close settings, and open an episode. The PC first downloads the source, then streams enhanced sections as requested. Downloaded episodes on the phone continue using local playback.

If the wrong network adapter is selected, find the PC's home-network IPv4 address with `ipconfig` and run:

```powershell
.\Start-Companion.ps1 --host 192.168.1.20
```

Explicit FFmpeg paths are also supported:

```powershell
.\Start-Companion.ps1 --ffmpeg 'C:\Tools\ffmpeg\bin\ffmpeg.exe' --ffprobe 'C:\Tools\ffmpeg\bin\ffprobe.exe'
```

The pairing link is private access to this running companion. It changes on every restart. Keep it out of screenshots, chats and logs. Restarting revokes all old credentials; pair the phone again with the new link. **Forget PC** deletes the phone's stored pairing. Stop the companion with Ctrl+C.

## First hardware test

Use a short episode or clip first. Confirm:

- Initial playback, audio sync, and burned-in Arabic subtitles.
- Seek forward into an unprocessed section, then backward. Compare the episode position and saved resume point.
- Watch across several six-second boundaries for gaps or audio drift.
- Switch to **Use original video** using the desktop-computer button, preserving the episode position.
- Close the player and confirm the temporary episode directory is removed; open the next episode.
- Disconnect Wi-Fi or stop the companion and check that original playback remains available.
- Compare picture quality and phone battery/temperature against original video and local Anime4K during a longer session. No performance or battery improvement is measured yet.

## Preview limits

- QR or pasted-link pairing; no Bonjour discovery, Windows tray app, bundled installer, automatic startup, remote Internet access or Wake-on-LAN yet.
- Public **HTTPS direct MP4** sources only, up to **1 GiB** and **4 hours**. No HLS inputs, HTTP source URLs, extra source cookies/headers, DRM or external subtitle tracks. Burned-in subtitles stay in the picture. Unsupported sources offer original playback.
- The complete original file downloads to a temporary PC directory before playback. This keeps the initial prototype's media tools away from arbitrary network URLs and gives seeking a stable local source, at the cost of startup delay. The next transport improvement is a validated range proxy so playback can start before the full download finishes.
- One active episode at a time. Opening a new session replaces the previous session. Requests retain a session for 30 minutes after the last access; long pauses can require reopening playback.
- One fixed Anime4K x2 M shader and a maximum 1920×1080 output box preserving source aspect ratio. No device benchmark, adaptive bitrate, selectable PC presets or 4K output. A six-second section must process fast enough to keep ahead of playback; The startup smoke check passes on an RTX 5070 Ti; sustained playback speed still needs measurement.
- Decoding currently uses the PC CPU; enhancement uses Vulkan on an NVIDIA device and encoding uses NVENC, with an intermediate GPU-to-CPU copy. This is not a zero-copy pipeline.
- Each segment is independently encoded with an HLS discontinuity. Seamless boundaries and long-session audio sync require real-device testing.
- The app keeps a 24-second preferred player buffer. Seeking may wait while the PC generates the target section. The PC segment cache is bounded, and closing/stopping a session removes its temporary files. A crash can leave a temporary directory under the OS temp folder.
- AirPlay to a separate receiver is disabled for PC streams; the receiver cannot access the phone's loopback server. Picture in Picture and background playback need physical-device checks.

## Transport and source restrictions

All phone-to-PC API/media traffic uses TLS with an exact SHA-256 certificate pin established by the private pairing link. Every PC endpoint requires a bearer credential. The iPhone exposes a random-path HTTP media bridge bound to **127.0.0.1 only**, fetching upstream media through the pinned TLS client; credentials and cleartext media are not transmitted across the LAN. The HLS playlist uses relative URLs, with no credentials in media URLs.

Source fetches validate every redirect, reject private/reserved/multicast destination addresses, connect to a checked IP while retaining hostname TLS verification, cap download size/time, and require an MP4 signature. FFmpeg/ffprobe receive a local file, a forced MOV/MP4 demuxer, and a file-only protocol whitelist. They cannot fetch nested network resources through a supplied manifest. No content or credentials are logged by the request handler. This is an authenticated LAN prototype, not an Internet-facing service.

## Development checks

Validated on the development Mac: all 73 iOS simulator tests in the isolated release checkout pass, including certificate-pin rejection, HLS playback across a segment boundary, and forward/backward seeking; all four companion tests and both release-feed tests pass. These transport tests use software scaling. On 2026-12-01, the Windows companion started successfully with Python 3.14, FFmpeg 9.1 (Gyan full build) and an NVIDIA GeForce RTX 5070 Ti. Its one-second Anime4K/Vulkan + NVENC smoke check passed in 1.7 seconds. This includes process startup and is not a sustained throughput measurement. Sustained Windows playback, real catalog source download, physical-iPhone QR scanning/playback and battery savings remain to be tested. The app launch was visually checked; the settings walkthrough was interrupted when the Mac locked.

```sh
python3 -m venv /tmp/animecloud-companion-venv
/tmp/animecloud-companion-venv/bin/pip install -r Companion/requirements.txt
/tmp/animecloud-companion-venv/bin/python -m unittest discover -s Companion -v
```

The integration test generates a clip and checks authentication, TLS, HLS, out-of-order segment generation, media codecs, caching, and cleanup. Its software mode is explicitly **not Anime4K enhancement**.

To run the optional iOS player integration test, start this **loopback-only fixture on the simulator's Mac**, then run `AnimeCloudTests/HomePCTests` in Xcode:

```sh
/tmp/animecloud-companion-venv/bin/python Companion/integration_fixture.py
```

The test verifies certificate acceptance/rejection, the media bridge, AVPlayer playback across a segment boundary, and forward/backward seeking. Without the fixture, that test skips. A separate pairing parser test always runs. The fixture serves only a generated sample clip and must never be used as a real companion.

You can also run the companion with `--software-test` to check transport on a machine without NVIDIA. The phone reports that mode explicitly; it uses CPU scaling without Anime4K.
