# Phase 8E current-picture prediction

Parent commit `12562c6` supplies the [unfiltered DDR surface](phase8d_verification.md). Enabling `0x50[6]` now changes the prediction candidates and active L0 list. It does not alter v1 or the v2 reset format. The [runtime guide](runtime_video_interface.md) gives the register and allocation rules.

## Selection and reference identity

1. The encoder tests one explicit 2N×2N current-picture prediction on an 8×8, 16×16 or 32×32 leaf. The primary candidate comes from the four-sample hash lookup. A miss tests a horizontal displacement of `−(size+3)` luma pixels. This bounded search can miss a better copy. A hit alone never selects a mode.
2. `ibc_amvp` derives candidate zero from the full leaf's neighbours. It prefers exact current-picture A candidates, then compatible long-term A, then exact B. An available A disables the scaled B search. Only long-term collocated motion is eligible for a current-picture target. The current picture is distinct from every temporal slot. Spatial and temporal records store its vector in signed luma pixels to preserve wide displacement. Other motion records retain quarter-sample units.
3. The signalled `use_integer_mv_flag` is zero. Under H.265 8.5.3.2.1 the current reference still uses integer luma MVD. The encoder subtracts the arithmetic right shift of the quarter-sample predictor by two. It rejects differences outside the signed 12-bit FIFO range. The candidate must satisfy the independent slice, tile, picture, coding order and diagonal availability constraints in equations 8-104 through 8-106. Odd 4:2:0 displacements expand the bounds before the surface issues reads.
4. `ibc_prediction` obtains committed 4×4 pre-filter blocks. Its separable half-chroma interpolation uses the four weights −4, 36, 36, −4 divided by 64. The two-dimensional path retains intermediate precision until final rounding and clipping. The trial scores all planes with SAD and an estimated syntax cost using Q8 lambda. A winning prediction with zero residual excludes PCM. Other PCM choices keep their raw replay.
5. The selected prediction replays from a synchronous local store in transform-tree order. Each IBC PU uses explicit uni-L0 motion. Temporal merge evaluation keeps the prefix before the first current-picture entry and preserves decoder indices. A rejected temporal merge cannot re-enter through the legacy sub-PU fallback.
6. An IDR with current-picture prediction uses P slice syntax while retaining IDR picture management. Subsequent P and B slices append the current picture to L0. L1 stays temporal. The weight syntax and datapath exclude the current entry, including when L1 MVD is zero. Deblocking receives quarter-sample vectors, temporal slot IDs 0 through 7, inactive ID 8 and current-picture ID 9.

## Directed tests

The nine new benches are registered in `scripts/extended_checks.py`.

| Check | Observed coverage |
|---|---|
| Availability and vector arithmetic | 12,026 vectors, 4,864 legal, 1,805 odd 4:2:0 |
| Prediction | 34,944 samples, 3,044 reads, 1,344 horizontal, 1,344 vertical and 4,032 two-axis fractional samples, 33 clips |
| Current-picture AMVP | 15 cases including a 1,900-pixel displacement |
| Trial and replay | 11 cases, 284 reads, 2,112 replay samples |
| Temporal isolation | Five cases covering spatial and collocated classification and merge eligibility |
| Deblocking | Eight temporal slots, L1, identical copies, one-pixel difference and both CTU borders |
| Header syntax | Ten IDR, P and B configurations with temporal-only weights |
| Reference index syntax | 22 truncated unary cases across asymmetric lists |
| Registered reconstruction writes | 6,144 pixels with overlapping fill and drain, gaps and alternating banks |

## Decoder evidence

The [machine-readable results](phase8e_prediction.json) include the emitted stream and reconstruction hashes. The stock HM-16.21+SCM-8.8 decoder independently reconstructed every stream. A separate instrumented build at the same revision supplied the per-picture selections and the ordered context, bypass and termination bins. The bin check compares bin type and value after expanding grouped bypass bins. PCM raw samples are covered by the planar comparison.

| Suite | Cases | Pictures | Planar bytes | Result |
|---|---:|---:|---:|---|
| Storage and boundaries | 7 | 7 | 230,976 | 110 coded copies and `max_diff=0` |
| Prediction | 13 | 18 | 319,488 | 226 coded copies, 447,396 matching bins and `max_diff=0` |

The storage tests counted 7,908 DDR writes, 162 remote reads, 3,266 local responses and 436 seed matches. The disabled case had no surface traffic. Independent slices and single-CTU tiles had no remote reads. The dependent segment case observed seven. All enabled storage cases selected at least one copy.

The prediction cases exercised 100 IDR, 85 P and 41 B copies. Of those, 23 exceeded the displacement range of a 12-bit quarter-sample record, 46 had odd 4:2:0 displacement and 112 used pictures with weighted temporal prediction. The nonconstant horizontal chroma case alone exercised 18 odd copies. These categories overlap.

The 8-bit P regression originally resolved merge index zero as temporal motion in hardware and as current-picture motion in SCM. The first mismatched CU was at (32,32). The corrected encoder uses the saved full-CU merge eligibility and suppresses the legacy fallback when IBC is active. The repaired 8-bit unweighted and weighted streams matched 124,734 and 147,919 bins respectively.

Run `python scripts/ibc_checks.py --build-dir <external-build> --scm-decoder <stock-decoder> --trace-decoder <traced-decoder>` for both suites. Omitting the trace decoder runs only the storage suite.

## Compatibility checks

All 55 Python tests passed. The extended suite ran 183 benches, including the nine checks above. Its HM 18.0 probe reconstructed 12,288 bytes with `max_diff=0` and 4,602 samples above 1,023. The file inventory reported 97 modules and three headers. The v1 and v2 packaged RTL copies each matched all 100 files by SHA-256.

Stock SCM verified the 78 accepted AXI/core configurations and six three-picture cases. The AXI tests rejected 178 invalid STARTs. The 2,042 zero-valued Palette flags in this suite cover signaling only. The 13 prediction cases above provide the positive IBC evidence.

Both Main10 wrappers passed the 19 legacy cases, 17 conformance streams and four AXI sequences. The 164 format decodes, seven chroma switches and 16 RExt streams passed. The 48 RExt frames totaled 3,086,208 bytes. The directed regressions observed 2,140 intra bypass, 2,572 intra transform skip, 720 inter bypass and 423 inter transform skip RDPCM blocks. The CCP tests exercised 7,600 inverse predictions, including 1,791 zero-CBF Cb and 1,903 zero-CBF Cr blocks.

The 136×136 and 1920×1080 Main10 streams and reconstructions matched between wrappers. At 1080p each produced 2,119,033 encoded bytes and 6,220,800 reconstructed bytes. The v2 lossless 12-bit 4:4:4 case matched all 12,441,600 bytes and preserved 4,660,512 samples above 1,023. The [8B baseline](phase8b_baseline.json) retained both hashes for 388 runs and all 626 frame intervals. The independent stock SCM and component-safe HM 18.0 checks each reproduced the saved planar bytes for all 388 runs.

Both catalog builds and IP Integrator tests passed. XSim passed reset and bit-bash on 10/10 v1 and 14/14 v2 registers. The v1 audit performed 664 reads and 653 writes. The v2 audit performed 930 reads and 916 writes. Both reported zero scoreboard errors, assertion failures, UVM errors and fatals.

## 1920×1080 synthesis

Vivado 2026.1 synthesized both full wrappers for `xczu7ev-ffvc1156-2-e` at 6.667 ns. The first v2 run failed with WNS −0.190 ns, TNS −1.234 ns and 10 failing endpoints out of 433,474. The path traversed the weighted prediction logic and the final selection mux before the reconstruction prediction RAM. The extended wrapper now registers the prediction write address, data, bank and valid together. v1 retains direct writes. Both final synthesis snapshots matched the verified RTL.

| Wrapper | WNS ns | TNS ns | Failing / total endpoints | OOC estimate MHz | LUTs | FFs | BRAM tiles | URAM | DSPs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| v1 | +0.204 | 0.000 | 0 / 394,801 | 154.727 | 192,318 | 124,240 | 148 | 32 | 215 |
| v2 | +0.230 | 0.000 | 0 / 433,460 | 155.352 | 200,945 | 119,620 | 122.5 | 68 | 259 |

The final endpoint and wrapper checks both printed `PASS 150 MHz OOC setup` for each design. Both had zero latches, critical warnings and errors. The worst v2 path ran from `rd_px_reg` to the read-state enable in `frame_store`. The frequency estimates use post-synthesis register paths. System placement, routing and clock skew remain unmeasured.

Against [8D](phase8d_verification.md), v2 used 1,570 more LUTs, 1,284 more FFs, three additional BRAM tiles and one more DSP. UltraRAM usage was unchanged. The remaining capacity is 29,455 LUTs and 28 UltraRAM blocks. The trial hierarchy used 996 LUTs including 458 for prediction and 272 for vector checks. It used two RAMB36s, two RAMB18s and one DSP. AMVP used 191 LUTs. The directory, probe and surface used 2,077, 173 and 287 LUTs respectively.

For reproduction, use the [8D workflow](phase8d_verification.md#reproduction) with the additional trace decoder argument above. The [8A reference instructions](phase8a_verification.md) describe the stock and instrumented decoder builds.
