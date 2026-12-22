# tessera-bench

See [CONTRIBUTING](../../CONTRIBUTING.md#performance-benchmarks) for commands,
CI bootstrap and baseline review. Rust provides the CPU measurement worker and
launches the standard-library-only Python collector. `cargo test -p tessera-bench
--release` runs the Python contract tests too, so the required Rust test command
covers schema, adapters, comparison and CLI exit behavior.

## Version 1 fixture contract

| Bench | Fixture and measured work |
|---|---|
| index-search | Temporary on-disk catalog populated with 100,000 deterministic IDs. FTS `landscape` matches 10,000, limit 100. Times the public `Index::search`, verifies 100 returned IDs. Migration/population and warmup excluded. Inspired by the ignored index 100k bench; no facet timing here. |
| sidecar-roundtrip | Default recipe envelope plus selection XMP. Atomically write both (including fsync), read and validate both, compare round trips. The whole round trip is timed. |
| preview-pyramid | 8000×5625 RGB gradient/xor pattern. Each iteration uses a fresh key and builds Half/Quarter/Eighth JPEGs with `PreviewStore::ensure`. Includes source clone, resize, encode and disk I/O, not pattern generation. Checks Eighth exists. |
| pipeline-cpu-l3 | 2048×1536 scene-linear RGB pattern, default DevelopSettings, `render_scaled(..., 8)`, verified 256×192 result. This is the full-resolution CPU reference followed by downsampling to L3, not the cached CFA pyramid or a RAW decode. |
| export-web | Same RGB pattern, one image, JPEG q85, sRGB/default color settings, long edge 2048, Screen sharpening, render scale 1, orientation on. Includes render, encode and publication; excludes fixture construction. Each iteration uses a fresh name. Checks CPU actually used and output nonempty. |
| compositor-20-layer | 20 semi-transparent patterned RGBA8 layers, 1024×768, opacity .8, L0. CPU `Compositor::render_level`, composites cleared every iteration. Fixture/history creation excluded. Not the existing 100-layer 20 MP GPU document. |

| cold-start-grid | Reopens the 100,000-row catalog from disk (`Index::open`) and fetches the first 200-row grid page. Stands in for the engine share of cold start to first grid; the app's own `grid_appeared` span comes from `app_timing.py --grid-only`. |
| folder-open | 500 tiny JPEG files in a fresh folder, fresh catalog, `Index::scan` with no-op sidecar/metadata readers. Measures discovery plus indexing, not decode. |
| loupe-step | Next-photo step when the neighbour is prefetched: `PreviewStore::get` of a cached 512×384 Quarter preview and JPEG decode, cycling through 8 keys. |
| slider-frame | 2048×1536 scene-linear RGB, exposure +0.7 EV, `render_scaled(..., 8)`: one CPU-reference slider-drag frame at L3. GPU slider latency stays in the GPU suite (`develop-slider`). |

Each CPU row is the median of five timed operations after one untimed warmup.
The collector forces four Rayon threads and serial execution. Production code's
other thread pools are not overridden. Correctness checks and result disposal
are included in these coarse-grained timings. No hard-coded wall-clock target
assertions are imported from the ignored tests. Existing ignored preview tests
have a 400 ms limit and existing index tests have 100 ms limits; those are not
portable correctness assertions on a shared CI host.

GPU suite (local Metal, separate baseline):

- `tessera-ffi/tests/develop.rs::bench_panel_latency`, Sony ARW, only tone
  exposure, only GPU. Uses the existing warmup and 16 retained drag frames.
  Records median and p90 **engine sink time, not app input-to-display**. It excludes
  Swift input/coalescing, synchronous settings preflight, callback backlog and presentation.
  Verifies Metal in the report and puts the adaptive
  drag level into the fixture ID: a level change cannot masquerade as a speedup.
- `export/tests/gpu_bench.rs::fixture_export_worker`, Sony ARW Web, GPU required,
  lens enabled and full-resolution development (`TESSERA_BENCH_WEB_SCALE=1`).
  Records one decode + render + encode elapsed time. GPU fallback is an error.
  It deliberately avoids the opt-in pyramid export path that failed the Web
  precision gate in M2-21c. This is a single cold measurement, not a median.
- `compositor/tests/bench.rs::resident_100_layers_20mp`, existing mixed-mode
  100-layer 5472×3648 fixture. Records warm full L2 median, 64² dab to L2 median,
  and full L0 median, including completion waits. Requires substantial RAM.

The Develop test discovers the first ARW under `fixtures/raw`, so preflight
requires that directory to contain exactly one ARW named `sony-arw.ARW`. No
fixtures are fetched implicitly. The runner strips inherited benchmark/backend
switches, rejects missing output/skips, logs child output, checks exit status,
and kills the child process group after 540 seconds per command. GPU command
budgets include compilation; CPU measurement excludes compilation. Build GPU
tests first on slow hosts if needed.

## Data and baseline review

Results are a JSON array of rows with exactly `bench`, `fixture`, `metric`,
`value`, `unit`, `backend`, `host`. Values must be finite and positive. Identity
is all fields except value, not array order. Duplicates, missing rows, changed
units/backend/fixtures/host are errors. Version fixture names when changing
input, settings, sample policy or timed boundaries.

Baseline envelope: `schema_version: 1`, `recorded_at` (UTC), `tolerances` and
`results`. Tolerances map metric names (or `bench/metric` overrides) to allowed
relative increases. Missing tolerances are errors. Equality at the threshold
passes. A baseline is never auto-updated by comparison, and recording cannot
be combined with an enabled gate. Recording preserves existing tolerances.
Raw measurement JSON is saved before baseline comparison, including regressions
and missing-baseline failures. Tables and raw subprocess logs are artifacts.

Use a quiet, stable machine; investigate repeatability, load, power state and
thermal throttling before accepting a new baseline. Hosted runners can vary
within a CPU model, so a host label alone is not proof of fixed hardware. The
workflow can target a dedicated runner via repository variables. Bootstrap on
that actual host and review/commit the artifact before expecting nightly gates
to pass. No CI baseline is invented from local measurements.

This is a curated regression suite, not proof that every docs/08 target is met.
In particular it does not test 1M-image searches, 45 MP RAW processing, 100-image
export throughput, app startup, memory limits or AI masks/denoise. M2-17b and
M2-21c measurements provide historical context, not interchangeable baselines.

## Optional batch-export worker proof

Run on a Mac with an already-built `tessera` from this checkout:

```sh
python3 tools/bench/batch_export_workers.py --tessera /path/to/tessera
python3 tools/bench/batch_export_workers.py --policy-only
```

The proof makes six disposable Bayer DNGs and simple exposure XMP snapshots.
It uses the same CLI CPU decode, render, resize and JPEG export everywhere:
one local batch with `--jobs 1`, one with `--jobs 3`, and one split into a local
lane and two logical worker lanes. Each worker runs one CLI subprocess at a
time and can only return a staged result; only the owner publishes, without
overwriting. It checks byte parity between the serial, split and same-revision
retry outputs, ignoring only the generated ICC profile's creation timestamp.
For `--jobs 3`, it checks decoded pixel parity because the wider Rayon pool can
choose a JPEG stream with restart markers. It exercises
a killed subprocess, stale source/recipe and superseded attempt rejection,
and confirms that path-only export does not create an index. Workers use no
app or library directories and open no listeners. This does not change app
job admission or interactive rendering.

Read the JSON estimates and timings separately. Placement compares queue time
+ render/encode + modeled round-trip and transfer cost. A warm lane already
has the exact RAW and recipe snapshot; a cold lane must copy it. The trial
reports source and JPEG byte counts, one real cold file copy, worker CLI wall
time (including startup and staged output), owner publication, and split wall
time (excluding the reported cost of pre-seeding the warm copies). OS cache
state is uncontrolled; simulated network costs are not delays in the timed
trial. The lanes still share a single Mac's CPU, memory, and disk. The CI smoke
test checks behavior, not speed; repeat at relevant sizes on the actual
hardware before making throughput claims.

A peer pilot would need explicitly authorized devices, verified access to the
exact source revision and compatible renderer/dependencies, bounded advertised
capacity and attempt deadlines. Keep the source of truth and output commit on
the owner. Start with low-priority web JPEG batches and prefer local when the
measured saving does not cover dispatch. Do not send viewport/slider work or
give a worker catalog, source, or final-output write access.

## App diagnostics (M2-53)

`app_timing.py` uses a freshly verified `Support/make-app.sh release` bundle and
launches only with `open -g` and `--nonactivating`. See `apps/mac/README.md` for
the commands, output schema limits and exit codes. Do not interpret its nested
instrumented-main-span p95 as a whole-main-thread occupancy percentile. Input and
generation identity remain separate until the Rust FFI exposes the missing causal
join, dequeue timestamp and per-frame residency; null metrics are not performance
passes. Background occlusion can prevent presentation entirely.

On accessory launches macOS may suppress SwiftUI's initial window. Timing mode
therefore hosts the real `ContentView` in a nonactivating, non-key/main `NSPanel`,
ordered behind other windows. This measures a background diagnostic host, not a
foreground-drag equivalent. The runner requires `grid_appeared`; loaded model rows
without a mounted view are a failed run, not a zero-cost first grid.

`test_app_timing.py`, `test_provenance.py`, and `test_performance_foundations.py`
are standard-library Python tests. `TraceChecks.swift` exercises the real trace
buffer without linking FFI, and `LoupeResourceChecks.swift` exercises the actual
renderer resource initialization and retained reuse without creating an app window.
The corresponding XCTest coverage runs with the full Swift test suite.

## CI regression gating

Every pull request runs the `pr-regression` job in `.github/workflows/bench.yml`. It measures
the PR base's crates with the PR's harness, then compares the PR checkout on the same hosted
runner. Slowdowns above 40% are flagged in the step summary and as a workflow warning, but
do not fail the check: hosted macOS timing can swing by more than 2× on unchanged code.
Check the uploaded base and PR results and confirm suspected regressions on stable hardware.
Build, collection, and validation errors still fail the check. The nightly job still gates against a
committed per-host baseline. `bench-baseline-Ruts-Mac-mini-Darwin-25-Apple-M4-threads4-cpu.json`
is the measured local baseline for all ten CPU rows. These are engine microbenchmarks, not
end-to-end UI latency measurements.
