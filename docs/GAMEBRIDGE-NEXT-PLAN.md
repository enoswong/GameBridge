# GameBridge Next — ARM64-first local gaming programme
2026-11-29 (HKT). Engineering plan, not a release. Supersedes priority ordering in UNIVERSAL-ROADMAP.md and the 2026-11-27 native-performance plan on this research branch only.

## 1. Mission and constraints
Build an Apple Silicon local Steam gaming platform for iPhone, iPad and Mac. First physical target iPhone 17/iOS 27.3; separate acceptance for iPad and Mac. Optimize sustained playable performance, not peak FPS or a Steam login screen. Preserve access to genuine full Steam alongside native library management. No required PC, streaming, cloud relay or paid remote runtime. No DRM, anti-cheat, sandbox, signing or entitlement bypass. Permitted development signing/JIT only; report blockers rather than silently streaming. No App Store eligibility claim.
User flow: install, prepare components, legitimate sign-in, library, download/update/verify, play, save, exit. Missing-component repair remains automatic within approved scopes. Steam self-updates remain enabled. Native UI is not a substitute for the separate full Windows Steam acceptance gate.

### Primary optimization objective (maintainer direction 2026-11-29)
Maximize sustained local playable performance on each target device at matched game build and image quality. No fixed engine is the presumed winner. Compare real local execution paths; prioritize removing unnecessary x86 client/CEF work, CPU translation and GPU bottlenecks. Security, legitimate authorization, correctness, stability and data preservation are hard gates, not tradeable scoring dimensions. Use the existing engine as the measured comparator, not as a declared fastest implementation. An unavailable baseline means no automatic recommendation; explicit research tests remain possible. Report all unknowns and stop blocked experiments rather than substituting streaming. The thresholds below are promotion gates, not a ceiling on optimization.

## 2. Frozen baseline
- gamebridge-universal ec9932bc14465eafa5039641d84fd3e6eeba5681 remains unchanged.
- gamebridge-native-performance b52ce17bbf1a2aa263b5ce7e59ad75ea673f03d4; Universal Validation 46217212283 and SwiftLint 46217212279 passed. New gamebridge-steamos-research branches from this commit.
- Madeira fbad430410b4075192166172447c859714726de9; Wine ddf92babc5ba71f4586cc4713f5a8eb39f63d39b; FEX 1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a.
- Earlier physical iPhone reached Steam store, with Chinese squares, stalls, poor performance and no verified playable game. New font aliases/NLS, v3 D3D11 readback and official -applaunch are CI-validated, not device-validated. Historical native IPA builds do not certify current head. FEX VirtualProtect fix passed API-double tests only; opt-in until device verification.
- Preserve signed support catalog, existing signing identity, user data, PE audits, migration helpers, font fixes, OpenGL correction, probes and Windows Steam. No main merge, live catalog change or public binary release.

## 3. Upstream evidence register
Reference snapshots reviewed 2026-11-29; not adopted dependencies:
- Valve Steam Frame https://store.steampowered.com/hardware/steamframe : ARM64 Snapdragon/SteamOS, standalone compatibility game-specific.
- ValveSoftware/Proton proton_11.0 e78e12322b45bb31e95420a98d41e9aa13c2c07f; submodules FEX 14c92681f4d62cf84d901460e0358de09c8847a7, wine 957ac7cfa4f533fe995b3cccdddf9646b25f16f0, dxvk 4ea31ab2500c3f4fb790c3c3b886112348ba32fe, vkd3d-proton b5cecb26d2854208bb63d221357095168710c516. Resolve submodule URLs from pinned .gitmodules. ARM64EC/FEX build and FEX_Config.json are reference; reduced x87/TSO/multiblock are hypotheses, not defaults to copy. Linux Steam Runtime and kernel APIs are not iOS APIs.
- LukeOkk/SteamARM a1ec8346a26ba60eb30b741e3bb536e89df7f5eb, docs/ARM64_FIRST_MIGRATION.md: upstream reports native ARM64 client login window on Mac with V8 JIT, not verified sign-in/library/download/gameplay on that route; ARM64 Proton not working on macOS in that documented milestone. Other x86 paths distinct. No iPhone proof.
- fxgl/steamac 4ab54a99523a2b67974a1f94a6ceef6a4b4c71fd README.md: reports Steam Frame ARM64 SteamOS VM on Apple Silicon Mac via libkrun/Hypervisor.framework, Venus/virtio and MoltenVK or KosmicKrisp; game limitations apply. Mac comparator only, not iOS dependency.
- KhronosGroup/MoltenVK 5189f8de86ec365860f63bf1da736815cfaea5cd README.md: deprecated to community best-effort; still recommended for iOS and Intel Macs, KosmicKrisp recommended on Apple Silicon Mac. Vulkan portability subset, not guaranteed DXVK/vkd3d feature coverage.
- Apple Virtualization https://developer.apple.com/documentation/virtualization : documented Mac VM APIs; no supported iPhone hardware VM assumed.
For each candidate record exact revision, license/SPDX and source obligations, dependency list, required platform APIs, security review, reproduction and blockers. No unreviewed upstream build scripts. No unauthorized Valve/Windows binaries or OS image redistribution.

## 4. Architecture
Proposed boundaries, not completed modules:
- Portable Swift core: extend WhiskyKit/Sources/GameBridgeCore; keep macOS-only APIs out of iOS. Versioned Codable GameRecord, InstallRecord, EngineDescriptor, EngineCapabilities, AuthCapability, LaunchRequest/Plan/Result, SessionEvidence, RepairRequest and PerformanceProfile. No credentials, process execution, arbitrary network or remote native code.
- Platform adapters: iOS/iPadOS signed app and native engine, macOS app. Serialize sessions and repair via lease; engine-specific runtime/prefix directories, explicit save ownership, no shared writable prefix with simultaneous sessions. Preserve data and signing; migration preflight and rollback.
- Store adapter: existing genuine desktop Steam, official -applaunch; audited native library/owned downloads later. Distinguish installed/owned/playable, Steam Guard, account scope/sign-out, cloud conflict. Use legitimate authorization and local protected secrets; no fabricated ownership.
- CPU/API pair: existing FEX WoW64 and ARM64EC Wine iOS engine; individually reviewed Proton-derived iOS variants, not wholesale Linux Proton. Box64 separate future spike. Linux-on-Darwin ELF runtime is a different ABI, not interchangeable with Wine.
- Graphics: existing DXMT/Metal baseline for supported APIs; inventory D3D12 and OpenGL separately. iOS candidate DXVK + Wine Vulkan bridge + MoltenVK, conditional on required features. vkd3d only after feature gates. Mac comparator MoltenVK/KosmicKrisp or VM. Native Metal path first; no private APIs or unlicensed runtime. No universal compatibility claims.
- Selector: platform, architecture, API, required features, game/build, engine revision, resources, security and evidence. Unknown/unavailable must fail closed. No dynamic engine swaps during a session. Manual override among eligible profiles, known-good rollback. No remote executable config.

## 5. Workstreams, dependency gates and acceptance
### P0-A — Establish first playable physical baseline
A1 Rebuild full current research IPA on matching Xcode runner, verify bundle identity, extensions, PE/Mach-O architectures, CJK/NLS/probe resources and hashes; record exact source/SDK/build/signing. No release upload.
A2 Safe upgrade from exact prior overlay, preserve signing/prefix. Physical iPhone confirms new build stamp, permitted JIT and Simplified/Traditional Chinese Steam text (not store images); distinguish GDI, DirectWrite/CEF fallback, registry and NLS.
A3 Standalone x86/x64 execution, v3 D3D11 device and pixel readback, then swapchain/present and shader test with expected pixels, audio/controller/touch. A spawn or screen is not playability.
A4 First owned lightweight Windows title: compare full client, -applaunch and audited native/Dock routes where valid. Legitimate account/Steam Guard/library/download/update/verify/game/save/exit gates independently. If no device access, mark BLOCKED_PHYSICAL_DEVICE, continue independent source work; no readiness promotion.
Exit: full native build and physical first playable game, Chinese UI confirmed, no data loss or secret leakage. Keep failing evidence and rollback if regression.

### P0-B — Portable engine contract (parallel with A)
B1 Tests for idle/preparing/ready/launching/running/stopping/failed, cancellation, lease, retry limits, missing-JIT/license/API/memory outcomes.
B2 Implement portable types and deterministic selector in GameBridgeCore. Only existing adapter initially; research adapters unavailable. Thin platform wiring after tests.
B3 Immutable launch plan and per-engine isolation, source revision and evidence requirements. Reject unknown requirements and unverified automatic selection. No arbitrary launch commands.
Exit: Swift tests and iOS SDK compile; fixtures for concurrency, failure/rollback; existing Steam route not regressed.

### P0-C — Proton/FEX differential
C1 Pinned diff inventory: ISA/JIT codegen, memory ordering, exception/unwind, ARM64EC/WoW64, DLL loading, threading/wineserver, filesystem/network, graphics, Linux-only dependencies. Account for iOS address windows, host/guest page size, JIT policies and thunks. Record patch applicability and license.
C2 Reproduce VirtualProtect error on device with API return/guard checks; isolated builds of both FEX modules. Investigate HOST PC LEAKED INTO STATE.RIP using symbolized traces. Preserve memory protection and synchronization; never disable safeguards to get FPS.
C3 One candidate per experiment, before/after smoke tests and CPU-heavy game. No blanket Proton/FEX replacement; compare exact builds and rollback.
Exit: actual device fix, no baseline regression. If blocked keep stable engine and document cause.

### P1-D — ARM64 Linux Steam feasibility (independent spike)
D0 Inventory SteamARM ELF loader, relocations/TLS/x18, Linux syscalls, memory/page semantics, signals/futex/threading/process model, dynamic loader/glibc, sandbox, network, UI/graphics/audio/input, JIT. Classify supported/adapter-needed/blocked on iOS.
D1 Own minimal static ARM64 Linux ELF fixtures (hello/exit/read/write/mmap/clock) on permitted dev-signed iPhone. Bounds and unsupported syscall failure.
D2 Dynamic ELF/TLS/pthread/futex/signals/dlopen and lifecycle/security review.
D3 Minimal UI/render/audio, resource pressure. D4 genuine ARM64 Steam provisioning from authorized sources; login window then sign-in/library/download/update/game and Proton integration separately.
Exit: actual ARM64 client and playable game at equal settings. Stop at required unsupported primitive, retain SwiftUI+Wine. No dependency of A/B/C on D.

### P1-E — Graphics and sustained performance
E1 Inventory DXMT/OpenGL/D3D12, existing DXMT_IOS_CACHE_DIR, upscaling. Confirm cache writes/invalidation/limits and cold/warm behavior; never delete saves. Rendered swapchain and shader probes first.
E2 Minimal Vulkan/MoltenVK native iOS feature enumeration and shader/present; match exact DXVK extensions/ABI before D3D9/11 game. vkd3d only when capabilities satisfy target.
E3 Render/output resolution, pacing, CPU/GPU/memory/thermal. Fixed settings first, then supported upscale (MetalFX only if actually implemented/tested); no unsafe mid-game resolution changes.
E4 Actual per-frame present timing, dropped frames, p50/p95/p99 and 1% low. Separate shown/submitted/display ticks. Bounded aggregation, not per-frame disk logging; existing 5s windows cannot yield per-frame percentiles.
Exit: equal-quality DXMT vs candidate Vulkan on device; promote only verified compatibility or performance gain.

### P1-F — Library, legitimate account and repair
F1 Existing installed-game picker and official -applaunch; expand verified local/external libraries only after local tests. States installed/owned/updating/unsupported, read-only discovery, no invented app IDs.
F2 Audit Madeira/Porthole sign-in, license, downloads, cloud interfaces; protect secrets, explicit authorization, account switch/sign-out cleanup, resumable verified download; official Steam fallback when uncertain. No bypass.
F3 Keep signed data-only GitHub catalog: signature, scope, expiry, monotonic revision, coherent cohort/hash, license, idle install and rollback. Expand only reviewed schema/installer; no remote native code, arbitrary hosts or commands. Native code requires signed app update. Private key remains local. Explicit redacted diagnostic export.
Exit: legitimate owned game download/update/verify/launch/save/reopen; safe missing-only repair.

### P2-G — Mac-only SteamOS comparator
G1 Audit licensing, entitlement, signed image and disk isolation; evaluate Steamac/libkrun/Venus and Mac GPU options. Official image download, snapshot rollback; no bundled Valve image.
G2 Compare same games on same Mac with Wine vs VM; record overhead and performance. Reuse portable techniques only. Mac success is not iPhone success.
### P2-H — Box64 alternative
H1 Pin and review Box64/BoxiOS ABI/JIT; minimal x64 proof on device. H2 adapter only after permitted working proof and benchmark. No live FEX swapping.

## 6. Benchmark and promotion contract
Every run records device, OS/build, app/engine SHA, game app/build/API, settings and render/output resolution, power/charging/low power, thermal, scene/input script, run ID, cold/warm, client route, duration, launch/license result, crashes, peak memory, frame metrics, input/audio/save. No account IDs/raw private paths. Monotonic time, one session/run. Unknown = null. Same scene/build/settings/device conditions; 1 cold and 3 warm repeats per candidate and baseline. 10-minute functional and 30-minute sustained test; report per-run range, median, first/last five minutes. 1% low = 1000 divided by mean slowest ceil(1%) positive frame intervals in ms. Specify percentile method consistently; missing frame timestamps leave percentiles/1% low unknown.
Proposed engineering thresholds, NOT measured claims: no crash/hang/data loss/critical thermal/authorization/input/audio regression. Initial 30 FPS floor is a title-specific target, not universal promise. Performance promotion requires >=10% median sustained shown FPS gain OR >=15% p95 frame-time reduction, no >5% regression in other metric, no >10% peak memory regression without explicit approval, no stability regression. Compatibility-only promotion for previously unplayable game separately labelled; no FPS claim. Keep baseline, hysteresis and rollback; no automatic promotion based on upstream claims or synthetic tests.

## 7. Delivery order and round protocol
M0 plan/baseline/decision register. M1 current native package + first playable physical game, parallel contracts and Proton diff. M2 device-evidenced FEX fixes and robust launch. M3 legitimate native library workflow and graphics comparisons. M4 evidence-backed selector and thermal/quality profiles. M5 ARM64 Linux go/no-go, optional Mac VM and Box64; no indefinite blocked critical path. M6 iPad/Mac acceptance, distribution/security/license review.
Every round inspect exact HEAD/CI, pick bounded functional task, tests-first where possible, identify pinned sources, verify patch/compile/test separately, record commit/diff/evidence and pass/fail/unknown, then next blocker. No repeating diagnostics if a functional fix is feasible. No production-ready claim or main merge without full acceptance and maintainer approval.
