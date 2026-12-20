# Phase 8D current-picture memory and candidate lookup

The parent is `f8b543c`. This stage supplies pre-filter storage, local forwarding and a bounded candidate search. It retains the temporal list and ordinary intra syntax of [8C](phase8c_verification.md). A probe match measures a matching four-sample luma row. It does not count as an IBC-coded PU or prove a coding gain. The inter decision, motion syntax and full prediction footprint belong to 8E.

## Data path

- The source side retains four original luma samples at each 8×8 origin in both original CTU banks. The reconstruction side taps `inloop_in_valid` and its associated coordinates and sample. This includes PCM and the winning RQT replay and excludes speculative reconstruction.
- `ibc_directory` maintains one entry in each of 1,024 buckets. Per-region accumulation accepts out-of-order writes. It publishes after 64, 96 or 192 committed samples for monochrome, 4:2:0 or 4:4:4 respectively. A tag distinguishes colliding signatures. The directory clears at each picture and checks the origin of the independent slice or tile on every query. Dependent segments retain that origin.
- `ibc_probe` checks the earlier CTU or the earlier local Z address before issuing an aligned seed fetch. For these 8×8-aligned seeds, both corners occupy the same CTU and equations 8-104 and 8-105 have zero offsets. The reach check uses `refCtuX + refCtuY <= curCtuX + curCtuY` from equation 8-106. A tag hit still requires an exact comparison of the four anchor samples. A verified immutable row can be reused after a fresh scope and order check. The cache clears on a new picture.
- `ibc_surface` gathers 16 samples per AXI word from either the active bank or the sealed bank. The sealed bank remains resident through the final B handshake. A simultaneous read retains the bank until its synchronous gather completes. Two occupied banks block another CTU start. Frame completion waits for the final response.
- `axi_word_arbiter` shares the segment port with the new client. Independent read and write grants alternate at response boundaries and lock on the first VALID. The existing outer arbiter continues to alternate with the frame store or source capture. The [memory map](runtime_video_interface.md#ddr-reservation) preserves the segment limit and reserves a separate region only when IBC is enabled.

## Directed verification

The four new Icarus benches ran before encoder integration. The full directed suite passed 155 Icarus and 19 ModelSim cases, plus nine motion and quantization and 11 bypass and framing tests. The 12-bit HM smoke test matched all 12,288 bytes and counted 4,602 samples above 1,023.

| Bench | Observed activity |
|---|---|
| `tb_ibc_surface` | 796 writes, five local responses, 15 remote reads, 263 AW-first and 249 W-first handshakes, 129 response stall cycles |
| `tb_ibc_directory` | Seven hits and nine misses including frame reset, incomplete blocks, tag collision and scope change |
| `tb_ibc_probe` | Six accepted probes, seven rejected probes and one miss, plus repeated-seed reuse and frame invalidation |
| `tb_axi_word_arbiter` | 256 reads and 256 writes with both clients saturated and independently stalled |

The surface model makes written data visible only at B. It holds an acknowledgement across the next CTU fill and checks a read coincident with the final response. The integrated testbench checks each beat against the pre-filter reconstruction, verifies frame fences and flags requests while disabled.

## Full-encoder storage tests

The [case manifest](phase8d_storage.json) records stream and reconstruction hashes. The original planar samples, committed pre-filter samples, RTL reconstruction and stock HM-16.21+SCM-8.8 decoder output matched across 230,976 bytes with `max_diff=0`. All seven tests used delayed write responses and bitstream backpressure.

| Case | Format | Writes | Remote reads | Local responses | Verified rows |
|---|---:|---:|---:|---:|---:|
| Disabled | `0x05` | 0 | 0 | 0 | 0 |
| Repeated 128×64 | `0x45` | 768 | 1 | 42 | 43 |
| Four single-CTU tiles | `0x47` | 3,072 | 0 | 84 | 84 |
| Partial 136×72 | `0x40` | 612 | 3 | 64 | 67 |
| Dependent segments | `0x41` | 768 | 1 | 42 | 43 |
| Independent slices | `0x43` | 1,536 | 0 | 42 | 42 |
| Repeated stripes | `0x45` | 1,152 | 15 | 142 | 157 |

## Compatibility checks

Both catalog builds and IP Integrator designs passed. Each packaged inventory covers all 93 modules and three headers. Both sets of packaged source files matched the RTL by SHA-256. XSim passed both the hardware reset and bit-bash tests on 10/10 v1 registers and 14/14 v2 registers. The v1 test completed 664 reads and 653 writes. The v2 test completed 930 reads and 916 writes. Both reported zero scoreboard errors, assertion failures, UVM errors and fatals. All 53 Python tests passed.

The 78 legal AXI encodes matched the corresponding stock SCM core cases. The test rejected 178 invalid STARTs. The complete [8C manifest](phase8c_signaling.json), including six three-picture sequences, matched exactly. The Main10 wrappers agreed across 19 legacy cases, 17 conformance cases and four no-reset AXI sequences. The 164 format-switch decodes, seven additional chroma switches and 16 RExt streams all passed with `max_diff=0`.

At 136×136 and 1920×1080, both Main10 wrappers produced the same hashes. The 1080p 12-bit 4:4:4 lossless frame reproduced the original 12,441,600 bytes, including 4,660,512 samples above 1,023. The [8B baseline](phase8b_baseline.json) retained both SHA-256 values for each of 388 cases and all 626 frame intervals. The independent component-safe HM 18.0 and stock HM-16.21+SCM-8.8 re-decodes each reproduced all 388 saved decoder outputs byte for byte.

## 1920×1080 synthesis

Vivado 2026.1 synthesized the full wrappers out of context for `xczu7ev-ffvc1156-2-e` at a 6.667 ns period. Both independent endpoint checks and both wrapper checks passed. Each design had zero latches, errors and critical warnings. The frequency estimates use register paths in the OOC netlist. Placement, routing and clock skew in a system design remain unmeasured.

| Wrapper | WNS ns | TNS ns | Failing / total endpoints | OOC estimate MHz | LUTs | FFs | BRAM tiles | URAM | DSPs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| v1 | +0.289 | 0.000 | 0 / 394,753 | 156.789 | 192,105 | 124,210 | 148 | 32 | 215 |
| v2 | +0.040 | 0.000 | 0 / 430,825 | 150.898 | 199,375 | 118,336 | 119.5 | 68 | 258 |

The v2 delta since the [8B checkpoint](phase8b_verification.md) is +2,978 LUTs, +961 FFs, +9 BRAM tiles, zero additional UltraRAM and zero additional DSPs. The interval includes SCC signaling. The remaining v2 budget is 31,025 LUTs and 28 UltraRAM blocks. The surface used 303 LUTs and nine RAMB36s. The directory used 2,042 LUTs, including 1,536 LUTRAMs. Vivado implemented the directory in distributed memory despite the block RAM attribute. The probe used 133 LUTs. These are post-synthesis hierarchy counts.

## Reproduction

Use an external build directory and the stock SCM executable described in [8A](phase8a_verification.md). Run the directed suite before the integration tests.

```powershell
python -B -m unittest discover -s scripts/tests
python -B scripts/verify.py --units --build-dir "$build/unit"
python -B scripts/extended_checks.py --build-dir "$build/units"
python -B scripts/ibc_checks.py --build-dir $build --scm-decoder $stockDecoder
python -B scripts/scc_checks.py --build-dir $build --scm-decoder $stockDecoder
```

The [8C reproduction procedure](phase8c_verification.md#reproduction) describes the remaining legacy, format, frame and independent decoder checks.
