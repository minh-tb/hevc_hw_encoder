# Phase 7A verification

The full-wrapper OOC runs used Vivado 2026.1, `xczu7ev-ffvc1156-2-e`, a 6.667 ns clock and the same XDC. These are synthesis estimates. Placed-and-routed timing was outside this checkpoint.

| 1920×1080 Main10 | cbb3794 with explicit generics | 7A v1 |
| --- | ---: | ---: |
| WNS (ns) | −0.018 | +0.220 |
| TNS (ns) | −0.091 | 0.000 |
| Failing / total endpoints | 12 / 390,488 | 0 / 390,388 |
| LUTs | 191,332 | 192,202 |
| Registers | 122,164 | 122,100 |
| BRAM tiles | 148 | 148 |
| URAM | 32 / 96 | 32 / 96 |
| DSPs | 214 | 214 |
| Latches | 0 | 0 |
| Critical warnings | 0 | 0 |
| Ordinary warnings in synthesis summary | 363 | 361 |

The longest failing baseline path crossed the frame-store address calculation and read-data selector into the picture-hash accumulators. Registering the DDR lane alongside each requested beat and advancing it with each accepted cached sample removed the address multiply from that path. A directed comparison covered 3,916 samples, 2,479 stalled cycles, all 16 lanes and 212 DDR reads with clamped borders.

The v1 record buffer uses 72 RAMB36s. The baseline leaves 64 URAMs free for the extended build. The local BASIC license rejected `xczu19eg-ffvb1517-2-e` during project creation with Device 21-9575. No utilization or timing extrapolation was made for that part.

## Functional checks after the read-path change

| Check | Observed result |
| --- | --- |
| HM 18.0 Main10 | Both versions passed 19 legacy and 17 conformance cases with exact planar sizes and zero maximum sample difference. |
| Back-to-back AXI | Four sequences per wrapper passed, including 136×136 cropped to 132×132. |
| Format and memory | All 256 control bytes, padded transfers through 1920×1080, both source layouts, read lanes and bounded segment replay passed. |
| HM 12-bit decoder capability | The reference encoder generated a 12-bit 4:2:0 stream with extended precision off. Decoder output matched all 12,288 bytes, including 4,602 samples above 1023. This checks HM only. The 7A hardware capability is 10-bit 4:2:0. |
| AXI and UVM | 64×64 bench 9/9, scaling-list upload passed, v1 reset and bit-bash 10/10 each, v2 reset and bit-bash 14/14 each. |
| Legacy tests | 9 and 11 Icarus cases, 14 ModelSim remediation cases, 11 Python tests and full UVM passed. |
| Catalog and parity | Both versions passed default and 128×128 customization checks. Each package matched 79 modules and three headers by SHA-256. |

The [40-case matrix](phase7a_main10.csv) records the common hashes for both versions. The AXI rows use HM output as the reconstruction, so their independent RTL difference field is empty. See the [interface and reproduction steps](runtime_video_interface.md).
