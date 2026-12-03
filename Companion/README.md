# AnimeCloud Home PC · A+A HQ preview

Windows/NVIDIA enhances episodes with the complete Anime4K **Mode A+A HQ** shader chain and streams H.264/AAC HLS to the paired iPhone over your home network. The phone sends a video link, never its downloaded episode file. Enhanced MP4 copies can be saved back to the phone without replacing the originals.

## Windows setup

1. Install Python 3.11+ from python.org and current NVIDIA drivers.
2. Install a full Windows FFmpeg build containing Vulkan, libplacebo, h264_nvenc, ffprobe and libx264. The [FFmpeg download page](https://ffmpeg.org/download.html#build-windows) links build providers. Gyan's full FFmpeg 9.1 build worked with the RTX 5070 Ti in the first preview.
3. Extract the complete companion ZIP, keeping Companion and ThirdParty together. Run **Companion/Start-Companion.cmd**. It creates a virtual environment and installs cryptography and qrcode from PyPI.
4. The companion tests six seconds of synthetic 1080p video through A+A HQ at both 1080p and 4K. Reported times include initialization/shader compilation; they do not establish sustained real-episode performance.
5. Allow the virtual environment's Python through Windows Firewall on **Private networks only** if prompted. Any manual inbound rule should permit TCP 47991 only for that executable and the local subnet. Do not forward router ports.
6. Keep the terminal open. A private QR page opens locally in your browser. On iPhone, open **You → Home PC enhancement → Scan PC QR code**, scan, then tap **Pair PC**. Pasting the link is also supported.
7. Pairing is saved across ordinary companion restarts. When upgrading from v1.13 or earlier, scan the new QR once after restarting the updated companion.
8. Choose **1080p** or **4K** under **PC output**. Resolution preserves aspect ratio within 1920×1080 or 3840×2160. The PC preset is A+A HQ in either case.

The PC must be on and reachable on the same home network for PC playback and transfers. Active processing requests Windows to stay awake. Ethernet for the PC is useful. Saved phone copies play with the PC off.

Advanced launch:

```powershell
.\Start-Companion.ps1 --host 192.168.1.20 --port 47991
.\Start-Companion.ps1 --library D:\AnimeCloudLibrary
.\Start-Companion.ps1 --ffmpeg C:\ffmpeg\bin\ffmpeg.exe --ffprobe C:\ffmpeg\bin\ffprobe.exe
```

## Playback and offline copies

Open an episode, leave full screen if needed, and tap **Playback source** (two overlapping rectangles):

- **Play original download / stream** keeps the existing playback path.
- **Play enhanced on PC · A+A HQ** reuses work only within the current episode session. Otherwise, the app fetches a fresh online video link and the PC fetches the required byte ranges directly, even when the phone has an original download. The phone never uploads or converts its original. If no PC copy or working online link is available, use original playback.
- **Save enhanced copy to phone** uses one continuous A+A HQ render for a new save, avoiding shader/encoder restarts every six seconds. While watching a PC stream, it reuses/generates stream sections so playback can continue; fully cached sections are assembled without rerendering. The completed MP4 then transfers to the phone. The app checks playability and duration before storing it separately from the original. Keep the app open for the transfer. PC rendering progress is shown; transfer/verification is indeterminate.
- **Play saved enhanced copy** plays the local enhanced file with phone Anime4K disabled. Copies also appear in Downloads. If an original download is present, ordinary opening still plays it until you select the enhanced copy.

Cancel stops the phone operation, sends an authenticated PC cancellation request, waits for the encoder to exit, and removes the unfinished MP4. Cancelling an export retains current-session source/sections while that episode remains open. Closing or replacing the episode removes its PC files; completed phone copies remain available. If the phone stops polling for 30 seconds, the PC automatically cancels the export. Rendering is followed by phone transfer; it is not a background delivery service. Keep the app open. If cancellation cannot be confirmed over Wi-Fi, the sheet explains the 30-second automatic stop and allows closing. Only one active PC episode/export is supported; starting a different episode while an export runs returns a busy message. There is no batch queue yet.

## Quality and storage

The shader order matches the [official Anime4K A+A HQ preset](https://raw.githubusercontent.com/bloc97/Anime4K/master/md/Template/GLSL_Windows_High-end/input.conf): highlight clamp → Restore CNN VL → Upscale CNN x2 VL → Restore CNN M → conditional downscale stages → Upscale CNN x2 M. Restoration can operate at native resolution; upscaling stages retain Anime4K's conditions. This is not two blind 2× enlargements.

Encoding uses NVIDIA H.264 NVENC p6, VBR CQ 17. Targets/maxima are 12/20 Mbps for 1080p and 24/40 Mbps for 4K. These are lossy copies; source quality, screen size and Wi-Fi affect the benefit. Decoding is on the CPU, enhancement on Vulkan/NVIDIA and encoding on NVENC, with intermediate GPU/CPU copies.

The PC working folder is **%LOCALAPPDATA%\AnimeCloud\library**, or the `--library` directory. Video ranges, sources, generated sections and enhanced exports are **temporary**: they are removed when the episode session closes or is replaced. Reopening the same episode through a direct player handoff can reuse its current files, but later visits fetch the source again. Startup removes leftover episode folders from a crash or older version. Only app-created folders with 64-character hexadecimal names are cleaned; unrelated files are left intact. A Windows file lock can defer deletion until the next session/startup and produces a log warning. The 20 GiB total / 8 GiB per-episode safety limits remain. Pairing and logs are stored separately and survive cleanup. Phone originals and saved enhanced copies are independent of this PC working folder.

The phone stores enhanced copies alongside download records and retains originals. Removing an episode or its anime from Downloads removes both local versions. Saving another enhanced version replaces only the previous enhanced copy after validation.

## Boundaries and validation

- LAN only; exact certificate pinning and bearer authentication cover APIs and enhanced-copy downloads. The private pairing QR/link grants companion access. Keep it private. Normal restarts retain the certificate and token. To revoke paired phones, stop the companion, then launch Start-Companion.ps1 --reset-pairing and scan its new QR. Keep the pairing folder private.
- Network sources must be public HTTPS direct MP4, up to 1 GiB and four hours. Every redirect/DNS destination is validated; connections pin the checked public IP while retaining hostname TLS verification. FFmpeg receives only local files or an unguessable companion-owned loopback URL. The loopback proxy fetches validated public HTTPS ranges; arbitrary remote URLs are never passed to FFmpeg.
- The current phone app accepts only HTTPS video links for PC enhancement. The companion retains the authenticated, size-bounded legacy upload endpoint for older apps. Update the phone app to stop phone-file uploads. HLS packages are never sent directly to FFmpeg. DRM and separate subtitle tracks are unsupported; burned-in subtitles remain.
- The phone media bridge binds only to 127.0.0.1. PC streams cannot use AirPlay to a separate receiver. Picture in Picture/background behavior needs physical-device testing.
- Segments are approximately six seconds and align to whole source frames (6.006 seconds at 23.976 fps). Compatible AAC is copied without re-encoding; on-demand sources use sample-aligned audio windows preserving the original packet sequence. Other audio is encoded once per episode. Audio is then remuxed into video sections with continuous timestamps; the playlist no longer resets the decoder at every join. For sources with verified byte-range support and a stable validator, playback and seeking fetch only the needed source ranges. There is no whole-episode download gate or background full-source download. Servers without trustworthy range support fall back to a complete download, and incompatible audio can still require whole-track preparation. New sections still require A+A HQ rendering. The phone requests six seconds of forward buffering, and cached sections bypass the GPU render queue. Old source uploads remain reusable; old stream chunks are ignored. Long-session boundaries, audio sync, HDR/color handling, sustained 4K performance, large transfers and battery savings need real-device checks. Saving enhanced copies is a foreground phone operation, not a resumable background transfer.

Development checks:

```sh
python3 -m venv /tmp/animecloud-companion-venv
/tmp/animecloud-companion-venv/bin/pip install -r Companion/requirements.txt
/tmp/animecloud-companion-venv/bin/python -m unittest discover -s Companion -v
/tmp/animecloud-companion-venv/bin/python Companion/integration_fixture.py
```

The fixture serves only a generated clip on loopback and bypasses production disk reservations so small test clips work on development machines. Run HomePCTests on the simulator to verify certificate rejection, HLS playback/seeking, link-only requests, rejection of phone files before connection, offline MP4 download and separate-copy persistence. Fixture/software mode does not run Anime4K or NVIDIA.

Validation: the v1.11.0 baseline passed 75 iOS tests and both release-feed tests. The audio-boundary fix passes all six companion tests on macOS and Windows, including packet continuity and decoded-audio comparison, plus all four iOS simulator transport/playback/export tests. On the RTX 5070 Ti, a generated 30-second 1080p/23.976 fps clip enhanced to 4K A+A HQ rendered each section in 4.31–4.39 seconds; all five sections retained continuous audio/video timestamps, decoded audio matched the continuous reference across joins, and MP4 export succeeded. These are synthetic checks, not sustained episode benchmarks. Physical-phone large transfers, HLS conversion, listening checks and sustained quality/performance remain device checks.

The v1.12.0 save path was checked on RTX 5070 Ti using the same generated 30-second 1080p clip enhanced to 4K A+A HQ: continuous export took 11.49 seconds versus 22.93 seconds with section rendering. Cancelling an active NVIDIA encode stopped it in 0.124 seconds and removed its partial output. These synthetic results do not guarantee full-episode timings. Cancellation, lost-phone expiry, retry and original-source preservation are covered by the companion regression tests.

The v1.12.1 link-only/latency fix passed five iOS simulator HomePC tests and six companion tests, including cached access while render locks are held. On the RTX 5070 Ti, preparation of the compatible AAC track in an existing 24-minute PC source took 1.18 seconds versus 16.12 seconds with re-encoding. New 4K A+A HQ sections took 3.38–4.18 seconds and cached reads about 2 ms in that check. These timings exclude source downloading and phone buffering; physical-phone startup and seeking remain device checks.

Playback connections now have separate identities from saved episode folders. A direct handoff to the same episode can reuse its current work while a delayed close from the previous player cannot stop the new connection. This requires both app and companion updates. The phone shows the underlying PC request/player error instead of only a generic stream-stopped message. Persistent logs include preparation stages and sanitized FFmpeg failure details, so diagnostics survive closing the companion.

A long-stream simulator check against the RTX 5070 Ti successfully resumed the saved 4K source at 10:32, sought back to 5:10, then returned to 10:32 and played across section boundaries. This did not reproduce the reported physical-phone failure. A regression separately reproduced the old delayed-close identity collision and verifies that stale closes cannot cancel a reopened player. The optional long-stream test skips when the ordinary 18-second generated fixture is used.

Hotspot and address-only reconnection (v1.13.0): the default companion accepts authenticated private IPv4 peers through Ethernet/Wi-Fi and Windows Mobile Hotspot. An explicit --host still restricts the listener to that address. Public peers are rejected. The certificate pin and pairing token are unchanged when only the network address changes.

On iPhone, open You → Home PC enhancement. Enter the PC hotspot IPv4 address in PC IPv4 address (optional), then tap Reconnect at this address under the paired computer. Normal restarts keep the saved pairing valid. If its IP changes, enter the new address and reconnect without rescanning. The hotspot address is commonly 192.168.137.1; use the actual address printed beside its adapter in the companion terminal. Press **I** in that terminal after turning on the hotspot to refresh addresses, then refresh the private pairing page for address-specific QR codes. Windows ipconfig also shows the address. The hotspot must be on, and the phone connected to it. Windows firewall access may need a rule restricted to the hotspot interface, its local address/subnet, and TCP port 47991. Broad inbound permissions are unnecessary.

Stream section responses now keep MPEG-TS packet counters continuous across joins. Whole PSI tables are repeated where required; video/audio packetization uses adaptation stuffing. Encoded media, PTS/DTS, and cached files stay unchanged, so this also repairs delivery of existing PC chunks without GPU rerendering. A+A HQ and bitrate settings are unchanged. Counter validation covers audio, video, PAT, PMT and SDT across joins, alongside decoded-audio comparison and encoded-packet SHA-256 checks.

Validation: seven companion tests passed on Mac and Windows; six iOS HomePC tests passed on the single existing simulator, with the optional long-stream fixture test skipped in the normal generated-clip run. Eleven actual HD sections and eleven actual 4K sections each had 49 counter join errors before repair and zero afterward. Repair cost was 12–43 ms for HD and 38–127 ms for 4K on the test PC; checked encoded-packet hashes matched and original files were unchanged. The authenticated LAN health check passed. The hotspot interface and address were identified, and a firewall rule was limited to that interface, address/subnet and TCP port 47991. The hotspot address disappeared before its final listener check, so physical-phone listening, playback smoothness and hotspot connectivity remain device checks.

## Diagnosing startup and playback

The terminal now reports source checks, cache reuse, preparation time, section rendering and failures. Detailed rotating logs are saved at **%LOCALAPPDATA%\AnimeCloud\logs\companion.log**, beside a custom library. Each log is capped at 1 MiB with two backups. Video URLs and credentials are redacted from logged errors; the private pairing link is displayed separately in the terminal and local QR page. The phone shows the current preparation stage and full-download progress when that fallback is necessary, and stays awake while preparing in the foreground.

Previously an uncached episode had to download completely before rendering. On the tested Black Clover episode 31, the source was 181,184,098 bytes (172.8 MiB): a whole-file startup took roughly 112 seconds even though the first 4K GPU section needed about four seconds. On-demand playback removes that architectural wait; origin speed, metadata requests, keyframe distance and GPU rendering still affect individual starts and seeks.

Validation for v1.14.0: on the RTX 5070 Ti, an uncached Black Clover episode 31 became source-ready in 8.92 seconds; the first 4K A+A HQ section was ready at 14.97 seconds total with 5,547,618 of 181,184,098 source bytes cached. Seeking to section 105 (10:30.6) took 9.53 seconds. No complete source file existed during either check. These are PC-side source/render timings, excluding phone connection and buffering; they do not promise identical timings for every source. Eleven companion tests passed on Mac and Windows, including range-cache reuse/assembly, HTTP ranges, AAC packet continuity, cancellation and stable pairing. Eight iOS HomePC tests completed with zero failures and one optional long-stream skip on the single existing simulator. Physical-phone listening and hotspot playback remain to be checked.

Update v1.14.1: PC episode files are temporary by default, matching the current-episode-only storage policy. The startup/leave/switch cleanup is tested alongside same-episode handoff safety and export cancellation. Failed preparation now logs captured subprocess stderr, with private video links redacted, rather than only CalledProcessError. A permission failure on an administrator-created test source was repaired and actual 4K delivery through the normal desktop companion was verified before the old PC cache was cleared.
