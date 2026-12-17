# Phase 7 sign-off

**Main10 v1 met the 150 MHz OOC setup requirement.** The v2 design missed the same setup target. Its timing is a characterization result under the approved policy. v2 needs timing work before a 150 MHz deployment. The measurements below cover the full 1920×1080 runtime wrappers.

Version 1 keeps the 32-bit video interface. Version 2 uses a single 64-bit interface for all combinations of 4:0:0, 4:2:0, 4:2:2 and 4:4:4 at 8, 10 and 12 bits. The active-size register remains at `0x4C`. The v2 format register resets to `0x05` at `0x50`, capabilities read `0x3FFF` at `0x54`, and `0x58` holds extended status. The [runtime interface guide](runtime_video_interface.md) includes the packing, memory layout and test commands.

## Final full-frame test

Each row is a lossless AXI encode of one picture with distinct right and bottom edges. The bench sends complete CTUs, repeating the edge for the padded samples. At 1080p this adds 15,360 transfers. HM 18.0 decoded exactly the active planes. Every row passed picture checksums, exact byte counts and a sample comparison to the input with `max_diff = 0`. The [per-case SHA-256 table](phase7i_ceiling.csv) records the encoded stream including the testbench EOS and the HM reconstruction.

| Wrapper | Picture | CTUs | Accepted beats | Stream bytes | Planar bytes | Samples above 1023 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| v1 Main 10 | 136×136 | 9 | 36,864 | 23,582 | 55,488 | 0 |
| v2 Main 10 | 136×136 | 9 | 36,864 | 23,582 | 55,488 | 0 |
| v2 12-bit 4:4:4 | 136×136 | 9 | 36,864 | 101,426 | 110,976 | 32,888 |
| v1 Main 10 | 1920×1080 | 510 | 2,088,960 | 2,119,033 | 6,220,800 | 0 |
| v2 Main 10 | 1920×1080 | 510 | 2,088,960 | 2,119,033 | 6,220,800 | 0 |
| v2 12-bit 4:4:4 | 1920×1080 | 510 | 2,088,960 | 11,539,286 | 12,441,600 | 4,660,512 |

Both sizes produced identical Main10 stream and reconstruction hashes on v1 and v2. The wrapper exposes the coded stream. Its reconstruction digest comes from HM. Separate core tests compare RTL reconstruction directly with HM. The 12-bit 4:4:4 full-frame test uses `0x0B` with RDPCM and CCP off. The tool tests below exercise both extensions.

### Partial CTU fix

The original 12-bit 4:4:4 encode had 1,864 incorrect luma samples in CTU 481. The first difference was at (64, 1024). Both chroma planes matched. The pre-filter dump had the same errors. The final CTU row has 56 active rows. A 32×32 luma transform had valid bottom-left neighbours through reference 55, but the smoothing test read the old column-buffer value 2164 at reference 63. That changed the strong-smoothing decision. The predicted difference from that stale sample reproduced all 1,024 errors in the first transform.

The encoder now limits the extended references to the active part of each CTU before filtering. Luma and chroma use their own sampling intervals. The mode search uses the corresponding limits on its reduced grid. Existing availability checks still prevent reads across blocked boundaries. The new directed bench failed on both original versions at reference 40 in a 40-row tail, where the correct index is 39. The corrected bench checked 1,280 v1 and 4,800 v2 reference positions plus interior and blocked edges. The full-frame rerun used identical input hashes and eliminated all 1,864 errors.

## Phase 7 verification matrix

The branch starts at `cbb3794`. The 7I commit contains this report. Counts below describe each stage's directed runs. Repeated regressions overlap.

| Stage and local revision | Scope | Observed acceptance |
| --- | --- | --- |
| [7A](phase7a_verification.md) `60c3136` | Default ceiling, 64-bit ingress, shared control and DDR | [40 common hashes](phase7a_main10.csv), 128×128 preset, 64×64 fixtures, 256 format bytes and a known 12-bit HM decode. v1 used 32 of 96 URAMs. |
| [7B](phase7b_verification.md) `6e29411` | [4:2:0 depth switching](phase7b_depth.csv) | 15 streams, 21 pictures, 583,680 bytes, 89,328 samples above 1023 and three live switches. |
| [7C](phase7c_verification.md) `c2acd59` | [Monochrome](phase7c_mono.csv) | 18 streams, 24 pictures, 414,915 bytes, 250,752 distinct luma positions and zero chroma DPB traffic. |
| [7D](phase7d_verification.md) `1989c6c` | [4:2:2 and 4:4:4](phase7d_chroma.csv), packed record banks | 42 additional streams, 54 pictures, 2,174,965 bytes, 3,804 dual 4:2:2 TUs and 90 full 32×32 4:4:4 chroma TUs. |
| [7E](phase7e_verification.md) `8fd28a0` | [RDPCM](phase7e_rdpcm.csv) | 29 streams, 53 pictures, 724,992 bytes. Implicit and explicit bypass counts were 2,140 and 720. Implicit and explicit transform-skip counts were 2,572 and 423. |
| [7F](phase7f_verification.md) `c669458` | [CCP](phase7f_ccp.csv) | 18 streams, 36 pictures, 737,280 bytes, 7,600 active blocks and 3,694 zero-CBF blocks with 68,819 corrected samples. |
| [7G](phase7g_verification.md) `bb82059` | [No-reset format matrix](phase7g_switches.csv) | All 144 base-format pairs, 18 RExt settings, 226 invalid STARTs and a return to Main10. All 164 AXI outputs matched 42 isolated references and HM, covering 2,144,256 bytes. |
| [7H](phase7h_verification.md) `b0918f9` | [Hierarchical I/P/B, WPP, slices, tiles and stalls](phase7h_integration.csv) | 16 streams, 48 pictures, 3,086,208 bytes, 24 escaped entry lengths and 10,470 active CCP blocks including 2,688 with zero chroma CBF. |
| 7I, this revision | [Lossless wrapper cases](phase7i_ceiling.csv) and final synthesis | All six wrapper cases passed. The table below gives the fresh results after the reference fix. |

### Checks after the fix

- Both versions passed the 19 legacy streams, 17 conformance streams and four back-to-back AXI sequences. The reset v2 hashes matched v1 and the 7A baseline. Cycle parity was outside the acceptance criteria.
- The 75 base cases, 29 RDPCM cases, 18 CCP cases, 15 earlier format switches and complete 164-output matrix were rerun. HM comparisons used exact planar sizes and zero sample difference. All nine crop cases and both partial-frame 7H streams reproduced their earlier hashes. The other 14 full-CTU 7H cases are recorded at 7H.
- The 4×18-bit CABAC store has two 131,072-record banks. The 7D directed test covered all four tail lengths, 31 coincident seal and accept events, registered reads, 162,559 stalls, overlapping bank transfers, a bank swap and a 73,728-record synthetic burst. This test also ran in the final directed suite.
- The final suite passed 114 Icarus cases, 19 ModelSim cases, 38 Python tests, two earlier suites of 11 and 9 directed cases, 14 remediation checks, the scaling-list upload and nine small AXI tests. UVM reset and bit-bash passed 10/10 for v1 and 14/14 for v2. The CABAC scoreboard matched 1,266 bytes, and the 235-byte SoC stream decoded to 12,288 bytes.
- Each of the 87 modules has its own matching file. The canonical manifest, three headers and both IP source mirrors passed inventory and SHA-256 checks. Both Vivado catalog tests passed. The package metadata includes the updated file checksums.

## Vivado 2026.1 synthesis

The target was `xczu7ev-ffvc1156-2-e` at 6.667 ns. Vivado synthesized both wrappers out of context with 1920×1080 parameters. v1 is `hevc_encoder_axi_top` and v2 is `hevc_encoder_v2_axi_top`. Earlier checkpoints are included to show the impact of adding the runtime tools.

| Stage | LUTs | Registers | BRAM tiles | URAM | DSPs | WNS (ns) | TNS (ns) | Failing / total setup endpoints |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 7A v1 | 192,202 | 122,100 | 148 | 32 | 214 | +0.220 | 0.000 | 0 / 390,388 |
| 7B v1 | 190,257 | 122,074 | 148 | 32 | 215 | +0.071 | 0.000 | 0 / 390,280 |
| 7B v2 | 209,798 | 131,101 | 151 | 32 | 217 | −0.514 | −34.386 | 160 / 422,460 |
| 7D v1 | 192,386 | 124,307 | 148 | 32 | 215 | +0.320 | 0.000 | 0 / 394,946 |
| 7D v2 | 210,712 | 133,939 | 73.5 | 68 | 217 | −0.387 | −31.243 | 141 / 442,586 |
| 7F v1 | 193,064 | 124,230 | 148 | 32 | 215 | +0.078 | 0.000 | 0 / 394,783 |
| 7F v2 | 214,193 | 134,849 | 78.5 | 68 | 221 | −2.241 | −163.248 | 258 / 446,047 |
| **7I v1** | 192,334 | 124,267 | 148 | 32 | 215 | +0.318 | 0.000 | 0 / 394,891 |
| **7I v2** | 215,071 | 134,919 | 78.5 | 68 | 221 | -1.814 | -124.736 | 230 / 446,180 |

Both final builds had zero latches, zero critical warnings and zero errors. The synthesis summaries counted 359 ordinary warnings for v1 and 430 for v2. The CABAC record store used 72 RAMB36 blocks on v1 and 16 URAMs on v2. Total v2 headroom was 15,329 LUTs, 233.5 BRAM tiles and 28 URAMs. The local BASIC license rejected the 7A `xczu19eg-ffvb1517-2-e` probe with Device 21-9575.

| Final wrapper | Worst setup start | Worst setup endpoint |
| --- | --- | --- |
| v1 | `u_hevc_encoder_top/latched_cu_mv_x_reg[7]/C` | `u_hevc_encoder_top/u_recon_unit/pred_sram_reg_bram_0/DINADIN[0]` |
| v2 | `u_encoder/u_hevc_encoder_top/rqt_cu_eff_qp_reg[0]/C` | `u_encoder/u_hevc_encoder_top/u_rdpcm_skip/u_quant/product/DSP_OUTPUT_INST/ALU_OUT[10]` |

The worst v2 path from the effective QP register into the RDPCM transform-skip quantizer has 29 logic levels and 8.274 ns of data path delay. Vivado attributed 4.877 ns to logic and 3.397 ns to estimated routing.

Validate a saved synthesis snapshot with `python -B scripts/check_main10_ooc.py <snapshot>` for v1 and add `--extended` for v2. Each snapshot must include the RTL, manifest, synthesis Tcl and XDC, Vivado console log and reports. The timing figures are synthesis estimates. Board throughput and placed-and-routed timing remain unverified.

## Limits and Phase 8 readiness

- Monochrome uses a private HM 18.0 build with the optional pre-filter dump bounded to valid components. The decoding algorithm is unchanged. Other formats use the installed HM decoder.
- The 10-bit weighted fractional search retains the earlier offset-only scoring to keep five Main10 streams byte-exact. Final motion compensation uses weighted samples at all depths. The chroma mode decision samples a reduced grid. These checks establish reconstruction accuracy for the recorded streams. They do not measure BD-rate.
- The verified multi-format interface and test suite provide a starting point for SCC design. Budget the v2 timing path and remaining on-chip resources before adding IBC or Palette. The slowest partial-frame B-picture CTU took 10,959,010 cycles. Clock closure alone cannot establish real-time frame rate. Phase 8 remains separate and has not started.
