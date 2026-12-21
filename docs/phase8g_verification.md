# Phase 8G Palette runs and escapes

The encoder now emits multi-entry Palette CUs with explicit horizontal traverse runs. It signals zero for transpose and copy-above where those flags are present. The encoder can still infer the complete map for one colour with no escapes. [The case manifest](phase8g_palette.json) records decoder comparisons, selection counts and stream and reconstruction SHA-256 values.

## Decision and syntax

* `palette_cost` estimates colour, reuse, run and escape bits. It caps the estimate at planar raw size and compares lossy escape SAD plus estimated rate with the held mode decision cost. SAD is in 10-bit units, using the Q8 motion multiplier supplied to intra search. This is an estimate. It does not run a second CABAC engine or search transposed or copy-above maps.
* The encoder keeps a winning exact IBC match. A scored multi-symbol candidate also yields to other winning IBC trials. When bypass is available the Palette trial uses lossless levels and competes on rate against raw size. The committed CU flag uses the same policy. These choices determine which candidates enter mode search.
* The frontend owns the dictionary, run and escape RAMs until coding and replay finish. `syntax_palette` emits the index count, adjusted truncated-binary indices, copy and transpose flags, QP syntax, run lengths and planar escape levels. `palette_binarizer` holds each bin until accepted. Extended context IDs 200–208 initialize to the SCM value 154 and participate in WPP save and restore. Startup stays at 200 cycles. The Main10 store retains 186 contexts.
* A pending QP delta is consumed only on Palette CUs with escapes, including bypass CUs, in accordance with H.265 §7.3.8.13–15 and SCM 8.8. This also determines the deblocking QP without fabricating a residual CBF. The PPS has no CU chroma QP adjustment list. The syntax bench separately covers the adjustment flag and its bypass exclusion.
* A first Vivado elaboration inferred four implicit nets inside the Palette generate scope. Declaring CU size, bypass and both QP signals before that scope fixed the hardware connections. The OOC checker rejects `Synth 8-11241` and `Synth 8-3848`. Only the corrected source snapshot is used for sign-off.

## Directed verification

The 31 integration cases compare the actual CABAC bin sequence and per-picture selection counts with instrumented HM-16.21+SCM-8.8. They independently compare the planar byte count and samples with the stock decoder. All 305,389 bins and 598,016 reconstructed bytes matched. The first 13 cases reproduced the entire [8F manifest](phase8f_palette.json).

| Coverage | Observed |
|---|---:|
| Selected CUs | 1,682 |
| Bypass selections | 1,438 |
| Luma samples in selected CUs | 204,800 |
| Reused entries | 2,729 |
| Explicit runs in the run and escape fixtures | 36,350 |
| Escape component levels | 2,000 |
| Nonzero QP deltas inside Palette | 6 bypass and 6 lossy |

The 8×8 escape fixture places singletons at (0,0), (3,3) and (6,5). The expected component counts are 3 in monochrome, 5 in 4:2:0 and 9 in 4:4:4. Only the first singleton owns subsampled chroma. All six 8- and 10-bit combinations ran both with and without bypass. The no-escape control emitted zero QP deltas.

Mixed-edge monitoring pairs each attempted p0/q0 luma write with the owning leaf, checks bS = 2 and verifies write permission on each side. In the two-picture fixture 120 attempts bordered ordinary intra CUs and 96 bordered inter CUs. The encoder suppressed 94 changed Palette samples and applied 101 changes to unprotected neighbors. In the exact fixture it suppressed 64 changes on each side of the Palette/bypass boundary. The full decoded pictures matched in both cases.

The symbol bench checked 9,718 symbols and 114,593 bins under 38,056 stalled cycles. The body bench checked 19 cases and 4,644 bins. The scorer bench checked 1,442 decisions, including equal costs, maximum inputs and held decisions. The corrected design passed 11 legacy directed tests, 192 extended benches and 60 Python tests. The standalone ModelSim syntax bench passed. Its companion entropy smoke test emitted seven bytes. The optional flat-field golden file was absent.

Both catalog and IP Integrator checks passed with 109 distinct files per IP, mirrored by SHA-256. The v2 packaging step was repeated with isolated Vivado user data after a startup directory error. XSim reset and bit-bash passed on 10/10 v1 registers and 14/14 v2 registers. Both audits reported zero scoreboard, assertion and UVM errors.

## Regression and synthesis

Main10 parity passed for 19 legacy cases, 17 conformance streams and four AXI resolution sequences. Independent HM 18.0 and SCM 8.8 re-decodes matched the [8B baseline](phase8b_baseline.json) for 388 runs and 626 frame intervals each. The 164 format-switch decodes and all 16 RExt streams had `max_diff=0`. The SCC matrix passed 78 accepted and 178 rejected settings plus six temporal cases. Compared with 8E, hash changes were confined to the 32 Palette-enabled matrix cases and three Palette-enabled temporal cases. The two IBC manifests matched 8E, including 226 selections and 447,396 bins in the 13 prediction cases.

The 1920×1080 Main10 outputs shared the same bitstream and reconstruction hashes. Each decoded to 6,220,800 bytes. The 12-bit 4:4:4 lossless frame matched all 12,441,600 bytes with 4,660,512 samples above 1023. The 136×136 crop tests passed for all three configurations.

Vivado 2026.1 synthesized both full wrappers out of context at 150 MHz for xczu7ev-ffvc1156-2-e. Both had zero critical warnings, errors and latches. An independent endpoint check on each checkpoint confirmed the timing results. Estimated Fmax is based on the register path at synthesis. It does not establish post-route timing.

| Wrapper | LUTs | FFs | BRAM tiles | URAM | DSP | WNS (ns) | TNS (ns) | Failing / total | Estimated MHz |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| v1 | 188,797 | 124,227 | 148 | 32 | 215 | +0.230 | 0.000 | 0 / 394,731 | 155.352 |
| v2 | 204,931 | 121,097 | 127.5 | 68 | 263 | +0.220 | 0.000 | 0 / 440,088 | 155.111 |

The extended build leaves 25,469 LUTs and 28 URAMs. Compared with 8E the total increased by 3,986 LUTs, five BRAM tiles and four DSPs. The hierarchical report attributes 3,278 LUTs to the scorer, 1,549 to the trial including its submodules, 169 to the header and 398 to the body including its binarizer. Hierarchy totals reflect synthesis optimization across module boundaries.

## Reproduction

Use the external build directory and independent stock and instrumented decoders from [8A](phase8a_verification.md). Follow the [8F checks](phase8f_verification.md) for the frontend and the [8E checks](phase8e_verification.md) for the IBC and legacy regressions. The updated command below runs the full 31-case matrix. The directed tests must pass first.

```powershell
python -B -m unittest discover -s scripts/tests
python -B scripts/verify.py --units --build-dir "$build/unit"
python -B scripts/extended_checks.py --build-dir "$build/units"
python -B scripts/palette_checks.py --build-dir $build --scm-decoder $stockDecoder --trace-decoder $traceDecoder
```
