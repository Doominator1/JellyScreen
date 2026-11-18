# JellyScreen — design notes

Turns the whole display into real-time jelly: ScreenCaptureKit streams the screen into Metal,
a spring-mass grid is simulated on the GPU, and the screen is redrawn through it in a
click-through overlay that covers everything (menu bar and Dock included).

## Layout

| Folder | What lives there |
|---|---|
| `Sources/App` | Entry point, `AppController` (wiring only), `Settings`/`Prefs`, `Tuning`, `SystemEvents`, `Log` |
| `Sources/Engine` | `JellyEngine` (per-frame orchestration), `FrameSource` (capture lifecycle), `MotionAnalyzer`, `JellySimulation`, `Compositor`, `ImpulseQueue`, `GPUContext`, `GPUTypes` |
| `Sources/Input` | `KeyboardInput` + `KeyboardLayout` + `KeyEffects`, `PointerInput`, `TrackpadPressure` (raw multitouch pressure, Force Touch), `CursorLayer` |
| `Sources/Sensors` | `MotionSensor` — receives the IMU stream from the helper |
| `Sources/Feedback` | `TrackpadActuator` + `HapticDirector` |
| `Sources/UI` | `OverlayWindow`, `SettingsPanel`, `MenuBarIcon` |
| `Sources/Shared` | Code compiled into more than one binary: `IMUWire` (helper ⇄ app), `JellyShape` (both icons) |
| `Sources/Helper` | `JellyScreenSensorHelper`, the root-only IMU reader |
| `Resources` | `Shaders.metal` (compiled at launch), `Info.plist` |
| `Tools/MakeIcon` | Draws the app icon at build time |

## Rules

1. **One direction of data.** Inputs → `SimParams` fields or `Impulse`s → GPU. Input classes never
   touch Metal; the engine never reads raw events.
2. **Every tunable number lives in `Tuning.swift`.** Strengths there are the values at slider = 1
   and Jellyness gain = 1. Shader constants that define the grid itself (`GRID_K`, radii) are the
   only exception and are commented in `Shaders.metal`.
3. **Every user setting is a `Pref` in `Settings.swift`**, with its default next to it and its name in
   `Prefs.resettable`. The panel binds rows straight to `Pref`s; adding a setting is one row.
4. **GPU structs are mirrored** in `GPUTypes.swift` and `Shaders.metal`, field for field.
   `GPUTypes.verifyLayouts()` traps at launch if the sizes drift.
5. **Threads.** Everything is main-thread except: capture callbacks (`FrameSource`, its own queue),
   sensor socket reads (`MotionSensor`, its own queue) and command-buffer completion (`GPUStats`).
   Each of those guards its shared state with its own lock.
6. **No status text in the UI.** Diagnostics go to `Log` (`JELLYSCREEN_DEBUG=1` for verbose).
7. **No permission prompts beyond Screen Recording.** Keys are polled with `CGEventSource.keyState`, clicks come from NSEvent
   global monitors, and pressure comes from the raw multitouch driver. Event taps are not used, because they need
   Input Monitoring or Accessibility. Root doesn't bypass these privacy rules, so elevating wouldn't help.
8. **Never black out the screen.** The overlay is transparent until a real frame arrives, the
   capture only accepts complete frames, and the overlay window is always excluded from capture.

## Conventions

- **uv space:** (0,0) top-left, (1,1) bottom-right of the display, y grows down. Positions below the
  screen (y > 1) are where the keyboard is.
- **Jelly field:** xy = displacement (uv), zw = velocity (uv/s). A pixel shows the screen at
  `uv − displacement`.
- **Impulses** are specified by the velocity kick `dv` they deliver at their centre, so strengths
  don't depend on how long they last.
- **Physics** runs at a fixed 120 Hz regardless of the display's refresh rate.

## Screen motion, in short

For each captured frame, luminance at two scales feeds Lucas-Kanade optical flow. The flow's
residual separates *motion* (change the flow explains — dragging, scrolling) from *fresh content*
(change it can't — a window opening, a scene cut). Motion becomes per-cell velocity and
acceleration; regions that are always busy (video) are habituated away. A wide blur turns all of
it into body-sized forces: the jelly trails moving things, is pushed back when they start, thrown
forward when they stop, and bulges where new content appears. When the screen holds still,
ScreenCaptureKit sends nothing, so "settle" passes feed zero motion — that's what makes stops land.

## New content popping in

A separate fine map, with cells of about 4 pt, compares full colour between frames. A change counts as an *appearance* only where the motion analysis on that same frame sees no movement, so drags, scrolling and the background revealed behind a moving window never pop. Each appearance gets two decaying envelopes, a fast one and a slow one. Their difference rises instantly, dips slightly negative, then settles. The negative gradient of that energy, smoothed with a gaussian, becomes a small displacement in the final render, so the content right around a new letter bulges out, overshoots a little and settles in about 0.3 s. This happens at render time, not in the physics grid: the grid's springs are far too stiff to localise anything the size of a letter.

## Performance

- **Idle frames are skipped.** If there's no new screen frame, the jelly is at rest (max velocity on the GPU below `Tuning.restVelocity`) and no input changed, `draw` returns before taking a drawable. The window keeps the last frame, which is pixel-identical.
- **The display shader does one filtered lookup per pixel.** `prepK` packs displacement and divergence per grid cell into a half-float texture after physics, so each pixel does a single hardware-filtered read instead of 20 manual reads. Resting pixels then do a single screen read.
- **Screen analysis only runs on new frames,** or for about a second of settle passes after the screen stops changing.

## The motion sensor

Apple Silicon MacBooks have an undocumented accelerometer + gyroscope behind
`AppleSPUHIDDevice`. Waking it needs root, so the app starts `JellyScreenSensorHelper` through the
standard admin prompt. The helper streams 16-byte `IMUWire.Packet`s over a Unix socket and exits
when the app does. Its log is `/tmp/jellyscreen-imu-helper.log`.
