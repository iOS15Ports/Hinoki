# Metal drawable A/B and default-backend check (2026-12-29)

Branch test only. Per-commit audit + owner review before any merge.
No upstream PR. Power/frame-time effects below are unmeasured.

## Default backend: verified, unchanged

- `vita3k/config/include/config/state.h`: `backend_renderer = "Vulkan"`.
- `vita3k/app/src/app_init.cpp` `set_backend_renderer()`: Apple defaults to
  Vulkan; native Metal only when `V3K_RENDERER=metal` (set by the iOS app)
  or the config string is `METAL`. A present non-metal env value overrides
  a `METAL` config.
- `vita3k/ios/ui/LibraryModel.swift` `Renderer.effective()`: per-game
  `v3k.renderer.<titleId>` wins, else global `v3k.renderer == "metal"`,
  else Vulkan. Metal is labelled experimental; some effects may be
  missing. Frame generation needs Metal; MetalFX also needs iOS 16+,
  so it is not an iOS 15.6 benefit.
- Decision (GPT Codex audit, public survey): keep Vulkan/MoltenVK as the
  default, keep Metal experimental and per-game selectable, do not
  auto-switch and do not migrate saved choices. BC is not a reason to
  flip: Vulkan forces BCn CPU decompression on iOS, Metal gates BC at
  iOS 16.4. Promotion needs representative titles/devices with effect
  parity, stability, no latency/frame-time regression, and a repeatable
  energy or performance advantage at equal quality.

## This branch: opt-in two drawables

`vita3k/renderer/src/metal/renderer.mm` `MetalState::create`:
`V3K_METAL_TWO_DRAWABLES=1` sets `maximumDrawableCount = 2`; unset or any
other value keeps the previous `3`. Nothing else changes: queue cap,
present timing, `free_screens` signalling, renderer selection, saved
settings and the Vulkan path are untouched. Lossless, no new API
(iOS 15.6 / Metal 2.4 ceiling unchanged), trivially reversible.

Hypothesis: two drawables may limit producer run-ahead and drawable
residency. Counter-risk: it may only block `nextDrawable`, starve the
GPU or hurt pacing. That is what the A/B must discriminate.

## Device A/B protocol (not yet run)

Same binary, native Metal both arms, same iOS 15.6 device, same save /
inputs / camera / duration, fixed brightness, resolution, pacing target
and settings, frame generation off. Warm caches equally, comparable
battery/thermal start, alternate A/B and B/A, include sustained runs and
background/resume. Verify the flag actually reaches the process and the
layer count changes (invalid value must stay 3); otherwise invalid.

Record: aligned lossless frames / gameplay state, delivered and emulated
frame counts, frame-time tails, missed presents, drawable occupancy and
acquisition waits, CPU/GPU time, thermal state, and integrated energy
(calibrated setup) as average power and energy per emulated frame at
equal work. Establish baseline run-to-run variation first. Accept only a
repeatable improvement beyond noise with the predicted mechanism and no
quality/stability/pacing regression. Fewer frames are not savings.

| Build | Device/OS | Scene | Flag | Drawables seen | Waits | Pacing | Energy/frame | Thermal | Correct? |
|---|---|---|---|---|---|---|---|---|---|
| | | | unset | | | | | | |
| | | | 1 | | | | | | |

## Ranked next candidates (each default-off, same gate)

1. Depth/stencil `storeAction=DontCare` only for aspects proven dead
   (later passes, sampling, copies, cross-scene reuse; `depth_load`
   becomes true, so a clear on entry proves nothing).
2. Fold the separate GXM mask clear into the consuming pass when target,
   extent, channels and value are identical with no intervening use.
3. Reuse immutable per-draw copies within a submission (tracked writes/
   aliases; pointer equality is not enough).
4. Private storage for immutable, frequently reused GPU-only uploads
   (staging cost counted; mutable/CPU-visible stays Shared).
5. Direct-to-drawable present only on exact format/size/coverage/
   composition equivalence. Queue-cap and surface-sync changes only
   after tracing; never skip required writeback.

## CI boundary

CI proves the Apple iOS target compiles/links with `VITA3K_HAS_METAL=1`
and the Vulkan fallback included, MinOS unchanged. It does not prove
flag delivery, drawable behaviour, visual parity, thermals or energy.
