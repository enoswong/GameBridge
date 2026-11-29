# M1 / P0-B — Local engine selection policy, first slice
2026-11-29. Pure Swift policy only; not a wired launcher or an installed engine.
- LocalEngineSelection models platform, architecture, graphics API, exact engine/profile revision, comparable benchmark context, and run evidence.
- Requires a verified local baseline and unique matching evidence. One cold plus at least three warm 30-minute runs, successful authorization/input/audio/save/stability/thermal checks, positive finite measurements and memory budget. Warm medians; maximum memory across all runs.
- Promotion: >=10% FPS or >=15% lower p95, other metric within 5%, peak memory <=110% baseline. Deterministic rank by FPS, p95, memory and key. No evidence => no automatic decision. Compatibility-only promotion is not implemented.
- 17 synthetic XCTest cases run successfully in an isolated Swift 6.2.1 Linux package using the two source files. Full repository/Apple CI remains independently required.
- Trust boundary: records are caller-supplied, not authenticated hardware evidence. Platform adapter, actual per-frame capture, session lease/state machine, rollback, provenance and device evidence remain open. The policy must not directly authorize execution. No FEX, Wine, graphics, Steam client or iOS app changes in this slice.
- Next: complete P0-A native build/device baseline and P0-C pinned Proton/FEX differential. Integrate this policy only after the adapter and evidence gates. No release or main merge.
