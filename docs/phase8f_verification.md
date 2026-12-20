# Phase 8F Palette frontend and single-entry coding

The extended wrapper now selects a Palette CU when the entire leaf can be represented by one entry with no escapes. It retains a winning exact IBC prediction. At this checkpoint the emitted Palette index map is inferred. Multi-entry runs and escape samples are exercised by the frontend benches. The encoder does not yet emit those two forms. The [results](phase8f_palette.json) separate the selected CUs from visits to the mode flag.

## Frontend lifetime

* Candidates use the original CTU samples for 8×8, 16×16 and 32×32 leaves. An 8-bit or 10-bit sample triple packs Cr, Cb and Y in descending order. Monochrome candidates clear both chroma fields. In 4:2:0, only even/even luma positions contribute chroma comparisons, escape levels and reconstruction writes.
* The dictionary performs a bounded serial search over the first 64 distinct colors. Singletons and out-of-table colors become escapes. Reused entries precede fresh entries in predictor order. An exact comparison still decides whether a color matches. The search can miss frequent colors that appear late in a complex block.
* The predictor implements H.265 equation 8-79. It appends unused history entries to the current table up to 128 colors. Speculative writes go to a spare bank and a rejected candidate leaves history unchanged. The frontend publishes history in CU order. A third bank holds the state after the last leaf of CTU column 1. A WPP row start restores that state before the first lookup. Independent slices, tile starts and one-column WPP rows initialize with an empty table. Dependent segments without a row restore carry the live state.
* The trial traverses alternating rows in opposite directions under clause 6.5.6. It writes index runs, component-major escape levels and local reconstructed samples. A selected CU replays pixels in raster order within each plane. The syntax reader retains ownership of the descriptors through the final header bin. Delayed arithmetic coding never writes predictor state.
* The direct-sample quantizer uses the SCM 8.8 `TEncSearch` rounding offset at shift `14 + qP / 6`. Inverse scaling uses equations 8-77 and 8-78 and the SCM `TDecCu` reconstruction order. Bypass carries the original sample. A one-entry CU without escapes has no Palette delta QP syntax.
* Deblocking still derives bS and both sides' decisions. The write mask protects the Palette side. Lossy Palette samples remain eligible for SAO. PCM with loop filtering disabled and bypass retain their previous protection for both filters.

## Directed coverage

| Bench | Observed result |
|---|---|
| Escape pipeline | 62,800 outputs, 39,312 suppressed components, 20,592 bypass, 9,620 clips and 442 coded levels above 1,023 |
| Predictor | 16,583 entry checks, 24 restores, full 128-entry history and rejected candidates |
| Dictionary | 198 remaps, all 64 entries reused, singleton and overflow escapes |
| CU trial | 36 trials, 3,912 runs, 752 escape levels and 15,488 replayed samples |
| Header | 43 cases, 16,346 bypass bins and 8,210 stalled cycles |
| Mode flag | 24 flags and 48 stalled cycles, including omission of part mode when selected |
| Filter masks | 580 local, left, top and corner checks across both CTU banks |

A mixed frame initially triggered the original-sample ownership assertion. The transform datapath can be idle between transform units while the preceding CU is still reconstructing. The Palette trial now waits for the complete tree and an explicit source-port grant. The standalone randomized-stall test reproduced the failure before the fix. The repaired half-textured frame selected 32 Palette CUs and matched all 12,288 bytes and 9,903 bins.

## Full-encoder evidence

All 13 streams decoded in stock HM-16.21+SCM-8.8 with `max_diff=0`. The independent trace decoder confirmed the per-picture selections and every ordered context, bypass and termination bin. The harness reported `PASS 13 Palette encodes, 1162 selections, 20818 matching bins`. The archived cases cover all six SCC formats, lossy and bypass CUs, independent and dependent segments, tiles, and WPP with dependent segments on one and three columns. The three-column case puts a different color in the final CTU to expose accidental end-of-row carry.

| Measurement | Count |
|---|---:|
| Palette mode flags | 1,194 |
| Selected Palette CUs | 1,162 |
| Reused entries | 1,090 |
| Selected CUs with bypass | 1,066 |
| Selected CUs without bypass | 96 |
| Luma samples covered by Palette | 96,256 |
| Total decoded planar bytes | 282,624 |

## Regression checks

* 57 Python tests and 189 extended directed bench configurations passed. The HM 18.0 probe decoded 12,288 bytes with 4,602 samples above 1,023 and zero error. ModelSim separately passed the legacy CU syntax checks. The legacy entropy-chain fixture completed with seven output bytes in standalone mode. Its optional `flat_field_qp32.bin` was absent, so that fixture supplies no golden-byte comparison.
* The 19 legacy, 17 conformance and four AXI sequences matched between Main10 wrappers. The 164 AXI HM decodes, seven chroma switches, and 16 RExt streams covering 48 frames passed. The 136×136 and 1920×1080 Main10 stream and reconstruction hashes matched. The 1080p lossless 12-bit 4:4:4 case preserved all 12,441,600 bytes including 4,660,512 samples above 1,023.
* Stock SCM and the component-safe HM 18.0 builds independently reported `PASS 388 runs, 626 frame intervals` against [the locked baseline](phase8b_baseline.json). All 78 accepted settings, 178 rejected STARTs and six temporal sequences passed. The seven IBC storage and 13 IBC prediction results were unchanged from [8E](phase8e_verification.md).
* All 103 modules matched their filenames. Each IP inventory contained 106 unique sources and headers, with full SHA-256 parity. Both Vivado IP catalog and IP Integrator checks passed. XSim reset and bit-bash passed on 10/10 v1 and 14/14 v2 registers with no assertion, scoreboard or UVM errors. Full-wrapper OOC synthesis is scheduled for 8G.

## Reproduction

Run the directed checks first. Use the external build directories and stock and instrumented decoders described in [8A](phase8a_verification.md). See [8E](phase8e_verification.md) for the IBC and legacy checks.

```powershell
python -B -m unittest discover -s scripts/tests
python -B scripts/verify.py --units --build-dir "$build/unit"
python -B scripts/extended_checks.py --build-dir "$build/units"
python -B scripts/palette_checks.py --build-dir $build --scm-decoder $stockDecoder --trace-decoder $traceDecoder
```
