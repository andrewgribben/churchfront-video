# Plan: PTZ control for the church's two Tenveo cameras (ONVIF, plus the fixes that block it)

Status: phase 1 (plan only). No code has changed. Written 2026-12-16 from branch
`andrewgribben/onvif-ptz-control` (the same commit as main, 7d20bff, v0.1.3 plus Keychain stream logins).
This file is not committed.

## 1. Summary

1. **"Not answering" is not the cameras' fault, and it isn't the pan/tilt inquiry either.** The
   installed app (0.1.2, pid 53497) is stuck in a settings echo loop. Each camera's protocol and
   port keep flipping between VISCA over UDP/52381 and VISCA over TCP/5678, about once a second.
   Every flip restarts the camera links, at about 1,200 new connections a second with 0 bytes in.
   Each link is torn down before the camera's reply can arrive, and the app sits at about 175% CPU.
   The same bug is in main today. It gets **PR 1, a small fix of its own**, and it matters before
   any ONVIF work.
2. **The cameras do speak VISCA over IP from this Mac.** Read-only inquiries were answered from an
   ordinary source port, so upstream PR #22's port binding isn't needed here. What they answer:
   - **Answered with data:** zoom position, focus position and focus mode.
   - **Acknowledged and completed, but no data:** power and version.
   - **Never answered:** the pan/tilt position inquiry.

   Once PR 1 is in, VISCA should show "Answering" and drive the cameras, but saving shots
   (which reads pan/tilt) will still fail.
3. **ONVIF works, with a login, and adds what VISCA can't:**
   - continuous, absolute and relative moves;
   - home;
   - named presets that can be listed (256 slots);
   - focus.

   ONVIF can't report position either: GetStatus always says 0/0/0, and preset positions are
   placeholder 0.5 values. So on these cameras, **"shots" have to be camera presets, not saved
   coordinates**, whichever protocol is used.
4. **This church has no ATEM** (`atemHost` is empty). The joystick and the zoom rocker only
   exist in the Operate view, and that view only opens once an ATEM has connected
   (`ContentView.swift:17`, `VolunteerView.swift:290`). Without a change there is no on-screen
   camera control at all, whatever the protocol. This needs a PR ("Operate without a switcher").
   It overlaps upstream issue #18 and PRs #22 and #24.
5. **Recommendation:**
   - Ship PR 1 (the loop fix) and PR 2 (camera controls without an ATEM) first. With those two,
     VISCA may already give pan, tilt, zoom, focus, home and preset recall/save, but by preset
     number only. That is the "quick fallback".
   - Then ONVIF in four small PRs, for listed and named presets, home, and reliable stop.

## 2. Findings

### 2.1 The settings echo loop (root cause of "not answering")

Observed, read-only: `~/Library/Application Support/CueVideo/config.json` is rewritten every
second. Snapshots taken 0.3–0.4 s apart show the `cameras` entries cycling through
sonyUDP/52381, rawTCP/52381, rawTCP/5678 and sonyUDP/5678. The unified log shows about 1,200
`nw_connection` starts every second, both UDP and TCP to :52381, each cancelled after 0 ms with
0 bytes in or out. UserDefaults `ptzCameras` and `config.last-good.json` are being written too.
Nothing outside the app is connected to its control port, and no other process writes the file.

How it happens (`Sources/CueVideo/Config.swift`, the same in v0.1.2 and main):

- `attach()` (main `:237`) does
  `booth.ptz.$cameras.dropFirst().receive(on: RunLoop.main).sink { update { $0.cameras = cams } }`,
  so app-side changes are delivered **asynchronously**, one queued value at a time.
- `update()` sets `config` and then calls `apply()`. `apply()` (main `:329`) does
  `if b.ptz.cameras != config.cameras { b.ptz.cameras = config.cameras }`.
- The protocol menu makes **two** mutations in one click
  (`SettingsView.swift:376`, `camera.proto = p; camera.port = p.defaultPort`). Each write
  through the `ForEach($ptz.cameras)` binding publishes the whole array, so two values are
  queued: A1 (new proto, old port) and A2 (new proto, new port).
- Then the loop runs:
  1. A1 is delivered: config becomes A1, but ptz is already at A2, so `apply()` sets ptz back
     to A1. That publishes A1 again.
  2. A2 is delivered: config becomes A2, ptz becomes A2, and A2 is published again.
  3. This repeats forever. Each set changes host, port or proto, so `links(differ:)` is true
     and `restart()` tears down and rebuilds every link.
- The four states seen fit the owner having tried "VISCA over TCP" and then gone back to
  UDP: two clicks, each leaving a two-value loop.

The fix is in PR 1: the sink ignores stale values, and the menu changes the camera in one write.

### 2.2 The cameras (both identical)

- **Identity:** Tenveo (WS-Discovery `hardware/Tenveo-IPC`). GetDeviceInformation gives model
  "PTZCamera", firmware `2.1.0-build:20230222104706`, serial "1000" on both, which is useless as
  an ID. WS-Discovery endpoint IDs differ (`…00dc58aadec1` for .20, `…183765010264` for .173).
  GetNodes and GetProfiles are byte-identical apart from the IP.
- **ONVIF:**
  - Only on **port 8080**, at `http://<ip>:8080/onvif/{device,media,media2,ptz,imaging,event,…}_service`.
  - SOAP 1.2, answering in 3–60 ms.
  - Port 80 is the web UI only.
- **Login:**
  - Works without one: GetSystemDateAndTime, GetCapabilities and GetServices.
  - Everything else returns 401 (NotAuthorized) without a login.
  - WS-UsernameToken PasswordDigest works. The 401 also offers HTTP Basic and Digest.
  - The owner supplied the login. It is kept out of this file; the app will keep it in the
    Keychain.
- **Clocks:**
  - .173 is set by NTP with UTC±0, so it is fine.
  - .20 has its time zone set the wrong way round: LocalDateTime is +8 h and the reported
    UTCDateTime is +16 h. A digest stamped with real UTC was still accepted on .20.
  - So: use real UTC, and on an auth fault retry once with the camera's reported offset.
- **Profiles:**
  - Media1: `ProfileToken0` (MainProfile) and `ProfileToken1`. Each has H264 encoders,
    1920x1080 and 1280x720 seen.
  - Stream URIs are `rtsp://<ip>:554/live/av0` and `/live/av1`.
  - Media2 exists too.
  - The PTZ configuration token differs by source: Media1 says `PTZConfig0`, with NodeToken
    "PTZConfig0". Media2 and GetConfigurations say token `PtzConfigToken0` with NodeToken
    `PTZNODE_1`.
  - So the client should key on the **profile token** and never compare node tokens.
- **PTZ configuration and node:**

  | Item | Value |
  |---|---|
  | Coordinate spaces | Generic only: absolute position, relative translation, continuous velocity |
  | Pan/tilt and zoom range | -1…1 in every space |
  | Speed space | -1…1 |
  | DefaultPTZSpeed | 0.5 / 0.5 / 0.5 |
  | DefaultPTZTimeout | PT30S |
  | MaximumNumberOfPresets | 256 |
  | HomeSupported | true |
  | Extras | EFlip and Reverse are OFF |
  | GetConfigurationOptions | Returns HTTP 400 with an empty body |
  | GetServiceCapabilities (all services) | Returns HTTP 400 with an empty body |

- **GetStatus:** not usable for position.
  - The reply has a doubled body: an empty `<GetStatusResponse/>`, then the real one.
  - Position is always PanTilt 0,0 and Zoom 0, tagged with the *speed* space URI.
  - MoveStatus is IDLE. UtcTime is 1970-01-01.
  - So the parser must take the last `PTZStatus` element, and treat it only as proof the
    camera is alive.
- **Presets** (record of what exists; never overwrite these):
  - .20: tokens/names 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 31 (11 presets).
  - .173: tokens/names 1, 2, 3, 4, 5, 6, 7, 8, 33 (9 presets).
  - Names equal tokens, and every stored position reads as a placeholder 0.5/0.5/0.5.
  - These most likely match VISCA preset numbers. Check that before any VISCA preset save:
    VISCA preset n would overwrite ONVIF token n.
- **Imaging:**
  - VideoSource0, focus AutoFocusMode AUTO (AUTO and MANUAL available).
  - GetMoveOptions offers only **Continuous** focus, speed -7…7.
  - Imaging GetStatus returns 400.
  - Exposure, white balance, WDR and similar are exposed. Not in scope.
- **VISCA over IP (UDP 52381), read-only inquiries:** zoom position is answered
  (`0364` for .20, `0372` for .173) and so is focus. Pan/tilt position (`81 09 06 12 FF`) is never
  answered. Power and version get ACK and completion with no data.
- **Network neighbours:** WS-Discovery also found 192.168.68.192, a Dahua NVR, which was not
  contacted. The KB200 joystick (.191) didn't answer discovery and was not contacted. It
  probably drives these cameras too (VISCA or ONVIF), so the app must tolerate another
  controller.
- **Raw responses** (not committed) are in the scratchpad:
  `/private/tmp/claude-502/-Users-production-orca-workspaces-churchfront-video-amphipod/f2e6bbdc-01bd-4168-ba77-6c3e3af2619f/scratchpad/onvif/<ip>/`.
  Files `auth_*.xml` are from logged-in calls. Responses contain no credentials.

### 2.3 The code (main, 7d20bff)

- **The protocol model:**
  - `VISCAProtocol` enum (`PTZ.swift:12-31`): canonXC, sonyUDP or rawTCP, with label,
    defaultPort and canStorePresets.
  - Camera struct: `PTZCamera` (`:52-125`), Codable.
  - Link abstraction: `protocol PTZLink` (`:308-354`), implemented by `VISCALink` (`:421`) and
    `CanonLink` (`:841`). The only factory is `PTZController.restart()` (`:1259`).
  - `CanonLink` is the HTTP pattern to copy: separate command and read sessions, latest-wins
    move, stop resent.
- **Other places that switch on protocol:**
  - `hasControl` (`:1483`)
  - `Tracker.isVISCA` (`Tracker.swift:210`), which treats anything that isn't Canon as VISCA
  - StageScan (Canon only)
  - CameraPicture (`:27,32`)
  - RoutingPatch (`:8,350`)
  - SettingsView rows (`:385,415`)
  - MCP `update_config` description (`ControlTools.swift:44`) and the `Config.swift:136` doc
- **"Answering":**
  - Shown when `ptz.online` contains the camera (`SettingsView.swift:370`). The same test is
    used by the banner, the Status tab, VolunteerView and MCP `get_status`.
  - VISCA marks a camera online on **any bytes received** (`PTZ.swift:528`). It never depends
    on the position reply, and there is no timeout, so a UDP camera that goes silent stays
    "Answering".
- **What needs position:**
  - Saving or updating shots: `saveShot` → `readShotPosition`, which gives `noReading` on nil.
  - Tracker zoom: reads FOV only. For VISCA it uses only zoom, and motion is worked out from the
    speeds sent.
  - LAGTEST.
  - Recall, goTo, home and drive are fire-and-forget.
- **Logins:**
  - `KeychainLogin` and the per-camera `StreamLogin` (`CameraLogin.swift:8-115`), with
    `LoginDelegate` for Basic/Digest.
  - UI: `StreamLoginRow` (`SettingsView.swift:511-552`).
  - The rule (upstream PR template and SECURITY.md): device logins live only in the Keychain,
    never in config.json.
- **Available building blocks:**
  - **XML:** none in the app. `Foundation.XMLParser` will do.
  - **Hashing:** CryptoKit is already used (`Insecure.MD5` in RTSPFeed). `Insecure.SHA1` covers
    the WS-Security digest. The CueATEM target would need `import CryptoKit`.
  - **Dependencies:** none needed, and none allowed: CI fails on non-Churchfront packages.
- **Tests:**
  - 58 XCTest tests.
  - In-process fake VISCA (UDP and TCP) and Canon cameras in
    `Tests/CueATEMTests/CameraStopTests.swift`.
  - `Tools/fake_atem.py`.
  - CI runs `swift build` and `swift test`, plus a security job: gitleaks, a ban on
    NWListener/bind/listen/0.0.0.0 in `Sources/` outside ControlServer.swift, a Churchfront-only
    package check, and a check that the PR body's Security checklist is fully ticked.
- **Downgrade hazard:** an unknown `proto` value ("onvif") makes an older build fail the whole
  config decode and fall back to `config.last-good.json`. That is acceptable, but worth a release
  note, because last-good would also get rewritten by the new build.

### 2.4 Upstream (Churchfront/churchfront-video)

- Nothing about ONVIF anywhere: issues, PRs, branches or comments.
- **Overlaps:**
  - **#22** (open): bind the VISCA UDP local port to 52381. Not needed for these cameras.
  - **#24** (open, +5k lines): offline mode and PTZ on Live. It touches PTZ.swift and the
    no-ATEM gating.
  - **#18** (open): "setups without ATEM", exactly this church's case.
  - **#9, #20** (merged): VISCA as a first-class protocol, drives that don't wait, replies
    matched by kind.
- **Maintainer stance:** native protocol code with "no third-party libraries".
- **PR conventions:**
  - Template sections: What changed / How it was checked / Security checklist.
  - Plain-English titles ("Cameras: …").
  - The real hardware tested is named in the PR.

## 3. Design

### 3.1 Where ONVIF fits

- **Protocol case:** add `case onvif` to `VISCAProtocol`.
  - Label "ONVIF", default port 8080.
  - `canStorePresets` true.
  - Keep the enum's name: renaming it to `CameraProtocol` would churn every file and conflict
    with #24. A typealias can come later.
- **New link:** `ONVIFLink: PTZLink` in `Sources/CueATEM/ONVIF/ONVIFLink.swift`, chosen in
  `restart()`.
- **Restart on login change:** add the login's "changed" notification to what restarts a link,
  like StreamLogin.
- **Per-camera login:** `ONVIFLogin` (Keychain service "CueVideo camera <id> ONVIF login"),
  modelled on `StreamLogin`. The user name stays in UserDefaults; nothing goes in config.json.
- **Tracker:** change `Tracker.isVISCA` to "position comes from the speeds sent"
  (`!proto.reportsPosition`), so ONVIF uses the VISCA-style path without position polling.

### 3.2 Minimal SOAP client (`Sources/CueATEM/ONVIF/`, about 400 lines, no dependencies)

- **`ONVIFClient`:**
  - Uses an ephemeral URLSession: about 3 s timeout, no cookies or cache, one in flight per
    camera plus a separate session for moves (the CanonLink pattern).
  - Builds SOAP 1.2 envelopes from small string templates; every value is XML-escaped.
  - Adds a WS-UsernameToken header: 16-byte random nonce,
    `Base64(SHA1(nonce + created + password))`, Created in UTC with milliseconds.
  - Gets the clock offset from anonymous GetSystemDateAndTime. Real UTC goes first; on a
    `NotAuthorized` fault it retries once with the camera's offset (for .20's broken time zone).
  - Falls back to HTTP Digest through `LoginDelegate` if a 401 comes with no SOAP fault.
- **`ONVIFXML`:**
  - A namespace-agnostic `XMLParser` reader into a tiny element tree (local names only).
  - Caps: 256 KB per response, 2,000 elements, depth 32.
  - Every value is treated as untrusted (contributor alerque's rule on #21).
  - Helpers for SOAP faults (Code/Subcode/Reason) and "last element named X", for the doubled
    GetStatus body.
- **Calls used:**
  - Device: GetSystemDateAndTime, GetCapabilities (gives the service addresses; GetServices as
    a fallback), GetDeviceInformation.
  - Media: GetProfiles, choosing the first profile with a PTZConfiguration.
  - PTZ: GetNodes (spaces, preset count, HomeSupported), GetPresets, GetStatus (heartbeat),
    ContinuousMove, Stop, GotoPreset, GotoHomePosition, SetPreset (new slots only),
    RemovePreset (only presets the app created).
  - Imaging: Move (Continuous) and Stop for focus, and AutoFocusMode through
    SetImagingSettings.
  - Not used: AbsoluteMove and RelativeMove. Without position readback they add nothing to
    shots. Keep them for later.
- **Service addresses:** XAddrs from the camera are accepted only if their host equals the
  configured host. This stops a malicious reply from redirecting the login elsewhere.

### 3.3 How app features map to ONVIF

| App feature | ONVIF on these cameras |
|---|---|
| Joystick `drive(x,y)` | ContinuousMove PanTilt velocity in -1…1, with the curve v·\|v\| times manualSpeed. Latest wins; a new velocity replaces one not yet sent. `Timeout` PT2S as a dead-man. Stop on release, sent twice 150 ms apart (like Canon). |
| Zoom rocker | ContinuousMove Zoom velocity; Stop(Zoom=true). |
| Focus auto / once | SetImagingSettings AutoFocusMode AUTO or MANUAL. "Focus once" = AUTO, then MANUAL after 1.5 s. Manual focus pull: imaging Move Continuous (speed -7…7). |
| Home | GotoHomePosition. Never SetHomePosition. |
| Preset recall n | GotoPreset with the token whose name or number is n. |
| Preset list and names | GetPresets → `onPresets`. Names show in the shot deck the way Canon's do. |
| Preset save | SetPreset only into an empty slot (token absent from GetPresets), or one the app made itself (tracked by token in config). Overwriting an existing camera preset needs an explicit "Replace" confirm in Setup. |
| Shots (position kind) | Not possible: no position readback. On cameras that don't report position, "Save shot" saves a camera preset (new slot, named) and stores a preset-kind shot. This needs a small `ShotKind.preset(token)`, which also helps VISCA cameras that don't answer pan/tilt. |
| Read zoom (tracker FOV) | Nil from ONVIF, so the tracker keeps its default 40° FOV. Optional later: ask the zoom through VISCA on the side (it answers). Out of scope for now. |
| Tracker drive (`driveRaw`) | Convert hundredths of a degree per second to normalised velocity with a per-model max-speed table. The Tenveo max deg/s needs measuring with the owner's go-ahead; default to a conservative guess. |
| Answering | Online after GetDeviceInformation succeeds. Then GetStatus every 5 s; 2 misses means not answering. `hasControl` = online. |
| Exposure | Out of scope (ONVIF imaging could do it later). |

### 3.4 Discovery

- **No WS-Discovery in the app for now.** It needs a bound UDP multicast socket, which trips the
  CI listener ban. Allowing it means a SECURITY.md exception upstream would have to accept, and
  the church has just two fixed IPs.
- **Instead, Setup gets "Check camera":** given an IP, it reads GetCapabilities anonymously on
  8080, then 80, and shows maker and model once the login works. It can also offer "ONVIF" when
  a VISCA camera answers on 8080.
- WS-Discovery could be a later, separate PR with an explicit allow-list entry, if upstream wants it.

### 3.5 Quick fallback (decision)

- "Treat VISCA as responding without position replies" isn't needed: the app already counts a
  VISCA camera as answering on any reply. The real blocker is the echo loop.
- So the quick fallback is **PR 1 + PR 2**, after which these cameras should be drivable over
  VISCA.
- Still worth adding to PR 1 or 3: a UDP liveness timeout (no bytes for 10 s → not answering),
  so the dot can't lie.

## 4. Test plan

- **Unit tests** (CI, no hardware):
  - Envelope and digest against a known vector.
  - XML escaping.
  - Response parsing from **sanitised fixtures recorded from these cameras**: profiles with
    mismatched tokens, the doubled GetStatus body, presets, a 401 fault, and an HTTP 400 with an
    empty body.
  - Caps on oversized or deep XML.
  - Rejecting a foreign host in XAddrs.
  - Clock-offset retry.
  - Fake ONVIF camera: `URLProtocol` stubs in the tests (no listener in Sources), recording the
    order of ContinuousMove and Stop: drive, latest wins, stop resent, a stop never lost.
  - Preset safety: SetPreset never targets an existing token unless "replace" is set.
  - Config: an `onvif` round trip, and no login in config.json.
  - **PR 1:** a regression test for the echo loop, with two quick edits and then a check that
    `ptz.cameras` and config settle on the last value within a few run-loop turns and
    `restart()` runs no more than twice.
- **Test build:**
  - A copy of the app with a different name and bundle ID, e.g. "Churchfront Video ONVIF
    Test.app" with `com.churchfront.cuevideo.onviftest`, made by giving `build.sh` an optional
    `APP_NAME`/`BUNDLE_ID` override. That change stays local and isn't committed unless wanted.
  - It runs with `CUEVIDEO_CONFIG=<scratch file>`. That makes it read-only, so nothing is saved
    over the real config, and it starts no control server, so port 9911 doesn't clash.
  - Never quit or touch `/Applications/Churchfront Video.app`.
  - Note: the Keychain service names are shared. The test build will use an `ONVIFLogin` item
    the real app doesn't read yet, so there is no conflict.
- **Real cameras, in stages:**
  - **Stage A** (no approval needed): read-only. Connect, list presets, show "Answering", and
    GetStatus heartbeats.
  - **Stage B, with the owner's go-ahead, outside services:**
    1. Save the current view into a **new, empty** slot (proposed token 200, confirmed absent),
       so the camera can be put back. Neither protocol reports position.
    2. Small timed ContinuousMove nudges and Stop.
    3. Zoom in and out.
    4. Recall one existing preset the owner names.
    5. Recall slot 200 to return.
    6. RemovePreset 200, the only preset the app made.

    One camera at a time, with someone watching. Measure pan deg/s at velocity 1.0 for the
    tracker table.
  - **Stage C:** joystick by hand in the operator view (after PR 2).
- **VISCA quick check:** after PR 1, also with approval, run Stage B over VISCA to confirm
  driving and preset recall, and that VISCA preset numbers match the ONVIF tokens.

## 5. PR split (fork andrewgribben/churchfront-video, each to its main; small enough for upstream later)

1. **"Cameras: stop Setup flipping a camera between protocols"** (bug fix, ~40 lines + test).
   - The `$cameras` sink drops stale values (`guard cams == booth.ptz.cameras`).
   - The protocol menu writes the camera once.
   - VISCA over UDP gets a liveness timeout.
   - Release note: anyone who changed a camera's protocol in 0.1.2/0.1.3 should restart.
2. **"Operate without a switcher: camera controls when no ATEM is set up"**.
   - Show the Operate view, or a camera-only panel, when cameras exist but there is no ATEM.
   - Coordinate with upstream #18, #22 and #24; keep it minimal so it rebases.
3. **"ONVIF: a small SOAP client"**: the `Sources/CueATEM/ONVIF/` client, XML, WS-Security and
   fixtures. No UI, no behaviour change.
4. **"Cameras: ONVIF PTZ control"**: the `onvif` protocol case, `ONVIFLink` (drive, zoom,
   focus, home, recall, preset list) and the Keychain login. Setup gets the protocol choice,
   a login row and "Check camera". MCP and docs list the proto value.
5. **"Shots on cameras that can't report position: save as a camera preset"**: preset-kind
   shots, safe preset slots, and replace only with a confirm. Works for ONVIF and for VISCA
   cameras that don't answer pan/tilt.
6. **"Tracking on ONVIF cameras"** (optional, after measurements): speed table and Tracker
   gating.
7. (Optional, maybe never) WS-Discovery with a CI allow-list entry.

Each PR ships with the template sections filled in, `swift build` and `swift test` green, and
the real hardware tested named.

## 6. Open questions for the owner

1. Can the app create presets in new slots (e.g. 200+) and later remove only those? This is
   needed to put cameras back during tests, since neither protocol reports position.
2. Is a Setup window open on the booth Mac? The loop needs the app restarted to stop. A restart
   alone fixes 0.1.2 until someone changes a camera's protocol again.
3. Does the KB200 joystick drive these cameras over VISCA or ONVIF? That affects busy-socket
   handling.
4. Should the ONVIF login be one shared login for both cameras or one per camera? The plan is
   per camera, pre-filled from the first.
