# Phase 7D verification

The extended wrapper now accepts 4:2:2 and 4:4:4 input at 8, 10 and 12 bits. All twelve base formats share the same v2 hardware. `0x50` resets to `0x05` and `0x54` reports `0x0FFF`. The [interface guide](runtime_video_interface.md) covers sample placement, cropping, memory layout and reproduction. The [stream results](phase7d_chroma.csv) include both output hashes and counts of completed chroma transforms.

## Record buffering and geometry

| Directed test | Observed result |
| --- | --- |
| Two v2 record banks | 131,072 records per bank. Four 18-bit records share a 72-bit row. The standalone buffer test covered all four remainders, 31 simultaneous seal and accept events, two registered read cycles, 162,559 stalls, 32 overlapping transfers and a bank swap. The synthetic dense input used 73,728 records. Overflow and clear were checked at capacity. |
| Dense syntax | 12,288 signed levels through the coefficient encoder produced 310,539 bins packed into 44,751 records. This exercises the real entropy path separately from the synthetic stress test. |
| Transform walk | 156 layouts and 1,651 leaves, including 388 lower 4:2:2 blocks and 33 full 32×32 chroma blocks. The schedule test observed 104 requests, 20 for second halves. The CBF test covered 288 cases and 266 stalls. |
| Motion compensation | 12,288 signed MV pairs. The 35×35 reference window test checked 173,056 taps and all 16 even phase pairs. 4:2:2 halves horizontal displacement only. 4:4:4 uses even phases in both axes. |
| Intra prediction and filtering | 420 angle and scan combinations, four derived NxN modes, 35 chroma prediction groups, 1,464 reference taps and 7,296 deblocking write positions with corresponding luma map lookups. |

The 10-bit filter regression caught an original-sample address shift in ModelSim. A trace showed the first Cb value written to address 1 while the delayed coordinate was still 0. Separate wires now supply the delayed original, current fill and deblocking RAM write addresses. The testbench reads back the addressed word after each original chroma beat. It still checks all four EO classes and both merge directions against the original fixtures.


At 8-bit 4:4:4 the adjacent Cb and Cr patterns select band offsets starting at 11 and 15. The measured cost for a fresh decision was −47,489,613 versus −33,281,399 for a left merge. The test now runs both a matched-band pair that must merge and the disjoint-band pair that must code new parameters. Both passes retain the original luma contrast and a pixel-by-pixel comparison. Including the 176×144 partial picture, the test checked 232,448 original chroma writes at this setting.

## Runtime formats

| Sampling | Streams | Pictures | Displayed bytes | 12-bit samples above 1,023 | Required chroma activation at 8 / 10 / 12 bits |
| --- | ---: | ---: | ---: | ---: | --- |
| 4:0:0 | 18 | 24 | 414,915 | 63,446 | Zero chroma traffic |
| 4:2:0 | 15 | 21 | 583,680 | 89,328 | Reset compatibility |
| 4:2:2 | 21 | 27 | 868,780 | 133,054 | 1,234 / 1,324 / 1,246 paired TUs |
| 4:4:4 | 21 | 27 | 1,306,185 | 199,898 | 30 / 30 / 30 completed 32×32 TUs |

All 75 core streams passed HM 18.0 checksum verification, exact displayed byte counts and `max_diff = 0`. The 4:0:0 stream and reconstruction hashes matched 7C and the 4:2:0 hashes matched 7B. The monochrome tests used the same component-safe diagnostic dump as [7C](phase7c_verification.md). The installed decoder ran the other three formats.

The 4:2:2 counter advances on completion of a lower chroma block only after the matching upper block has completed. It compares the component, size and coordinates. The 4:4:4 counter advances on the last reconstructed sample of a 32×32 chroma TU. Each of the six custom-list streams also exercised the target geometry. The verifier checked HM's parsed deltas for all 992 coefficients in diagonal scan order and the eight DC entries against the custom upload. For 32×32 chroma the lookup inherits the corresponding 16×16 matrix and DC. Only luma matrix IDs 0 and 3 are transmitted at size ID 3.

Each format exercised a ramp, QP 51, a stalled three-picture inter sequence, a checkerboard lossless input and a mixed PCM/bypass picture at each depth. For the 80×72 partial picture the display window is 74×67 in 4:2:2 and 77×67 in 4:4:4. The reconstruction hashes cover the displayed planes. The picture checksum covers the coded picture.

Three v2 AXI tests ran without reset within each sequence. Every output matched its core stream and the corresponding reconstruction after HM decoding. The hexadecimal sequences were `09 → 01 → 05`, `08 → 05 → 00 → 04 → 05` and `0B → 02 → 07 → 0A → 03 → 06 → 05`.

## Compatibility and directed gates

- Both profiles passed the 19 legacy HM comparisons, 17 conformance streams and four AXI sequences. Rehashing the inputs, bitstreams and reconstructions passed the [7A reference](phase7a_main10.csv) and the v1 versus reset-v2 comparison. The AXI reconstruction hashes use HM output because that bench exposes only the encoded stream.
- The extended directed suite passed 93 Icarus and 19 ModelSim configurations, including all twelve depth and sampling combinations for the full-frame filter. The standalone HM 12-bit probe returned 12,288 bytes with 4,602 samples above 1,023.
- The legacy suites passed 11 framing and nine reference-tool tests, the upload and small AXI tests, and the remediation checks. UVM matched 1,266 CABAC bytes for 5,940 bins. Reset and bit-bash each passed 10/10 on v1 and 14/14 on v2. Both reported zero scoreboard, assertion, error and fatal counts.
- Python verification tests passed 22/22. These include negative checks for missing or duplicate counters, absent depth-specific activations, invalid crop alignment and incorrect scaling list syntax.
- Each catalog passed IP Integrator verification. The canonical file list includes 82 Verilog modules with one module per file and three headers. Both packaged source trees matched 85/85 by SHA-256.

## Vivado OOC synthesis

Full wrappers targeting `xczu7ev-ffvc1156-2-e` at 1920×1080, 6.667 ns. These are post-synthesis estimates.

| Wrapper | LUTs | FFs | BRAM tiles | URAM | DSPs | WNS (ns) | TNS (ns) | Failing endpoints |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| v1 | 192,386 | 124,307 | 148 | 32 | 215 | +0.320 | 0.000 | 0 / 394,946 |
| v2 | 210,712 | 133,939 | 73.5 | 68 | 217 | −0.387 | −31.243 | 141 / 442,586 |

Both runs finished without latches or critical warnings. v1 met 150 MHz. v2 missed setup on the path from `u_fme_search/tile_idx_reg[0]` to `u_sad/pipe_s1.s1_abs_reg[0][0][10]`. The extended wrapper has characterization-only timing acceptance. The packed record buffer uses 16 URAMs and zero BRAMs on v2. The in-loop filters use eight URAMs, the bypass/PCM policy uses four, the top-level local memories use 36 and four more are elsewhere in the hierarchy. There are 28 URAMs free. Vivado issued a non-critical `Synth 8-6057` warning about internal UltraRAM pipelining. The two-cycle read path and stalls were verified in RTL simulation.

The 4:2:2 and 4:4:4 mode-decision cost estimate still samples chroma on a reduced grid. Prediction, transform, reconstruction and HM checks use every coded sample. These measurements establish reconstruction correctness for the listed cases and do not measure BD-rate or post-route timing.
