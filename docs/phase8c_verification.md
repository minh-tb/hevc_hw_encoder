# Phase 8C screen content signaling

The starting revision is `d01edbf`. The v2 wrapper retains the 64-bit video interface and reset format `0x05`. v1 retains the 32-bit interface. The synthesis gates for 8B are documented in [the preceding report](phase8b_verification.md). The next scheduled synthesis checkpoint is 8D.

## Format register

| CSR | Field | Behavior |
|---|---|---|
| `0x50[1:0]` | Chroma | 0, 1, 2 and 3 select 4:0:0, 4:2:0, 4:2:2 and 4:4:4 |
| `0x50[3:2]` | Depth | 0, 1 and 2 select 8, 10 and 12 bits. Code 3 is reserved |
| `0x50[4]` | RDPCM | Both implicit intra and explicit inter |
| `0x50[5]` | CCP | Only valid for 4:4:4 |
| `0x50[6]` | IBC | Signal the current-picture reference extension |
| `0x50[7]` | Palette | Signal Palette capability and code the flag on eligible intra CUs |
| `0x54[15:0]` | Capabilities | v2 reads `0xffff`. The top four bits indicate supported signaling. The chroma and depth restrictions still apply |
| `0x58[1:0]` | Sticky status | Bit 0 indicates an invalid format, bit 1 an unsupported tool combination. Clear individual errors by writing ones |

The 30 base and RExt bytes remain valid. SCC allows exactly six pixel formats, covering monochrome, 4:2:0 and 4:4:4 at 8 and 10 bits. Each supports IBC alone, Palette alone or both. The four monochrome and 4:2:0 pixel formats allow two RDPCM settings, giving 24 SCC bytes, **12 with RDPCM on**. The two 4:4:4 formats allow all four RDPCM and CCP combinations, adding 24. This gives 78 legal and 178 illegal bytes.

The scope of 8C is signaling. Ordinary intra CUs send `palette_mode_flag=0` wherever required. The encoder retains temporal references for inter prediction. Picture-copy searches, use of the unfiltered DDR surface, and Palette selections require the later datapath stages.

## Syntax and reference behavior

- H.265 V11 Tables A.4 and A.5 select `profile_idc=9` and compatibility flag 9 for all SCC streams. Only 4:2:0 without RDPCM uses Screen-Extended Main or Main 10. Monochrome, 4:4:4 and all SCC plus RDPCM streams use Screen-Extended Main 4:4:4 or 4:4:4 10. The coding grid in the SPS always matches the input.
- The SPS and PPS carry independent RExt and SCC flags. Palette size and predictor capacity are 64 and 128. Both initializer lists and adaptive colour transform are disabled. Motion vector resolution control is 0, preserving fractional temporal motion. Normal intra boundary filtering stays enabled.
- With IBC enabled the VPS and SPS reserve eight DPB entries. The current picture appears in the temporary reference list. Explicit L0 modification keeps temporal indices 0 and, when active, 1. This prevents the implicit last-entry replacement in equation 8-9. B slices preserve L1 order and the weighted prediction table covers only the active temporal references.
- Context 200 uses the SCM 8.8 initialization value 154 for every slice type. It initializes in parallel with the slice reset and participates in row snapshots and restores. The extended startup remains 200 clocks. The flag follows the bypass and prediction-mode bins and precedes part mode on eligible unsplit 8×8 through 32×32 intra CUs.

## Single-reference B-picture discrepancy

A 64×64 three-frame stripe fixture at QP 22 exposed a predictor error at luma coordinate (16, 0) in the B picture. The first large pixel discrepancy was at x=16, with a smaller filtered difference at x=15. The 4:4:4 control with SCC disabled reproduced identical bitstream and reconstruction hashes on the 8B revision. Stock SCM and HM 18.0 decoded that control identically to each other.

The current POC is 1, L0 references POC 0 and L1 references POC 2. H.265 clause 8.5.3.2.6 and HM `TComDataCU::fillMvpCand` require spatial scaling even with one reference in each list and TMVP off. The A1 motion (0, 16) becomes (0, −16) for L1. Adding the transmitted difference (16, 32) gave HM (16, 16). RTL had used (16, 32). The corrected selector uses the existing POC-scaled spatial candidates in this case. The temporal candidate enable stays unchanged.

The directed predictor test failed with vertical predictor 0 before the fix. It then passed with −16 in both implementations, followed by 4,096 randomized pipeline comparisons. The six three-picture cases below all passed stock HM-16.21+SCM-8.8 comparisons at the exact planar lengths with `max_diff=0`. The 4:4:4 control also passed HM 18.0.

| Code | Test | B L0 POCs | B L1 POCs | Decoded bytes | Palette flag bins |
|---|---|---|---|---:|---:|
| `0x07` | 4:4:4 control | 0 | 2 | 73,728 | 0 |
| `0x87` | 4:4:4 Palette | 0 | 2 | 73,728 | 65 |
| `0x85` | 4:2:0 Palette | 0 | 2 | 36,864 | 65 |
| `0x41` | 8-bit IBC | 0 | 2 | 18,432 | 0 |
| `0x45` | Weighted, two references, zero L1 MVD | 0, 2 | 2, 0 | 36,864 | 0 |
| `0xc5` | Low-delay B with both extensions | 1 | 1 | 36,864 | 77 |

The v1 and v2 UVM RAL audits passed hardware reset and bit bash for 10/10 and 14/14 registers respectively. Both reported zero scoreboard errors, UVM errors, fatals and assertion violations.

## Directed and AXI results

The corrected design passed 151 Icarus and 19 ModelSim cases, nine motion and quantization tests, 11 framing and bypass tests, and the 12-bit HM smoke test. The 60 SCC header cases cover all 48 code combinations and both transform-skip settings for the 12 CCP combinations. The CABAC unit test exercised 12 Palette flags, 24 stalled cycles, all three slice initializations and WPP restoration.

The [stream manifest](phase8c_signaling.json) records the core bitstream and reconstruction digests, exact plane sizes and activation counts. All 78 distinct accepted streams decoded in stock SCM with zero sample differences. Their no-reset AXI counterparts matched the core streams byte for byte. Each of the 178 rejected starts produced the expected error bits and no input handshakes, output, DDR traffic or completion interrupt.

| Scope | Streams | Decoded bytes | Palette flag bins | Intra RDPCM blocks | Inverse CCP blocks |
|---|---:|---:|---:|---:|---:|
| All accepted formats | 78 | 1,056,768 | 2,048 | 8,242 | 8,328 |
| SCC subset | 48 | 626,688 | 2,048 | 5,091 | 5,550 |
| SCC plus RDPCM on 4:0:0 and 4:2:0 | 12 | 92,160 | 512 | 1,845 | 0 |

The rows overlap. All 32 formats enabling Palette emitted at least one flag. All 39 settings enabling RDPCM and 18 enabling CCP exercised the corresponding reconstruction paths.

## Compatibility checks

Both Vivado IP catalog and block design checks passed with freshly packaged components. The two source inventories each match all 89 RTL modules and three headers by SHA-256. The UVM register tests reported no scoreboard errors, assertion failures, UVM errors or fatals.

| Wrapper | Reset | Bit bash | AXI-Lite reads | AXI-Lite writes |
|---|---:|---:|---:|---:|
| v1 | 10/10 | 10/10 | 664 | 653 |
| v2 | 14/14 | 14/14 | 930 | 916 |

Both wrappers passed the 19 legacy HM cases, including all four Phase 4D digests. The dedicated 4:2:2 tests counted 1,234, 1,324 and 1,246 dual chroma TUs at 8, 10 and 12 bits respectively. The 4:4:4 tests counted 30 full-size chroma TUs at each depth. All seven AXI chroma switches matched the core bitstreams and HM reconstructions with no intermediate reset.

The RDPCM suite committed 2,140 intra bypass, 2,572 intra transform-skip, 720 inter bypass and 423 inter transform-skip blocks. The CCP suite exercised 7,600 inverse operations, including 1,791 Cb and 1,903 Cr blocks with zero chroma CBF.

All 51 Python tests passed. The Main10 v1/v2 comparison passed 19 legacy cases, 17 conformance streams and four no-reset AXI sequences. The AXI format matrix exercised all 144 ordered base format pairs, 18 RExt settings and the return to Main10. Its 164 HM decodes covered 2,144,256 bytes with `max_diff=0`. The 16 RExt integration cases also passed, covering 48 frames and 3,086,208 bytes.

The 388 runs in the [8B baseline](phase8b_baseline.json) retained their exact bitstream and reconstruction SHA-256 digests and all 626 frame intervals, including the v2 counts. Independent re-decodes with the component-safe HM 18.0 build and stock HM-16.21+SCM-8.8 each reproduced all 388 saved decoder outputs byte for byte. This lock covers the existing Main10 and RExt cases. The new SCC payloads were checked separately with SCM as described above.

### Frame size checks

| Coded size | Format | Wrapper | Decoded bytes per run | Samples above 1,023 | Maximum difference |
|---|---|---|---:|---:|---:|
| 136×136 | Main10 | v1 and v2 | 55,488 | 0 | 0 |
| 136×136 | 12-bit 4:4:4 lossless | v2 | 110,976 | 32,888 | 0 |
| 1920×1080 | Main10 | v1 and v2 | 6,220,800 | 0 | 0 |
| 1920×1080 | 12-bit 4:4:4 lossless | v2 | 12,441,600 | 4,660,512 | 0 |

The AXI tests compare the two Main10 streams and the two decoded pictures byte for byte at each size. The lossless runs compare the decoder output to the original planes. At 1920×1080 the Main10 stream was 2,119,033 bytes on both wrappers.

## Reproduction

Set `$build` to an external build directory. Use the stock SCM decoder from the [8A fixture setup](phase8a_verification.md). The runner checks the independent encodes against SCM, compares each AXI stream byte for byte with its corresponding encode and validates the invalid STARTs. The B-picture tests also check the actual reference POCs reported by the decoder.

```powershell
python -B -m unittest discover -s scripts/tests
python -B scripts/verify.py --units --build-dir "$build/unit"
python -B scripts/extended_checks.py --build-dir "$build/units"
python -B scripts/scc_checks.py --build-dir $build --scm-decoder $stockDecoder --jobs 3 --build-jobs 3
```

Use the [runtime interface regression sequence](runtime_video_interface.md#reproducing-the-checks) with the same external build directory to generate the legacy, stream and format outputs. Then check every saved payload against the [8B lock](phase8b_baseline.json) and two independent decoders. Keep the HM decoder work directory outside the source tree.

```powershell
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8b_baseline.json --scm-decoder $stockDecoder
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8b_baseline.json --redecode "$build/hm_verify"
```
