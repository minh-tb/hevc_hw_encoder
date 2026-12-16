# Phase 7G verification

The runtime format test runs the v2 AXI top without resetting between sequences. It uses the same 1920×1080 implementation ceiling as the packaged IP. Each request is one 64×64 frame at QP 22. The [results](phase7g_switches.csv) list every transition, reference activation count and SHA-256 digest. The [interface guide](runtime_video_interface.md) includes the reproduction commands.

## Coverage

- The first 145 frames cover each of the 144 ordered pairs of the 12 base formats exactly once. Each self-transition changes the input from a ramp to stripes. The isolated reconstructions for those two inputs differed in every format.
- The next 18 frames cover RDPCM in all 12 formats, CCP alone in the three 4:4:4 formats and both tools together at all three depths. Frame 164 returns to Main 10. The first and last stream and reconstruction hashes match.
- The wrapper accepted 671,744 video beats with exactly one frame start and CTU end per request. The bench checked busy format writes, status clearing and completion after every request.
- Of 256 format bytes, 30 were used for encodes. All 226 invalid combinations failed START with the expected depth and tool error bits, no accepted video, no memory requests, no stream output and no interrupt. The bench also exercised five invalid geometry, crop or tile configurations.

## Evidence

The core produced 42 distinct reference encodes. Each reference passed an HM 18.0 comparison of the complete reconstructed planes. All 164 AXI streams were byte-identical to the corresponding isolated encode. HM decoded the AXI streams independently and produced 2,144,256 planar bytes at the expected lengths with `max_diff = 0`. The wrapper exposes the encoded stream. Its reconstruction hash comes from HM. The reference core counters recorded 3,151 implicit RDPCM blocks and 2,778 inverse CCP blocks across the 18 tool requests. Each enabled tool had a positive count on every applicable request. The monochrome tests use the same private HM debug-dump fix as [7C](phase7c_verification.md).

## Regression gates

- Both versions passed 19 legacy streams, 17 conformance streams and four AXI sequences. The default v2 format matched v1 and the [7A hashes](phase7a_main10.csv).
- All 75 base encodes and 15 earlier AXI format checks passed. The 29 RDPCM and 18 CCP results matched the archived 7F data.
- All 31 Python tests, 112 Icarus cases, 19 ModelSim cases, 11 and nine earlier directed tests, 14 remediation checks, the upload test and nine small AXI tests passed.
- UVM reset and bit-bash checks passed 10/10 for v1 and 14/14 for v2. The AXI UVM decode produced 12,288 bytes. The 87 modules and three headers matched both IP source mirrors by SHA-256.

This stage changes verification and documentation only. The most recent synthesis checkpoint is [7F](phase7f_verification.md).
