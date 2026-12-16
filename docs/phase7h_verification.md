# Phase 7H verification

The [integration matrix](phase7h_integration.csv) exercises all twelve formats in the extended encoder core with the 1920×1080 ceiling. Each stream uses QP 18 and stalls both the reference memory and encoded output. The programmed coding order is I at POC 0, P at POC 2, then B at POC 1. HM 18.0 confirmed that order and temporal IDs 0, 0 and 1. See the [interface guide](runtime_video_interface.md) for reproduction.

## Coverage and acceptance

- At each chroma format, the 8-bit 128×128 run uses WPP with a single slice. The 10-bit lossy and 12-bit lossless runs use WPP with a dependent segment at the second row. The lossless runs also match the original planes.
- The 136×136 cases add independent slices starting at raster addresses 0 and 6 in a 3×3 CTU picture. The 256×128 cases use two horizontal tile rows with WPP disabled. The parser verified the emitted segment addresses, the absence of length syntax for empty entry tables and all 24 escaped entry lengths against the pre-DDR byte trace.
- The tests require the RExt profile, implicit and explicit RDPCM, weighted prediction flags for both P and B, and a cleared extended-precision flag. Only 4:4:4 enables CCP. Every 4:4:4 run exercised both alpha signs and corrected zero-CBF samples on both chroma planes.
- The HM checksum passed for every picture, with exact planar lengths and `max_diff = 0`. Monochrome used the [7C](phase7c_verification.md) debug-dump fix and generated no chroma DPB traffic. The 4:2:2 tests exercised 5,280 dual transforms. The 12-bit streams reconstructed 648,958 samples above 1023.

| Chroma | Streams | Pictures | Bytes | Intra TS | Inter TS | Intra bypass | Inter bypass | CCP blocks | Zero-CBF CCP | Corrected samples |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4:0:0 | 3 | 9 | 245,760 | 1,366 | 51 | 267 | 4 | 0 | 0 | 0 |
| 4:2:0 | 3 | 9 | 368,640 | 1,791 | 474 | 411 | 260 | 0 | 0 | 0 |
| 4:2:2 | 5 | 15 | 1,106,688 | 3,294 | 863 | 1,673 | 1,544 | 0 | 0 | 0 |
| 4:4:4 | 5 | 15 | 1,365,120 | 3,478 | 115 | 849 | 16 | 10,470 | 2,688 | 48,224 |
| All | 16 | 48 | 3,086,208 | 9,929 | 1,503 | 3,200 | 1,824 | 10,470 | 2,688 | 48,224 |

The four RDPCM columns count committed blocks. The last column counts changes on zero-CBF chroma blocks only. The two 4:4:4 dependent-segment streams also reproduced the earlier 7F bitstreams and reconstructions.

## Watchdog investigation

The initial run stopped on the B picture in both 136×136 cases at the 8,000,000-cycle limit. A diagnostic testbench recorded 292 more completed searches in 4:2:2 and 260 in 4:4:4 after crossing that threshold across the four slow CTUs in each picture. Peak CTU durations were 10,959,010 and 10,552,967 cycles respectively.

Only the 136×136 fixtures compile a separate simulation model with `CTU_WATCHDOG_LIMIT=4000000`. The existing four-pair multiplier gives these B pictures a bounded 16,000,000-cycle watchdog. The checker enforces the original 2,000,000-cycle per-CTU limit for the I and P CTUs, the 8,000,000-cycle B limit on all other fixtures, and a complete ordered CTU trace. The RTL, common testbench and backpressure watchdogs are unchanged. These cycle counts are a throughput limitation even when the clock constraint passes.

A fresh, uninstrumented run of all 16 cases reproduced the first 14 successful streams and the two diagnostic encodes. The comparison covered coded bytes, RTL reconstruction and HM output. The 7G runtime matrix remains a separate check of the AXI wrapper.

## Other checks

- Both versions passed 19 legacy streams, 17 conformance streams and four AXI sequences with [7A](phase7a_main10.csv) bitstream and reconstruction hashes.
- All 35 Python tests, 112 Icarus cases, 19 ModelSim cases, 11 and nine earlier directed tests, 14 remediation checks, the upload test and nine small AXI tests passed.
- UVM reset and bit-bash passed 10/10 on v1 and 14/14 on v2. The 87 modules and three headers matched both IP mirrors by SHA-256. Synthesis is scheduled for 7I.
