# HEVC / H.265 Main10 hardware encoder

[hevc_encoder_axi_top](rtl/top/hevc_encoder_axi_top.v) encodes 10-bit 4:2:0 video into an Annex B bitstream. The [Vivado IP](ip_repo/hevc_encoder_v1_0/) is `uit.edu.vn:video:hevc_encoder:1.0`. Its default maximum picture size is **1920×1080**. The wrapper passed **150 MHz out-of-context synthesis** on `xczu7ev-ffvc1156-2-e`.

## Video and control interfaces

- Send one 32-bit AXI4-Stream beat per luma position in 64×64 CTU order. Use bits `[9:0]` for Y, `[19:10]` for Cb and `[29:20]` for Cr. Zero the upper two bits and repeat each chroma pair over its 2×2 luma region.
- Supply all 4,096 positions per CTU. Repeat the last active column and row at partial edges. The 1080p fixture sends 510 CTUs and 2,088,960 accepted beats. The encoder also bounds the intra prediction and mode-search references **before filtering** so an unavailable extension cannot select stale samples.
- AXI4-Lite registers occupy `0x00` through `0x4C`. Read the maximum resolution at `0x20`. Set the active size at `0x4C` while idle, with width in bits `[31:16]` and height in `[15:0]`. Both reset to `0x07800438` with the release defaults. Each active dimension must be a multiple of eight from 16 through the configured maximum. A zero field selects that dimension's maximum.
- The 128×128 legacy simulation and 64×64 AXI and UVM fixtures select their own sizes explicitly. See the [runtime AXI bench](tb/tb_full_encoder/tb_runtime_resolution_axi.sv) for register transactions, input framing and interrupt handling.

## 1080p synthesis

Vivado 2026.1 synthesized the complete `hevc_encoder_axi_top` with the RTL defaults, a 6.667 ns clock and 0.200 ns setup uncertainty. The results below are synthesis estimates. Place and route, board timing and real-time throughput are outside this measurement.

| Resource | Used | Available | Utilization |
| --- | ---: | ---: | ---: |
| CLB LUTs | 192,073 | 230,400 | 83.37% |
| Flip-flops | 122,165 | 460,800 | 26.51% |
| BRAM tiles | 148 | 312 | 47.44% |
| URAM | 32 | 96 | 33.33% |
| DSPs | 214 | 1,728 | 12.38% |

Setup WNS was **+0.300 ns** and TNS was **0.000 ns**. Vivado reported **0 failing endpoints out of 390,473**, zero unconstrained internal endpoints, zero latches, zero errors, zero critical warnings and 305 ordinary synthesis warnings.

## Main10 release verification

| Gate | Observed result |
| --- | --- |
| RTL and IP | 75 modules in 75 matching files and three headers. All 78 files in the [manifest](rtl/rtl_filelist.f) matched the packaged sources by SHA-256. |
| Vivado catalog | 1920×1080 defaults, 32-bit video input, 128×128 customization and block design instantiation passed. |
| Directed and Python tests | 11 Phase 6 and 9 Phase 5 directed cases, 1,280 intra reference taps plus blocked and interior edges, 14 ModelSim flaw reproductions and fixes, and 11 Python tests passed. |
| UVM and XSim | 5/5 gates, 10/10 register resets, 10/10 bit-bash checks, 1,266 matching CABAC bytes and the scaling-list upload test passed. |
| [Legacy streams](docs/phase5_integration.json) | 19/19 matched the reference and HM 18.0, including the four Phase 4D QP digests. |
| [Conformance streams](docs/phase6_integration.json) | 17/17 matched the recorded hashes and HM 18.0. These exercise bypass, PCM, slices, tiles and WPP. |
| AXI | Four consecutive sequences without reset, five invalid configuration checks and all nine SoC tests passed. |

The core comparisons above had `max_diff = 0` between RTL reconstruction and HM. For the two lossless wrapper checks below, the bench captures the bitstream, then HM decodes it for comparison with the original picture. Both stream and reconstruction SHA-256 hashes matched the [7I Main10 reference values](scripts/main10_lossless.py). Stream sizes include the six-byte EOS. Planar sizes use 16-bit containers for 10-bit samples.

| Picture | CTUs | Stream bytes | Planar bytes | Maximum sample difference |
| --- | ---: | ---: | ---: | ---: |
| 136×136 | 9 | 23,582 | 55,488 | 0 |
| 1920×1080 | 510 | 2,119,033 | 6,220,800 | 0 |

### Reproduce the release checks

Run from the repository root in Windows PowerShell 5.1. Put Vivado 2026.1 on `PATH`, set `XILINXD_LICENSE_FILE` for your installation, and provide Icarus Verilog, ModelSim, MSYS2 Verilator, the Foreman fixtures and the HM 18.0 decoder. The scripts use [rtl/rtl_filelist.f](rtl/rtl_filelist.f) to locate the design units.

```powershell
$env:VIVADO_PART = 'xczu7ev-ffvc1156-2-e'
python -B scripts/phase6_checks.py
python -B -m unittest discover -s scripts/tests -v
powershell -ExecutionPolicy Bypass -File scripts/phase6_integration.ps1 -Group units
powershell -ExecutionPolicy Bypass -File scripts/phase6_integration.ps1 -Group legacy
python -B -u scripts/phase7_verify.py --streams --axi-res
python -B scripts/run_verilator.py axi --threads 12
python -B scripts/main10_lossless.py
vivado -mode batch -source synth/synth_vivado.tcl
python -B scripts/check_phase5_timing.py synth/vivado_output/timing_summary_synth.rpt
```

To regenerate the IP after an RTL change, run these commands before the release checks.

```powershell
$env:VIVADO_PART = 'xczu7ev-ffvc1156-2-e'
vivado -mode batch -source synth/package_ip.tcl
vivado -mode batch -source synth/verify_ip_catalog.tcl
python -B scripts/phase6_checks.py --sync
```

## Hardware guide

- [Mode decision](rtl/partition/) connects [intra prediction](rtl/intra/) with [motion search and compensation](rtl/inter/). See the [reference-picture and prediction notes](docs/PHASE5.md).
- [Transforms](rtl/transform/), [quantization](rtl/quant/) and [reconstruction](rtl/recon/) feed the [deblocking and SAO filters](rtl/inloop_filters/).
- [CABAC and slice encoding](rtl/entropy/) feed the [NAL writer](rtl/input_output/nal_writer.v). See the [lossless, slice and parallel coding notes](docs/PHASE6.md).

## Additional simulation commands

```bash
# Multi-threaded Verilator 5.054 (recommended)
python scripts/run_verilator.py 3f --verify         # Foreman 128x128 3 frames vs. HM 18.0
python scripts/run_verilator.py 15f --verify        # Foreman 128x128 15 frames vs. HM 18.0
python scripts/run_verilator.py 720p_60f --verify   # Foreman 1280x720 60 frames vs. HM 18.0

# AMD Vivado xsim
python scripts/run_xsim.py 3f --verify
python scripts/run_xsim.py 15f --verify
python scripts/run_xsim.py axi --verify             # AXI4-Lite / AXI4 SoC integration suite

# Rate-distortion sweep
python scripts/run_qp_sweep_and_bd_rate.py --sim xsim
```

## Standalone 720p demo

The playback example needs a local copy of the 60-frame `hw_compressed.bin` in `demo/`.

```bash
cd demo
TAppDecoder.exe -b hw_compressed.bin -o hw_decoded.yuv -d 10
python play_yuv.py
```

See [`demo/play_yuv.py`](demo/play_yuv.py) for playback controls and headless validation (`python play_yuv.py --check-only`).

## Documentation

- **System Datapath & Pipeline** — [`docs/datapath.md`](docs/datapath.md)
- **Top-Level Algorithm Flowchart** — [`docs/algorithmflowchart.md`](docs/algorithmflowchart.md)
- **Top-Level Port Connections & Interfaces** — [`docs/port_connections_hevc_top.md`](docs/port_connections_hevc_top.md)
- **Major Subsystems Flowcharts** — [`docs/bif_modules_flowcharts.md`](docs/bif_modules_flowcharts.md)
- **CABAC Entropy Coding Subsystem** — [`docs/CABAC.md`](docs/CABAC.md)
- **TU Quadtree, Transform & Quantization** — [`docs/TUQuadtree,Transform&Quantization_flowchart.md`](docs/TUQuadtree,Transform&Quantization_flowchart.md)
- **RTL FSM Reference Suite** — [`docs/fsm_reference.md`](docs/fsm_reference.md) — covering [Top & Control](docs/fsm/top_and_control_fsms.md), [Partition & Mode Decision](docs/fsm/partition_and_mode_decision_fsms.md), [Intra Prediction](docs/fsm/intra_prediction_fsms.md), [Inter Prediction](docs/fsm/inter_prediction_fsms.md), [Transform/Quant/Recon/DPB/RC](docs/fsm/transform_quant_recon_fsms.md), [In-Loop Filters](docs/fsm/inloop_filters_fsms.md), and [Entropy & NAL](docs/fsm/entropy_and_nal_fsms.md)
- **ITU-T H.265 Conformance Matrix** — [`docs/H265_CONFORMANCE_MATRIX.md`](docs/H265_CONFORMANCE_MATRIX.md)
- **Design Case Studies & Walkthrough** — [`docs/CASE_STUDIES.md`](docs/CASE_STUDIES.md) and [`docs/WALKTHROUGH.md`](docs/WALKTHROUGH.md)

<details>
<summary>Earlier 720p and 128×128 benchmarks on the larger device</summary>

These archived measurements predate the 1080p release. The FPGA, encoder revision and workloads differ from the synthesis and verification results above.

### AMD Zynq UltraScale+ FPGA Metrics (`xczu19eg-ffvb1517-2-e`)

Out-of-context synthesis and post-route implementation results for top-level `hevc_encoder_axi_top` in **AMD Vivado 2026.1 Enterprise**.

| Resource / Metric | Post-Synthesis OOC (`180 MHz`) | Post-Route Impl (`150 MHz`) | Available | Utilization (Synth / Impl) |
|---|---:|---:|---:|---|
| **CLB LUTs** | **243,266** | **257,647** | 522,720 | **46.54% / 49.29%** |
| *-- Logic LUTs* | 237,812 | 252,207 | 522,720 | 45.50% / 48.25% |
| *-- Memory LUTs (LUTRAM + SRL)* | 5,454 | 5,440 | 161,280 | 3.38% / 3.37% |
| **CLB Registers (FF)** | **169,846** | **180,850** | 1,045,440 | **16.25% / 17.30%** |
| **Register as Latch (`LDCE`)** | **0** | **0** | 1,045,440 | **0.00%** |
| **Unique Control Sets** | 8,840 | 8,758 | 130,680 | 6.76% / 6.70% |
| **Block RAM Tiles** | **60.0** (`49 RAMB36 + 22 RAMB18`) | **60.0** (`49 RAMB36 + 22 RAMB18`) | 984 | **6.10%** |
| **DSP48E2 Slices** | **54** | **54** | 1,968 | **2.74%** |
| **Achieved $F_{\max}$** | **188.50 MHz** (`WNS +0.250 ns`, `TNS 0.000 ns`) | **149.41 MHz** (`WNS -0.026 ns`, `WHS +0.023 ns`) | — | WPWS: `+2.235 / +2.791 ns` |
| **Total On-Chip Power** | **5.031 W** (`3.892 W` dyn, `1.139 W` static) | **5.980 W** (`4.832 W` dyn, `1.148 W` static) | — | Junction: `29.1 °C / 29.9 °C` |

---

### Video quality and bitrate

### 720p HD 60-Frame Encode (`Foreman 1280×720`, 10-bit 4:2:0, 30 fps, SAO ON)

| Metric | Result |
|---|---|
| **Resolution & Frame Grid** | `1280×720` (`20×12 = 240` CTUs/frame, `64×16` bottom boundary CTU handling), 60 frames (`14,400` CTUs) |
| **Sample Conformance vs. HM 18.0** | **60 / 60 frames exact (`82,944,000 / 82,944,000` samples, `Global Max Diff = 0`)** |
| **Bitstream Size & Compression** | `2,067,958 B` (`50.14 : 1` vs. `103,680,000 B` raw 10-bit packed, `8,271.83 kbps` @ 30 fps, `0.299 bpp`) |
| **10-Bit Quality (PSNR)** | **Y:** `41.56 dB` \| **Cb:** `43.91 dB` \| **Cr:** `45.06 dB` \| **YUV (6:1:1):** `42.29 dB` |
| **Average Hardware Latency** | `6,586,724 cycles/frame` (`36.59 ms` / `27.33 fps` @ `180 MHz`, `32.93 ms` / `30.36 fps` @ `200 MHz`) |

### Multi-QP Rate-Distortion Sweep (`Foreman 128×128` 10-bit vs. HM 18.0)

Evaluated across `QP ∈ {22, 27, 32, 37}` with source metrics in [`qp_sweep_results.json`](qp_sweep_results.json), curve in [`rd_curve.svg`](rd_curve.svg).

| Operating Point | HM 18.0 Rate (kbps) | HM 18.0 PSNR-Y (dB) | HW Encoder Rate (kbps) | HW Encoder PSNR-Y (dB) | $\Delta$ PSNR (dB) | Sample Exactness | Max Diff | Conformance |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **QP = 22** | 186.56 | 42.83 | **419.92** | **42.33** | -0.50 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |
| **QP = 27** | 103.84 | 39.65 | **249.44** | **39.22** | -0.43 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |
| **QP = 32** | 64.00 | 36.58 | **165.68** | **37.41** | +0.83 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |
| **QP = 37** | 38.40 | 33.62 | **115.20** | **34.77** | +1.15 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |

The earlier single-pass hardware search measured **+145.52% BD-Rate** and **−5.02 dB BD-PSNR** against the multi-pass software search. See the [feature inventory](docs/H265_CONFORMANCE_MATRIX.md).

</details>
