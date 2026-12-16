# Phase 7F verification

The v2 wrapper supports cross-component prediction (CCP) on 4:4:4 at 8, 10 and 12 bits. It reports `0x3FFF` in the capability register. The reset format remains `0x05`. See the [interface guide](runtime_video_interface.md) for programming and reproduction and the [stream matrix](phase7f_ccp.csv) for counters and SHA-256 digests.

## Residual path

For each eligible transform, the encoder compares the sum of absolute residuals at alpha 0, ±1, ±2, ±4 and ±8. Zero wins ties. The search excludes candidates with a corrected magnitude above 16,383 so the next signed 16-bit RDPCM difference remains representable. This estimate omits the exact entropy cost. A corrected residual replay adds one sample cycle per pixel plus selection latency.

The luma store captures the inverse residual before adding the predictor and before sample clipping. A 64×64 CU keeps both 32×32 and 16×16 trials at full CTU coordinates. Smaller CUs index separate banks by transform size and use coordinates within a 32×32 region. Restoring an RQT parent restores the CBF for its slot. The encoder reads the bank for the selected transform.

The first lossy ramp tests exposed a luma address alias in a 64×64 inter CU. The initial store reused the same 32×32 region across the four quadrants. A diagnostic HM build and RTL trace agreed on block sizes, alphas and decoded chroma residuals but disagreed on 1,930 luma inputs for the 10-bit QP 18 case. The expanded store passed the quadrant regression. The acceptance runs used the installed HM 18.0 decoder for all 4:4:4 checks.

## Syntax and reconstruction

The SPS signals the range extension under profile ID 4. The PPS range extension enables CCP. The slice syntax uses a separate alpha per chroma plane when the luma CBF is set and the block uses inter or derived chroma prediction. The v2 CABAC backend snapshots 200 contexts including 190–194 for Cb and 195–199 for Cr. All ten CCP contexts initialize with value 154. The v1 count remains 186.

The decoder-facing path orders the truncated unary magnitude and optional sign ahead of the plane's transform skip, RDPCM and coefficient syntax. Zero chroma CBF still requires the scale syntax for an eligible plane. It skips inverse transformation and supplies zero for the decoded chroma residual. The luma contribution `(alpha * rY) >>> 3` is added before predictor addition and clipping, including when the chroma residual is zero. The integrated bench checks the signed arithmetic at each accepted sample, counts actual corrections and compares the count of reconstructed blocks against accepted CABAC syntax.

## Directed checks

- The signed residual test covered 24,480 samples at all nine scales and four transform sizes, including 10,875 nonzero corrections with zero CBF, 10,880 coded samples at nonzero alpha and 128 clipped residuals.
- The store test checked 12,288 samples, all 16 CBF slots, parent restore, CU reset and full-width quadrant addresses. The wider RDPCM mode selector test includes ±8,192 and ±16,383.
- The coefficient syntax test checked 72 cases, both planes, both CBF values, transform skip and explicit RDPCM with 1,399 stalled cycles. The context test checked 2,184 I/P/B initialization, update and WPP restore operations.
- The format bench checked 256 register bytes. The headers cover CCP alone and together with RDPCM, with transform skip signalling on and off.

## HM 18.0 acceptance

All 18 streams used 64×64 input, two pictures, a picture checksum and AXI backpressure. HM and RTL matched sample for sample with exact planar lengths and `max_diff = 0`. Each stream exercised both intra and inter scaling, a nonzero alpha on each plane with zero CBF and an actual change to samples on both zero-CBF paths. Every lossless case reproduced the original planes.

| Depth | Streams | Bytes | Nonzero Cb / Cr | Zero-CBF Cb / Cr | Corrected zero-CBF samples Cb / Cr |
| --- | ---: | ---: | ---: | ---: | ---: |
| 8 | 6 | 147,456 | 1,282 / 1,270 | 586 / 580 | 10,736 / 9,842 |
| 10 | 6 | 294,912 | 1,249 / 1,250 | 583 / 630 | 10,643 / 11,498 |
| 12 | 6 | 294,912 | 1,272 / 1,277 | 622 / 693 | 12,727 / 13,373 |
| All | 18 | 737,280 | 3,803 / 3,797 | 1,791 / 1,903 | 34,106 / 34,713 |

The 7,600 nonzero scales included 6,599 intra blocks, 1,001 inter blocks, 5,923 positive scales and 1,677 negative scales. The bitstream also carried 368 zero scales. The six joint RDPCM and CCP runs exercised 246 implicit and 54 explicit bypass blocks, plus 1,638 implicit and 15 explicit transform skip blocks.

ModelSim rejected the first version's reference to the component register ahead of its declaration. Moving the context selection wire below the register fixed compilation. All final checks use fresh builds of the corrected sources.

## Regression gates

- The 29 RDPCM runs reproduced every [7E](phase7e_rdpcm.csv) activation count and digest. With both tools off, all 75 base cases matched the earlier hashes across 99 pictures and 3,173,560 bytes. They included zero monochrome chroma traffic, 3,804 paired 4:2:2 transforms and 90 full-size 4:4:4 chroma transforms. All 15 no-reset AXI outputs matched their core streams and HM reconstructions.
- The 19 legacy, 17 conformance and four AXI checks passed on each wrapper. The default v2 format matched v1 and the [7A reference](phase7a_main10.csv). The four wrapper reconstruction hashes use decoded AXI streams.
- All 112 Icarus cases, 19 ModelSim cases, 28 Python tests, 11 and nine earlier directed tests, 14 remediation checks, the upload test and nine small AXI tests passed. Both UVM reset and bit-bash checks passed at 10/10 for v1 and 14/14 for v2. HM decoded the 235-byte SoC output to 12,288 bytes.
- Both Vivado catalog tests passed. The canonical file list contains 87 matching single-module sources and three headers. Both packaged copies matched all 90 SHA-256 pairs.

## WPP and dependent segments

Two additional 128×128 streams used three pictures in hierarchical I/P/B coding order with `pattern="opposed"`, QP 18, `layout=0x100`, `+GOP=2`, `+STALL_DPB` and `+STALL_OUT`. Both enabled CCP and RDPCM with WPP. HM decoded 294,912 bytes per case with `max_diff = 0` and confirmed the picture hashes. The segment checker observed raster addresses 0 and 2 for each picture, a dependent second segment and no internal entry points.

| Input | Configuration | Bytes in stream | CCP blocks | Zero-CBF blocks | Samples corrected at zero CBF |
| --- | --- | ---: | ---: | ---: | ---: |
| 10-bit 4:4:4 | `mode=8`, `+P5=5f` | 23,243 | 2,989 | 298 | 6,558 |
| 12-bit 4:4:4 | `mode=10`, `+P5=1b` | 89,598 | 804 | 760 | 12,672 |

## Vivado synthesis

The full wrappers used `xczu7ev-ffvc1156-2-e`, a 1920×1080 ceiling and a 6.667 ns clock. The checker matched each synthesis snapshot against the source tree. Both had zero inferred latches, zero critical warnings and zero unconstrained internal endpoints.

| Wrapper | LUTs | Registers | BRAM tiles | URAM | DSPs | WNS (ns) | TNS (ns) | Failing / total endpoints |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| v1 Main 10 | 193,064 | 124,230 | 148 | 32 | 215 | +0.078 | 0.000 | 0 / 394,783 |
| v2 runtime | 214,193 | 134,849 | 78.5 | 68 | 221 | −2.241 | −163.248 | 258 / 446,047 |

**v1 passed the 150 MHz OOC setup gate. v2 did not meet 150 MHz.** Its launch register was `tq_tu_comp_reg[1]` and its worst endpoint was `u_rdpcm_skip/u_quant/product/DSP_OUTPUT_INST/ALU_OUT[14]`. The 7D v2 figure of −0.387 ns preceded both RDPCM and CCP. These are synthesis estimates, with no placement or routing sign-off.

The v2 wrapper has 16,207 LUTs and 28 URAMs free. The CCP luma store uses four RAMB36 blocks, 146 LUTs and 16 registers. The selector and replay path use one RAMB36, 739 LUTs and 446 registers. The packed CABAC record buffer retains its 16 URAMs. Vivado reported unused high bits on the luma store size ports, which only use the lower size bits for bank selection, and noncritical UltraRAM pipeline warnings.
