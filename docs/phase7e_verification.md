# Phase 7E verification

The v2 encoder enables both residual DPCM modes with `0x50[4]`. It advertises `0x1FFF` at `0x54` and resets to Main 10 at `0x50 = 0x05`. See the [interface and reproduction guide](runtime_video_interface.md) and [per-stream results](phase7e_rdpcm.csv).

## RDPCM coding decisions

With RDPCM enabled, the VPS and SPS use the Main 4:4:4 range extension profile at the selected bit depth (profile ID 4). The SPS retains the input chroma format. The range extension sets both RDPCM flags and keeps extended precision processing disabled. The header bench checks the range extension payload. The stream verifier checks profile compatibility, constraint flags and the RDPCM syntax parsed by HM.

Implicit intra direction follows the component's prediction angle, including 4:2:2 mode remapping. Explicit inter selection compares sums of absolute residuals and horizontal and vertical differences. The 4×4 transform skip candidate uses reconstructed feedback from inverse quantization. The encoder compares nonzero candidates using the sum of absolute levels plus one per nonzero coefficient and charges two more units for explicit inter signalling. This estimate does not model exact CABAC rate. Waiting for each reconstructed sample adds cycles to directional trials.

The entropy path stores the chosen mode with each transform leaf, suppresses sign hiding for directional residuals and retains v1's 186 contexts. The v2 backend includes four extra contexts in initialization and WPP snapshots. IDs 186 and 187 encode luma and chroma presence. IDs 188 and 189 encode direction.

## Directed tests

| Area | Observed result |
| --- | --- |
| Format and headers | All 256 format bytes, four chroma formats with RDPCM off and on at all three depths, 35 luma intra modes at four sizes with the bypass adjustment off and on |
| Prediction and reconstruction | 94 selections, 16,328 paired-path samples including 2,600 extreme deltas, 2,880 skip levels with 1,567 feedback samples, 8,304 streamed transform samples |
| Entropy | 102 syntax cases with 45 flags, 30 directions and 3,423 stalls. The context test checked 624 initialization, update and WPP restore operations across I, P and B slices. |
| Coefficient groups | All 192 group positions across three components in 32×32 transforms |

A fine-stripe lossless 4:4:4 stream exposed a pre-existing error with RDPCM disabled as well as enabled. The chroma group selector discarded the upper two bits, so group 16 reused group 0. The commit path now carries all six group bits. HM matched the corrected fine-stripe case with RDPCM on at 8, 10 and 12 bits and off at 10 bits.

## HM 18.0 results

The 29 directed 64×64 streams covered 53 pictures and 724,992 planar bytes. All reconstructions had the expected length and `max_diff = 0`. The 28 enabled cases accounted for 52 pictures and 700,416 bytes. The remaining stream was the tool-off control. All lossless reconstructions also matched the source. The monochrome cases used the component-safe debug dump described in [7C](phase7c_verification.md).

| Format | Streams | Pictures | Bytes | Implicit bypass | Implicit skip | Explicit bypass | Explicit skip |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4:0:0 | 6 | 12 | 81,920 | 246 | 584 | 36 | 11 |
| 4:2:0 | 6 | 12 | 122,880 | 342 | 642 | 204 | 192 |
| 4:2:2 | 6 | 12 | 163,840 | 438 | 686 | 372 | 200 |
| 4:4:4 | 11 | 17 | 356,352 | 1,114 | 660 | 108 | 20 |
| All | 29 | 53 | 724,992 | 2,140 | 2,572 | 720 | 423 |

Each format and depth exercised all four classes in an I/P pair of tests with AXI backpressure. The least active cases still coded 82 implicit bypass, 185 implicit skip, 12 explicit bypass and two explicit skip blocks in their respective tests. There were 3,565 horizontal and 2,290 vertical blocks. The backend emitted 1,143 explicit directions and seven eligible inter blocks explicitly disabled RDPCM.

Counters advance on the first accepted last-position bin of a coded block. The CSV separates these counts from the 7,772 forward skip trials and 3,039 wins. Bits 0 through 3 of `sizes` indicate implicit bypass at 4×4 through 32×32. The fine and medium fixtures produced masks 9 and 7.

### Additional WPP stress cases

Two 128×128 streams each coded three pictures at QP 18 with the same `stripe` pattern. Both used `layout=0x100`, `+GOP=2`, `+STALL_DPB` and `+STALL_OUT`. Each picture contained two segments starting at raster addresses 0 and 2. HM parsed WPP, one dependent segment per picture and an I/P/B decoding order. Each row was a separate segment with no additional entry-point offsets. Both streams passed the picture hash, output length, sample, segment and escaped-substream checks.

| Format | Mode and extra argument | Encoded bytes | Planar bytes | Implicit / explicit RDPCM |
| --- | --- | ---: | ---: | ---: |
| 10-bit 4:2:0 | `mode=8`, `+P5=5f` | 18,495 | 147,456 | 1,025 / 205 skip |
| 12-bit 4:4:4 | `mode=10`, `+P5=1b` | 104,881 | 294,912 | 781 / 12 bypass |

These two longer stress runs are separate from the 29-case matrix. Reproduce them with `rdpcm_checks.check` using `Stream("skip", ...)` and `Stream("bypass", ...)` respectively, in a separate output directory.

## Regression gates

- With RDPCM off, all 75 streams matched the prior 7B, 7C and 7D hashes. HM and RTL agreed on all 99 pictures and 3,173,560 displayed bytes. The same run exercised 3,804 paired 4:2:2 transforms and 90 full 32×32 4:4:4 transforms. The monochrome counter reported zero chroma traffic. All 15 no-reset AXI cases matched their corresponding core streams and reconstructions.
- The v1 and reset-v2 builds each passed 19 legacy streams, 17 conformance streams and four AXI sequences. The v1/v2 comparison and the [7A reference](phase7a_main10.csv) matched. AXI reconstructions are HM digests because that bench exposes the bitstream only.
- Directed regression passed 105 Icarus cases, 19 ModelSim cases and 26 Python tests. The earlier suites passed 11 and nine directed cases, all 14 remediation checks, the upload test and nine small AXI tests.
- UVM reset and bit-bash passed 10/10 on v1 and 14/14 on v2. The CABAC scoreboard matched 1,266 bytes. HM decoded the 235-byte SoC stream to 12,288 bytes.
- Both Vivado IP catalog checks passed. The canonical manifest contains 85 matching single-module files and three headers. Both source mirrors matched 88/88 SHA-256 pairs.
- The next scheduled synthesis checkpoint is 7F. The [7D timing and utilization](phase7d_verification.md) predate RDPCM.
