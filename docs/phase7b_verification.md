# Phase 7B verification

The extended wrapper supports 4:2:0 at 8, 10 and 12 bits. The [programming guide](runtime_video_interface.md) lists the format codes, sample packing and test commands. Other formats and RExt tool bits stay disabled in this revision.

## Depth and compatibility checks

| Check | Observed result |
| --- | --- |
| Full encoder and HM 18.0 | 15 cases, 21 pictures, 583,680 planar bytes. All 15 matched the RTL exactly with the required byte counts and picture checksums. |
| 12-bit activation | 89,328 reconstructed samples above 1,023. Each of the five cases exercised the upper bits. |
| Live v2 AXI switches | 12 → 8 → 10 bits without reset, 64×64 ramp per sequence. All three coded streams matched the corresponding core outputs. HM reconstructed 12,288, 6,144 and 12,288 bytes respectively. |
| Main10 default | Both wrappers passed 19 legacy and 17 conformance comparisons against the [7A digests](phase7a_main10.csv). The input, stream, reconstruction and decoder outputs were rehashed. |
| AXI resolution changes | Both wrappers passed all four back-to-back sequences, including the 136×136 input cropped to 132×132. The AXI bench exports coded bytes. Its reconstruction hash comes from HM. |
| Directed RTL | 36 Icarus and 10 ModelSim runs. Includes 22,932 QP cases, 6,240 quantizer vectors, 4,080 IDCT samples, 10,000 MC vectors, 10,000 luma and 5,004 chroma filter vectors. |
| Other regressions | 11 and 9 directed cases, 14 ModelSim remediation cases, 9/9 small AXI tests, scaling-list upload, both UVM tiers, 13 Python tests. RAL reset and bit-bash each passed 10/10 for v1 and 14/14 for v2. |
| Packaging | Both catalog tests passed. The manifest contains 80 single-module files and three headers. All 83 files matched each packaged copy by SHA-256. |

The [case results](phase7b_depth.csv) record the output hashes, counts and maximum sample differences. The mixed 12-bit lossless picture exercised 41 PCM and 14 bypass CUs. The quantizer bench covers QP 0 through 51. The high-QP stream uses QP 51. QP-prime reaches 75. The encoder accumulates squared reconstruction errors in 36 bits before converting to the 10-bit units used by the RQT cost calculation.

## Compatibility decisions and corrected checks

- The original folded fractional motion search used only the offset for weighted candidate scoring. Feeding it interpolated samples changed five Main10 results, even though HM matched each reconstruction. The 10-bit search retains the original scoring so those streams remain byte-exact. The 8- and 12-bit searches use the interpolated samples. Final motion compensation uses the weighted samples at all depths.
- The previous chroma scoreboard used a different threshold table and omitted the Main10 depth multiplier. The same 1,114 mismatches appeared with the 7A RTL. The revised scoreboard uses HM 18.0 `TComLoopFilter::sm_tcTable` and scales by the chroma depth. The MC fixture now explicitly drives its reference request handshake.
- The first v2 netlist reported three `Netlist 29-358` critical warnings on the intra reference register. An asynchronous reset after a 12-bit frame retained 2,048 until the next clock. Reset now drives a fixed 512. Frame start loads the selected midpoint synchronously. The test resets from all three depths.

## 1920×1080 full-wrapper synthesis

Vivado 2026.1 targeted `xczu7ev-ffvc1156-2-e` with a 6.667 ns clock and 0.200 ns setup uncertainty. These numbers are out-of-context synthesis estimates. Placement and routing were outside this checkpoint. The v1 setup requirement is nonnegative slack with no failing endpoints. The v2 results characterize this revision.

| Metric | Main10 v1 | Extended v2 |
| --- | ---: | ---: |
| WNS (ns) | +0.071 | -0.514 |
| TNS (ns) | 0.000 | -34.386 |
| Failing / total endpoints | 0 / 390,280 | 160 / 422,460 |
| CLB LUTs | 190,257 / 230,400 | 209,798 / 230,400 |
| CLB Registers | 122,074 / 460,800 | 131,101 / 460,800 |
| Block RAM Tile | 148 / 312 | 151 / 312 |
| URAM | 32 / 96 | 32 / 96 |
| DSPs | 215 / 1,728 | 217 / 1,728 |
| Register as Latch | 0 | 0 |
| Critical warnings | 0 | 0 |
| Ordinary warnings in synthesis summary | 300 | 354 |

Main10 met the setup target. The extended wrapper missed setup by 0.514 ns. Both worst paths run from bit 8 of the latched vertical motion vector to the prediction SRAM data input in the reconstruction unit. The extended result leaves 20,602 LUTs and 64 URAMs free. The CABAC record buffer still uses 72 RAMB36s in both wrappers.

The report checker rejects stale RTL snapshots, incomplete endpoint coverage, latches and critical warnings. Run `python -B scripts/check_main10_ooc.py <snapshot>` on the Main10 run and add `--extended` on the v2 run. Each snapshot contains the input RTL and synthesis sources, the Vivado console log in `console.txt` and reports under `synth/vivado_output/`.
