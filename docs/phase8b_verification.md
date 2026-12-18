# Phase 8B timing and resource checks

Work starts from `aeb709d`. The synthesis target is the 1920×1080 AXI wrapper on `xczu7ev-ffvc1156-2-e` with a 6.667 ns clock and 0.200 ns setup uncertainty. Resource and timing numbers here are for out-of-context synthesis. Physical implementation has separate routing and clock-tree costs.

## Isolated forward quantizer change

The first synthesis changed only the `PREPARE_TU_SCALE` parameter on `rdpcm_skip.u_quant`. The parent starts the TU one rising edge before the first coefficient. The quantizer registers the QP-derived multiplier on that edge. Scaling-list weights continue to follow the individual coefficient index.

| v2 synthesis | WNS (ns) | TNS (ns) | Failing endpoints | LUTs | FFs | BRAM tiles | URAM | DSP |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| [Original](phase8a_verification.md) | −1.814 | −124.736 | 230 | 215,071 | 134,919 | 78.5 | 68 | 221 |
| Forward scale prepared | −0.638 | −53.819 | 184 | 213,609 | 134,919 | 78.5 | 68 | 221 |

Vivado reported 446,220 setup endpoints in the isolated run. The clock-scoped failing-endpoint list reconciled with the summary. Its SHA-256 is `f20b3773dd840b1479b83aa0a9b74aa6f2e5e9e17c73ffe6e0fac5b3f96432e3`.

| Source | Destination | Endpoints | Worst slack (ns) |
|---|---|---:|---:|
| TU component | RDPCM inverse quantizer product | 46 | −0.638 |
| FME tile index | SAD absolute differences | 128 | −0.387 |
| MC PU select | Prediction RAM bank 0 | 7 | −0.119 |
| MC PU select | Prediction RAM bank 1 | 3 | −0.119 |

The isolated run removed all 48 forward quantizer failures. The inverse quantizer also has a preparation register. Its first input arrives after the forward quantizer completes. The directed test changes the TU metadata at start and varies the scaling-list weight with every position. It checks 32,832 levels over 2,052 starts, including 19,664 feedback samples that differ from their original predictors.

## Integrated datapath

- The extended wrapper selects one interpolation phase per FME request. Four pipelined eight-tap FIR lanes shift a fixed window through the horizontal and vertical passes. Integer, horizontal, vertical and diagonal candidates retain the signed intermediate used by weighted prediction. The Main10 search keeps its existing offset-only scoring behavior.
- FME reads the saved L0 tile when interpolation starts and registers the final weighted or unweighted prediction before the SAD subtraction. On a nonterminal result the shared filter can accept the next point immediately. The returning prediction's index stays in `score_pt` until its cost retires four clocks later. The shortest new interpolation takes nine clocks. The final point drains before advancing the tile or selecting a winner.
- Final motion compensation captures the reference weights and bi-prediction decision with the input window. A simulation assertion checks that the selection still agrees at the interpolation output.
- The streaming transform writes four elements per cycle to a separate bank for each row. At the end of pass one, the first four columns of the last row are available before the first synchronous column read. The remaining writes advance faster than the column reader. The direct transpose and original filter remain available in the Main10 wrapper.

## Directed verification and regression findings

| Test | Coverage |
|---|---|
| `tb_fme_luma_filter` | 1,920 blocks covering all 16 phases at 8, 10 and 12 bits, 815 negative intermediates and 7,639 samples above 1,023 |
| `tb_fme_search` | 144 searches, 2,754 per-candidate SAD comparisons, 297 nonzero weighted BI costs, 539 stalled requests and 2,184 overlapping requests |
| `tb_transpose_ram` | 21,760 signed samples, 2,240 drain cycles |
| `tb_dct_transpose` | 16,320 DCT/DST values in 48 transforms, 96 clocks of concurrent drain and column processing, identical completion cycles |

An earlier prototype waited for the final row to drain completely before pass two. Its transform values passed in isolation and HM decoded its streams exactly, but the changed schedule altered six signed-off streams. These were the 10-bit and 12-bit `skip` fixtures for 4:2:0, 4:2:2 and 4:4:4. Disabling only folded storage restored all six. The overlap schedule preserves the original DCT completion cycle. The regression now checks both output samples and completion timing.

With the transpose correction and the initial sequential search, the snapshot matched all 29 RDPCM and 18 CCP stream and reconstruction digests, planar lengths and HM 18.0 decodes. It committed 2,140 intra bypass, 2,572 intra transform-skip, 720 inter bypass and 423 inter transform-skip RDPCM blocks. The CCP runs exercised 7,600 inverse predictions, including 1,791 zero-CBF Cb and 1,903 zero-CBF Cr blocks.

## Search scheduling

The first v2 schedule waited for every SAD before issuing another point. Its 10-bit 4:4:4 dependent-segment stream and 294,912 reconstructed bytes matched the reference, but three CTUs exceeded the 8,000,000-cycle integration limit. The test uses the existing limit in `rext_integration.check_progress`.

| Picture 1 CTU | Original | Sequential shared filter | Overlapped filter |
|---|---:|---:|---:|
| 0 | 7,124,134 | 7,642,056 | 7,177,454 |
| 1 | 7,666,322 | 8,201,495 | 7,717,964 |
| 2 | 7,590,392 | 8,128,121 | 7,644,533 |
| 3 | 7,573,831 | 8,109,608 | 7,626,242 |

The new schedule met the cycle budget. All 294,912 reconstructed bytes matched HM 18.0 with `max_diff=0`. The stream and reconstruction SHA-256 digests matched the signed-off fixture.

A separate deterministic test used two response cycles and refused requests on every third clock. The original search took 55,166 clocks, the sequential shared filter 67,728, and the overlapped version 56,940 for 144 searches. The checked-in randomized test also guards against overwriting a pending score, returning a cost without a prediction, or completing before the last cost retires.

## First integrated timing diagnosis

The first integrated v2 synthesis snapshot used the sequential shared filter and the original frame-weight and RDPCM decision logic. It reported 196,827 LUTs, 117,031 FFs, 110.5 BRAM tiles, 68 URAMs and 257 DSPs. The shared filter used 2,739 LUTs and 36 DSPs in the wrapper. The transpose used 1,332 LUTs, 467 FFs and 32 RAMB36s.

This snapshot failed acceptance. It recorded a `Common 17-1257` directory creation error during worker startup. The DCP report showed WNS −0.195 ns, TNS −2.067 ns and 33 of 414,625 endpoints failing setup. The register-to-register estimate was 145.730 MHz. The reconciled endpoint table has SHA-256 `7390d2e885543d747a4854663307faddd51bd2687780603b9e691d367dfacab0`.

| Source | Destination | Endpoints | Worst slack (ns) |
|---|---|---:|---:|
| GOP frame POC | Weight table | 6 | −0.195 |
| CCP pair RAM | RDPCM raw cost | 9 | −0.058 |
| CCP pair RAM | RDPCM horizontal cost | 9 | −0.058 |
| CCP pair RAM | RDPCM vertical cost | 9 | −0.058 |

The extended wrapper now prepares picture and reference means and gains in `wp_estimator` when the source handshake succeeds. The GOP controller raises frame start one edge later. The weight table and the DPB mean commit on that edge. The 10-bit wrapper retains the direct calculation. `tb_wp_frame` checks 2,304 taps including 327 clipped offsets and reuses referenced slots to check the read-before-write behavior.

`rdpcm_select` registers each absolute difference alongside the preceding sum. The decision includes that last registered sample immediately, even when the next input is invalid. `tb_rdpcm_select` checks 6,800 running sums and 94 selections across all four block sizes.

## Main10 and format regression

The integrated design contains 89 Verilog modules and three headers. Both packaged IPs passed the catalog and block-design checks. Each contains 92 matching SHA-256 pairs and includes each source in both synthesis and simulation. The hardware-reset and bit-bash checks both passed for all 10 v1 registers and all 14 v2 registers. The UVM runs reported zero scoreboard errors, errors, fatals or assertion violations.

The directed runs passed 119 extended Icarus cases, 19 ModelSim cases, the 12-bit 4:2:0 HM smoke test, nine legacy prediction and reference tests and 11 framing and bypass tests. Both profiles passed all 19 legacy, 17 conformance and four runtime-resolution sequences. Across the 80 runs, all stream and reconstruction SHA-256 digests match the 8A reference.

| Main10 profile | Frame intervals | Original cycles | Updated cycles | Intervals with different duration |
|---|---:|---:|---:|---:|
| v1 | 110 | 223,181,344 | 223,181,344 | 0 |
| v2 at reset | 110 | 223,195,462 | 225,021,999 | 70 |

The Foreman fixture has SHA-256 `b809b414253d8e625aa7fe85c4bfa97975f65ee45dc5b582db4960e09ab4791e`. All four original Main10 rate–distortion points were identical in v1, v2 and 8A, for a 0% BD-rate change relative to 8A on this curve.

| QP | Bytes | Rate (kbit/s) | Y PSNR (dB) | YUV PSNR (dB) |
|---:|---:|---:|---:|---:|
| 22 | 4,426 | 354.08 | 43.2491 | 43.9223 |
| 27 | 2,359 | 188.72 | 40.1990 | 40.9219 |
| 32 | 1,370 | 109.60 | 37.0966 | 38.1208 |
| 37 | 748 | 59.84 | 33.7709 | 35.2834 |

The 15 depth, 18 monochrome, 42 chroma, 29 RDPCM and 18 CCP cases matched both archived hashes and decoded bytes. At 8, 10 and 12 bits the 4:2:2 tests exercised 1,234, 1,324 and 1,246 dual chroma transforms respectively. Each depth exercised 30 full-size 4:4:4 chroma transforms.

| AXI ceiling | Profile | Stream bytes | Decoded bytes | Samples above 1023 | Max difference |
|---|---|---:|---:|---:|---:|
| 136×136 | v1 and v2 Main10, each | 23,582 | 55,488 | 0 | 0 |
| 136×136 | v2 12-bit 4:4:4 | 101,426 | 110,976 | 32,888 | 0 |
| 1920×1080 | v1 and v2 Main10, each | 2,119,033 | 6,220,800 | 0 | 0 |
| 1920×1080 | v2 12-bit 4:4:4 | 11,539,286 | 12,441,600 | 4,660,512 | 0 |

## Decoder and cycle lock

The AXI switching run passed 144 ordered format transitions, 18 RExt settings, 226 invalid starts and return to Main10. All 164 decodes matched across 2,144,256 bytes. The 16 RExt integration streams covered 48 frames and 3,086,208 bytes with `max_diff=0`.

The [locked manifest](phase8b_baseline.json) covers all 388 runs, including the two ceiling sizes. The HM 18.0 and stock HM-16.21+SCM-8.8 decoders each matched all 626 pictures, 50,497,624 bytes in total, with `max_diff=0`. Every bitstream and reconstruction SHA-256 matches [8A](phase8a_baseline.json). All eight independent SCM fixtures also reproduced the [reference hashes and activation counts](phase8a_scm.json). Those fixtures exercise the software encoder. The 8B hardware produces Main10 and RExt streams.

| Wrapper | Runs | Intervals | 8A cycles | 8B cycles | Intervals changed |
|---|---:|---:|---:|---:|---:|
| v1 | 42 | 112 | 264,737,687 | 264,737,687 | 0 |
| v2 | 346 | 514 | 1,134,520,282 | 1,141,065,369 | 162 |

The summed v2 cycle count increased by 0.577% across this matrix. Subsequent stages check both cycle locks with the commands below. Use an external build directory containing the legacy, stream, AXI, RExt and ceiling runs. Set `$stockDecoder` to the unmodified SCM executable.

```powershell
python -B -m unittest discover -s scripts/tests
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8b_baseline.json --redecode $decoderBuild
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8b_baseline.json --scm-decoder $stockDecoder
```

## Synthesis reproducibility

The two-worker synthesis with the prepared weight estimator and split RDPCM accumulators reported +0.040 ns WNS, 0.000 ns TNS and zero of 415,452 failing setup endpoints. It used 196,397 LUTs, 117,375 FFs, 110.5 BRAM tiles, 68 URAMs and 258 DSPs. The process console still contained `Common 17-1257`, so the strict checker rejected that run. Its success summary alone was insufficient.

Set `HEVC_SYNTH_THREADS=1` in the Vivado process environment to limit synthesis to one worker on this Windows host. Vivado can still launch a helper. The Tcl script preserves the default of two and rejects invalid settings. The target device, wrapper generics, 6.667 ns period and uncertainty stay fixed.

## Final wrapper synthesis

For each wrapper, the strict checks cover the synthesis console, current sources, resources, timing summary and a separate timing report from the reopened checkpoint. In the commands below, `$snapshot` contains the wrapper's `rtl`, `synth`, console log and coverage directory. Omit `--extended` for v1.

```powershell
python -B scripts/check_main10_ooc.py $snapshot --extended
python -B scripts/setup_coverage.py "$snapshot/coverage" --extended
```

| 1920×1080 OOC | WNS (ns) | TNS (ns) | Failing / total | Estimated MHz | LUTs | FFs | BRAM tiles | URAMs | DSPs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| v1 | +0.077 | 0.000 | 0 / 394,954 | 151.745 | 192,914 | 124,292 | 148 | 32 | 215 |
| v2 | +0.040 | 0.000 | 0 / 415,452 | 150.898 | 196,397 | 117,375 | 110.5 | 68 | 258 |

Both single-worker syntheses passed with zero inferred latches, zero critical warnings and zero errors. All 97 synthesis inputs matched the respective snapshots. The v1 setup margin is 0.241 ns smaller than the 8A reference.

The v2 wrapper uses 85.24% of the 230,400 LUTs, leaving 34,003 LUTs and 28 URAMs. Compared with 8A, it saves 18,674 LUTs and 17,544 registers at a cost of 32 extra BRAM tiles and 37 DSPs. The 40 ps estimated margin warrants repeating the setup check after SCC integration.

| v2 hierarchy | Isolated LUTs | Final LUTs | Isolated FFs | Final FFs | BRAM36 change | DSP change |
|---|---:|---:|---:|---:|---:|---:|
| FME search | 22,658 | 9,054 | 9,033 | 7,699 | 0 | +36 |
| DCT including transpose | 19,452 | 14,657 | 21,772 | 5,232 | +32 | +1 |
| Transpose alone | 5,152 | 1,332 | 16,896 | 467 | +32 | 0 |

The hierarchy comparison uses the first synthesis after preparing the forward quantization scale. The transpose row is included in the DCT totals.
