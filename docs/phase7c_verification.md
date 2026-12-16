# Phase 7C verification

The v2 wrapper now accepts monochrome at 8, 10 and 12 bits as well as the three 4:2:0 formats. The reset format is still `0x05`. See the [programming and reproduction guide](runtime_video_interface.md) and the [monochrome results](phase7c_mono.csv).

## Monochrome

| Check | Observed result |
| --- | --- |
| Full encoder and HM 18.0 | 18 streams, 24 pictures and 414,915 displayed planar bytes. All picture checksums matched. Every output had the expected length and `max_diff = 0`. |
| DPB activity | 250,752 distinct luma positions, 11,964 additional border writes, 525,432 accepted write bytes, 988,563 read bursts and zero chroma requests. |
| Tool activation | 189 PCM and 42 bypass CUs. Each mixed lossless picture used both tools. Each 12-bit stream had reconstructed samples above 1,023, with 63,446 in total. |
| Partial CTUs | 80×72 coded with a right crop of 3 and bottom crop of 5. HM returned 77×67 with 5,159 bytes at 8 bits and 10,318 bytes each at 10 and 12 bits. |
| Mixed v2 AXI sequence | `08 → 05 → 00 → 04 → 05` in hexadecimal without reset. All five 64×64 streams matched their core bitstreams and HM outputs matched their core reconstructions. |

The per-depth cases exercise a ramp, QP 51, a three-picture I/P/B sequence with weighted prediction and stalls, two lossless inputs and an odd crop. The CSV reconstruction digest covers the displayed plane. The picture hash SEI covers the coded picture. The monitor checks component IDs before address translation, counts accepted AXI writes by strobe and separately counts unique coordinates. Deblocking and SAO can update an already written border. The source reorder buffer and segment scratch are outside the measured DPB region.

The installed HM 18.0 decoder crashed in `TDecGop::filterPicture` after parsing the monochrome stream. Its local diagnostic dump accessed three planes regardless of format. For monochrome and the mixed switch, [the test helper](../scripts/hm_monochrome.py) built an isolated copy with the dump loop bounded by `getNumberValidComponents()`. No change was made to the installed decoder, its sources, the decoding algorithm, filtering or checksum validation. The 4:2:0 and Main10 suites used the installed executable.

## Compatibility and directed checks

| Check | Observed result |
| --- | --- |
| 4:2:0 depths | 15 streams and 21 pictures, 583,680 bytes at `max_diff = 0`. The stream and reconstruction digests matched the [7B results](phase7b_depth.csv). The 12 → 8 → 10 bit AXI sequence matched without reset. |
| Directed tests | 51 Icarus and 13 ModelSim runs, including luma-only full-frame deblocking, EO and merge at all depths with backpressure. |
| Legacy units | 11 CABAC and framing tests, 9 prediction and quantization tests, 14 remediation cases, the scaling-list upload and all 9 small AXI tests passed. |
| UVM | Both v1 tiers passed. Register reset and bit-bash were each 10/10 for v1 and 14/14 for v2 with zero scoreboard errors. |
| Packaging | Vivado catalog and block design checks passed for both 1920×1080 wrappers with 32-bit and 64-bit inputs respectively. Each package matched all 80 single-module files and 3 headers by SHA-256. |
| Main10 | Both wrappers passed the 19 legacy and 17 conformance comparisons. Their streams and reconstructions matched the [7A baseline](phase7a_main10.csv). The four AXI resolution cases also matched, using HM for the AXI output reconstruction. |
| Verification scripts | 17 tests passed, including rejection of missing or unexpected planes, incorrect byte counts, missing luma positions and forbidden chroma syntax. |

The 18 monochrome cases were run as the original 15 plus three added crop cases on the same compiled v2 design. All 18 were independently checked from the saved files. The current test command includes the crop cases. The v1 stream and legacy runs started before a change to the testbench counter used exclusively in monochrome mode. Both used the same RTL as the final v2 run. No OOC run was scheduled at 7C. The [7B checkpoint](phase7b_verification.md) remains the last measured timing and utilization result.
