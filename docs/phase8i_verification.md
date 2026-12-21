# Phase 8I screen content coding sign-off

Both 1920×1080 AXI wrappers meet the 150 MHz out-of-context setup requirement on `xczu7ev-ffvc1156-2-e`. The v2 build leaves 23,624 LUTs and 28 URAMs. The 8I commit registers the Main10 reconstruction RAM write port to close the last ten failing setup endpoints. The same register stage was already enabled in v2.

## What the host needs

Use the [runtime interface](runtime_video_interface.md) to allocate the pre-filter DDR surface before enabling IBC. The largest 1920×1080 v2 allocation is **417,054,720 bytes** for 4:4:4 with IBC. The surface adds 16,711,680 bytes at this resolution. Palette alone uses the existing allocation.

* v1 retains its 32-bit Main10 interface. v2 retains the 64-bit input with format reset to `0x05`. Use `0x50[6]` for IBC and `0x50[7]` for Palette.
* Both tools support 4:0:0, 4:2:0 and 4:4:4 at 8 and 10 bits. The 12 base and range-extension pixel formats remain available. SCC with 4:2:2 or 12 bits is outside this profile.
* An SCC stream needs an SCC-capable decoder. The verification uses stock HM-16.21+SCM-8.8 for SCC, with an independent trace build for selection and CABAC comparisons. HM 18.0 and stock SCM both decode the non-SCC controls.

## Stage history

The starting commit is `c382134` on `implement_remaining_algorithm`. Each link records that stage's acceptance evidence.

| Stage | Local commit | Change and observed evidence |
|---|---|---|
| [8A](phase8a_verification.md) | `aeb709d` | Isolated SCM build, eight reference clips covering 28 pictures, 388 baseline runs and 230 failing v2 endpoints identified |
| [8B](phase8b_verification.md) | `d01edbf` | Prepared the RDPCM quantizer scale, rescheduled motion search and changed transpose storage. v2 reached 196,397 LUTs and zero failing endpoints |
| [8C](phase8c_verification.md) | `f8b543c` | SCC profiles, reference list handling and single-reference B prediction. All 256 format bytes tested |
| [8D](phase8d_verification.md) | `12562c6` | Wide-area unfiltered DDR, local forwarding and bounded hash lookup. Seven storage cases included delayed responses and zero disabled traffic |
| [8E](phase8e_verification.md) | `f847da6` | Explicit IBC, long-term reference identity and odd-vector chroma interpolation. 226 copies and 447,396 matched bins |
| [8F](phase8f_verification.md) | `923be9b` | Frontend Palette history, WPP handoff, trials and single-colour coding. 1,162 selections and 20,818 matched bins |
| [8G](phase8g_verification.md) | `b7adb81` | Multi-entry runs, lossy and bypass escapes, QP delta and mixed-edge protection. 1,682 selections and 305,389 matched bins |
| [8H](phase8h_verification.md) | `5413331` | Combined weighted streams and 8×8 fractional bi-prediction correction. 17 cases and 612,084 matched bins |
| 8I | This commit | Registered Main10 prediction writes, final synthesis, reference checks and [rate and cycle measurements](phase8i_efficiency.json) |

## Final verification

The final regression generated fresh streams using the registered write port on both wrappers. SHA-256 checks covered the RTL, headers, canonical file list and full-encoder benches. HM 18.0 and stock SCM independently re-decoded the full non-SCC collection against the 8B cycle and digest baseline. The rows below overlap and should not be summed.

| Check | Evidence |
|---|---|
| Design and packaging | 107 Verilog modules with matching filenames and three headers. Both packages matched all 110 SHA-256 pairs. Both Vivado IP catalog and IP Integrator tests passed |
| XSim UVM RAL | v1 reset and bit-bash 10/10, 664 reads and 653 writes. v2 14/14, 930 reads and 916 writes. Zero scoreboard errors, SVA failures, UVM errors or fatals |
| Directed | 194 extended benches, nine motion and quantization tests, 11 bypass and framing tests, 68 Python tests. The 12-bit HM smoke test counted 4,602 samples above 1023 |
| Fresh Main10 | 19 legacy, 17 conformance and four AXI sequences per wrapper. All 80 runs matched the baseline over 220 frame intervals, with identical stream and reconstruction hashes across wrappers |
| Independent re-decode | HM 18.0 and stock SCM each reproduced 388 runs and 626 frame intervals against [8B](phase8b_baseline.json), with exact planar lengths and `max_diff=0` |
| Non-SCC formats | 15 depth, 18 monochrome, 42 chroma, 29 RDPCM, 18 CCP, 164 switching, 16 combined RExt and six ceiling cases |
| Ceiling | 136×136 and 1920×1080 v1/v2 Main10 hashes agreed. The 1080p streams each contained 2,119,033 bytes and decoded to 6,220,800 bytes. The 12-bit 4:4:4 output matched 12,441,600 input bytes with 4,660,512 samples above 1023 |
| Format control | 30 base/RExt and 48 SCC codes accepted. All 178 invalid STARTs rejected. The 78 accepted streams matched SCM over 1,056,768 bytes. Six additional three-picture controls matched |
| DDR | Seven surface cases, 7,908 writes, 162 remote reads and 3,266 local responses. Zero IBC surface traffic when disabled. The unit test exercised 129 response stall cycles and both AW/W orderings |
| IBC | 13 prediction cases, 226 copies including 46 odd 4:2:0 vectors, 23 far copies and 112 copies on weighted slices. No explicit weights on the current picture |
| Palette | 31 cases, 2,729 entries reused and 2,000 escape component levels. Six lossy and six bypass nonzero QP deltas. No delta on the no-escape control |
| Combined | 43 pictures, 906 copies, 426 Palette CUs, 211 weighted-slice copies and 432 temporal PUs. Stock and traced SCM agreed on reconstruction. The trace also matched all 612,084 bins |
| Fractional bi-prediction | 4,097 directed pairs, 691 restrictions. Integrated tests exercised 172 merge restrictions and 294 explicit trial restrictions before mode selection |

The monochrome and 4:2:0 SCC combinations total 24 distinct bytes **including both RDPCM settings**. Twelve enable RDPCM. These signal profile ID 9 with the 4:2:0 constraint cleared and retain the actual SPS chroma format. The bypass guard applies to chroma QP adjustment. A pending CU QP delta still accompanies bypass Palette escapes.

## Coding efficiency

The [measurement script](../scripts/scc_efficiency.py) uses the deterministic mixed pattern in [scc_integration.py](../scripts/scc_integration.py). It contains screen colours with isolated escapes, repeated texture and directional stripes in a 64×64 frame. The two three-picture tests add a hierarchical B picture, temporal weighted prediction and zero L1 MVD. The benchmark uses the same underlying pixels and coding controls for the four tool settings, with fast mode and artificial backpressure off. The comparison is against the same v2 encoder with SCC off. These short synthetic clips characterize this search policy. They do not estimate savings on general desktop or camera footage.

All 192 streams matched stock SCM. HM 18.0 also matched all 48 SCC-off controls. The [raw results](phase8i_efficiency.json) record source, stream and reconstruction digests, lengths, Y-PSNR, cycles and actual selections. Each of the 32 lossless runs reproduced its input. Every enabled tool won at least once in each corresponding lossless control. IBC traffic and Palette signaling were checked separately from wins.

### BD-rate change at matched Y-PSNR

Each cell gives **QP 22/27/32/37 first**, then **QP 17/22/27/32**. Negative values indicate fewer bytes. The rate measure uses full Annex B bytes at a fixed picture count. Y-PSNR uses pooled luma squared error in display order and the full-scale value for the sample depth. The calculation fits cubic log-rate versus Y-PSNR and integrates only over shared quality. A separate Lagrange interpolation and Simpson integration check agreed within 0.000003 percentage points.

| Format and pictures | IBC only | Palette only | Both |
|---|---:|---:|---:|
| 4:0:0 8-bit, 1f | +1.03% / +0.14% | — / -26.67% | -18.75% / -26.22% |
| 4:0:0 10-bit, 1f | +0.63% / -1.05% | — / -28.11% | — / -26.89% |
| 4:2:0 8-bit, 1f | +0.87% / +0.61% | — / -16.47% | — / -17.51% |
| 4:2:0 10-bit, 1f | +0.67% / -0.17% | — / -17.65% | — / -18.77% |
| 4:4:4 8-bit, 1f | +0.52% / +0.44% † | -30.15% / -30.74% | -29.67% / -31.28% |
| 4:4:4 10-bit, 1f | +0.55% / +0.46% † | -31.02% / -31.98% | -30.49% / -32.52% |
| 4:2:0 10-bit, 3f | +0.03% / +0.04% | -11.76% / -17.86% | -11.58% / -18.78% |
| 4:4:4 8-bit, 3f | -0.06% / +0.11% † | — / -23.01% | — / -23.29% |

A dash excludes a non-monotone comparison. Seven single-picture comparisons used more bytes at QP 37 than at QP 32. In both three-picture 4:4:4 Palette comparisons Y-PSNR rose from about 26.45 to 27.81 dB at QP 37. Keeping all points exposed these reversals. Adding QP 17 for every setting supplied a second common range with 24 usable comparisons. The original 160 bitstream and reconstruction hash pairs repeated exactly. Overall, 39 of 48 comparisons had strictly ordered points.

† The three 4:4:4 IBC-only lossy sweeps had search activity but zero winning IBC CUs. Their differences include changes to slice syntax, reference lists and mode decisions. The combined mode selected copies on all eight clips. On this fixture, most lossy savings came from Palette. The bounded IBC search was much more effective in the lossless tests.

### Cycle cost and lossless size

Each cell gives the **change in core cycles / change in lossless bytes**. Cycles are summed over QPs 22, 27, 32 and 37, from each frame start to completion, excluding source loading. The size comparison uses separate transquant-bypass runs at nominal QP 22. No PSNR is assigned to lossless results.

| Format and pictures | IBC only | Palette only | Both |
|---|---:|---:|---:|
| 4:0:0 8-bit, 1f | +7.31% / -41.73% | +15.27% / -31.36% | +20.53% / -55.09% |
| 4:0:0 10-bit, 1f | +7.10% / -43.66% | +16.51% / -41.09% | +21.64% / -62.82% |
| 4:2:0 8-bit, 1f | +9.27% / -35.40% | +22.44% / -29.38% | +28.76% / -49.58% |
| 4:2:0 10-bit, 1f | +9.29% / -36.44% | +22.69% / -38.69% | +29.00% / -56.63% |
| 4:4:4 8-bit, 1f | +8.71% / -43.58% | -7.42% / -50.32% | -1.32% / -71.32% |
| 4:4:4 10-bit, 1f | +8.69% / -45.12% | -7.68% / -54.76% | -1.60% / -74.36% |
| 4:2:0 10-bit, 3f | +0.46% / -26.99% | -5.17% / -31.41% | -3.43% / -48.98% |
| 4:4:4 8-bit, 3f | +1.61% / -28.49% | -19.95% / -44.22% | -19.04% / -64.93% |

### Main10 control

The existing 128×128 three-frame Foreman fixture retained SHA-256 `b809b414253d8e625aa7fe85c4bfa97975f65ee45dc5b582db4960e09ab4791e`. Both wrappers reproduced the original 8A streams and reconstructions for **0.00% BD-rate change** on this curve. The baseline comparison is against the prior hardware encoder. HM supplied the decoding check.

| QP | Bytes | Y-PSNR (dB) |
|---:|---:|---:|
| 22 | 4,426 | 43.2491 |
| 27 | 2,359 | 40.1990 |
| 32 | 1,370 | 37.0966 |
| 37 | 748 | 33.7709 |

## 1920×1080 synthesis

Vivado 2026.1 ran out-of-context synthesis of the full AXI wrappers on `xczu7ev-ffvc1156-2-e` with a 6.667 ns period and 0.200 ns setup uncertainty. The register-path frequency estimate is `1000 / (6.667 − WNS)` in MHz. These measurements cover synthesis setup timing. They exclude placement, routing and physical clock-tree effects.

| Stage and IP | LUTs | FFs | BRAM tiles | URAM | DSP | WNS ns | TNS ns | Failing / total | Est. MHz |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| [7I](phase7i_verification.md) v1 | 192,334 | 124,267 | 148 | 32 | 215 | +0.318 | 0.000 | 0 / 394,891 | 157.505 |
| 7I v2 | 215,071 | 134,919 | 78.5 | 68 | 221 | −1.814 | −124.736 | 230 / 446,180 | 117.911 |
| 8B scale change only, v2 | 213,609 | 134,919 | 78.5 | 68 | 221 | −0.638 | −53.819 | 184 / 446,220 | 136.893 |
| 8B v1 | 192,914 | 124,292 | 148 | 32 | 215 | +0.077 | 0.000 | 0 / 394,954 | 151.745 |
| 8B v2 | 196,397 | 117,375 | 110.5 | 68 | 258 | +0.040 | 0.000 | 0 / 415,452 | 150.898 |
| 8D v1 | 192,105 | 124,210 | 148 | 32 | 215 | +0.289 | 0.000 | 0 / 394,753 | 156.789 |
| 8D v2 | 199,375 | 118,336 | 119.5 | 68 | 258 | +0.040 | 0.000 | 0 / 430,825 | 150.898 |
| 8E v1 | 192,318 | 124,240 | 148 | 32 | 215 | +0.204 | 0.000 | 0 / 394,801 | 154.727 |
| 8E v2 | 200,945 | 119,620 | 122.5 | 68 | 259 | +0.230 | 0.000 | 0 / 433,460 | 155.352 |
| 8G v1 | 188,797 | 124,227 | 148 | 32 | 215 | +0.230 | 0.000 | 0 / 394,731 | 155.352 |
| 8G v2 | 204,931 | 121,097 | 127.5 | 68 | 263 | +0.220 | 0.000 | 0 / 440,088 | 155.111 |
| 8H and initial 8I v2 | 206,776 | 121,136 | 127.5 | 68 | 262 | +0.212 | 0.000 | 0 / 440,345 | 154.919 |
| 8I v1 before write register | 187,523 | 124,270 | 148 | 32 | 216 | −0.285 | −2.184 | 10 / 394,902 | 143.843 |
| **8I v1** | 187,773 | 124,314 | 148 | 32 | 216 | +0.249 | 0.000 | 0 / 394,843 | 155.812 |
| **8I v2** | 206,776 | 121,136 | 127.5 | 68 | 262 | +0.212 | 0.000 | 0 / 440,345 | 154.919 |

The initial 8I synthesis of the 8H commit found ten v1 setup violations. Each started at `latched_cu_mv_x_reg[1]` and ended at one of the two prediction RAM banks. The path passed through weighted blending and a pair of cascaded DSPs. The fix captures data, strobe, position and bank together before writing the prediction RAM. The residual pipeline provides the required time before readback. Tests covered 6,144 alternating-bank writes and reads at each of 10 and 12 bits. The frame intervals remained identical to the baseline with no changes to timing constraints.

Both final wrapper reports and independent checks on the reopened checkpoints passed with zero failing setup endpoints, latches or critical warnings. The final v2 build uses 89.75% of 230,400 LUTs. It adds 10,379 LUTs relative to 8B and uses 8,295 fewer than 7I. The final v2 hierarchy reports 2,073 LUTs for the IBC directory, 958 for the IBC trial, 1,680 for the Palette trial and 405 for Palette body syntax. These figures include child instances.

## Limits and reproduction

IBC tests one explicit uni-L0 candidate per eligible 8×8, 16×16 or 32×32 square leaf. The hash directory and fallback search can miss matches. Palette uses a hardware rate estimate and horizontal traversal. It emits explicit runs without searching transposed or copy-above alternatives. The restriction of fractional 8×8 bi-prediction is covered by the [8H regression](phase8h_verification.md). The lossless improvements and low-QP savings should be considered alongside the search-only and non-monotone cases above.

Follow [8A](phase8a_verification.md) for the external SCM builds, [8B](phase8b_verification.md) for baseline and synthesis commands and [8H](phase8h_verification.md) for combined tests. Use an external build directory. Run directed tests before integration. The following commands cover the final SCC suites and require the two separate decoder executables.

```powershell
python -B -m unittest discover -s scripts/tests
python -B scripts/verify.py --units --build-dir "$build/unit"
python -B scripts/extended_checks.py --build-dir "$build/units"
python -B scripts/scc_checks.py --build-dir $build --scm-decoder $stockDecoder
python -B scripts/ibc_checks.py --build-dir $build --scm-decoder $stockDecoder --trace-decoder $traceDecoder
python -B scripts/palette_checks.py --build-dir $build --scm-decoder $stockDecoder --trace-decoder $traceDecoder
python -B scripts/scc_integration.py --build-dir $build --scm-decoder $stockDecoder --trace-decoder $traceDecoder
python -B scripts/scc_efficiency.py --build-dir $build --scm-decoder $stockDecoder --jobs 4 --build-jobs 2
```
