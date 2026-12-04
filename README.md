# High-Performance Synthesizable HEVC/H.265 Main10 Hardware Video Encoder

A synthesizable Verilog / SystemVerilog RTL implementation of a pipelined **HEVC (ITU-T H.265 / ISO/IEC 23008-2) Main10** video compression hardware encoder. The architecture accelerates the full encoding loop—from raw 10-bit YUV 4:2:0 video frames to standard-compliant Annex-B NAL bitstreams—targeting modern FPGA and SoC platforms.

---

## Key Results Summary

- **60-Frame 720p HD Bit-Exact Conformance:** **60 / 60 frames (`82,944,000 / 82,944,000` samples across Y, Cb, Cr) 100.00% bit-exact (`max_diff = 0`)** against Fraunhofer **HM 18.0** (`TAppDecoder -d 10`, Deblocking + SAO enabled) on `Foreman 1280×720` 10-bit (`41.56 dB` Y-PSNR, `42.29 dB` YUV-PSNR, `2,067,958 B` bitstream, `8,271.83 kbps` @ 30 fps, `50.14:1` compression vs. raw 10-bit packed).
- **Multi-Profile Conformance:** **100.00% bit-exact (`max_diff = 0`)** across `Foreman 128×128` 3-frame (`28,560 / 28,560` CABAC bins, `3,132 B`), 15-frame (`368,640 / 368,640` samples, `17,879 B`), and 4-QP sweep (`QP ∈ {22, 27, 32, 37}` in [`qp_sweep_results.json`](qp_sweep_results.json)), with bit-identical SHA-256 outputs across **Verilator 5.054** and **AMD Vivado `xsim`**.
- **Measured 720p Pipeline Throughput (`14,400` CTUs, `240` CTUs/frame):** `27,445 cycles/CTU` average CTU period (`T_DB = 5,994 cycles/CTU`, `Stall_CABAC = 0.00%`, `Stall_Inloop = 0.92%`), averaging `6,586,724 cycles/frame` — **`27.33 fps`** @ `180 MHz`, **`28.62 fps`** @ `188.5 MHz`, **`30.36 fps`** @ `200 MHz` (`22.77 fps` @ `150 MHz`).
- **AMD Zynq UltraScale+ (`xczu19eg-ffvb1517-2-e`, Vivado 2026.1):**
  - **Out-of-Context Synthesis (`180 MHz`):** `243,266 LUTs (46.54%)`, `169,846 FFs (16.25%)`, `60.0 BRAM Tiles (6.10%)`, `54 DSPs (2.74%)`, **$F_{\max} = 188.50\text{ MHz}$** (`WNS = +0.250 ns`, `TNS = 0.000 ns`, `5.031 W`).
  - **Post-Route Implementation (`150 MHz`):** `257,647 LUTs (49.29%)`, `180,850 FFs (17.30%)`, `60.0 BRAM Tiles (6.10%)`, `54 DSPs (2.74%)`, **$F_{\max} = 149.41\text{ MHz}$** (`WNS = -0.026 ns`, `WHS = +0.023 ns`, `0` hold violations, `0` latches, `5.980 W`).
- **SoC & Verification Completeness:** **64 / 64** SHA-256 identical production RTL and IP-XACT files ([`rtl/`](rtl/) ↔ [`ip_repo/hevc_encoder_v1_0/`](ip_repo/hevc_encoder_v1_0/)), `9 / 9` AXI4-Lite / AXI4 SoC integration tests passing, `14 / 14` module verification suites passing, and UVM verification with `100%` functional coverage.

---

## AMD Zynq UltraScale+ FPGA Metrics (`xczu19eg-ffvb1517-2-e`)

Out-of-context synthesis and post-route implementation results for top-level `hevc_encoder_axi_top` in **AMD Vivado 2026.1 Enterprise**:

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

## Video Quality, Bitrate & Conformance

### 720p HD 60-Frame Encode (`Foreman 1280×720`, 10-bit 4:2:0, 30 fps, SAO ON)

| Metric | Result |
|---|---|
| **Resolution & Frame Grid** | `1280×720` (`20×12 = 240` CTUs/frame, `64×16` bottom boundary CTU handling), 60 frames (`14,400` CTUs) |
| **Sample Conformance vs. HM 18.0** | **60 / 60 frames exact (`82,944,000 / 82,944,000` samples, `Global Max Diff = 0`)** |
| **Bitstream Size & Compression** | `2,067,958 B` (`50.14 : 1` vs. `103,680,000 B` raw 10-bit packed; `8,271.83 kbps` @ 30 fps, `0.299 bpp`) |
| **10-Bit Quality (PSNR)** | **Y:** `41.56 dB` \| **Cb:** `43.91 dB` \| **Cr:** `45.06 dB` \| **YUV (6:1:1):** `42.29 dB` |
| **Average Hardware Latency** | `6,586,724 cycles/frame` (`36.59 ms` / `27.33 fps` @ `180 MHz`, `32.93 ms` / `30.36 fps` @ `200 MHz`) |

### Multi-QP Rate-Distortion Sweep (`Foreman 128×128` 10-bit vs. HM 18.0)

Evaluated across `QP ∈ {22, 27, 32, 37}` (source metrics in [`qp_sweep_results.json`](qp_sweep_results.json), curve in [`rd_curve.svg`](rd_curve.svg)):

| Operating Point | HM 18.0 Rate (kbps) | HM 18.0 PSNR-Y (dB) | HW Encoder Rate (kbps) | HW Encoder PSNR-Y (dB) | $\Delta$ PSNR (dB) | Sample Exactness | Max Diff | Conformance |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **QP = 22** | 186.56 | 42.83 | **419.92** | **42.33** | -0.50 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |
| **QP = 27** | 103.84 | 39.65 | **249.44** | **39.22** | -0.43 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |
| **QP = 32** | 64.00 | 36.58 | **165.68** | **37.41** | +0.83 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |
| **QP = 37** | 38.40 | 33.62 | **115.20** | **34.77** | +1.15 dB | **73,728 / 73,728** | **0** | **100.00% PASS** |

- **Bjøntegaard Metrics:** **BD-Rate = `+145.52%`**, **BD-PSNR = `-5.02 dB`** (single-pass fixed-hardware RDO vs. multi-pass software search; see the subset/feature inventory in [`docs/H265_CONFORMANCE_MATRIX.md`](docs/H265_CONFORMANCE_MATRIX.md)).

---

## Key Hardware Modules

### 1. Prediction & Motion Estimation
- **Intra Prediction (`rtl/intra/`):** Rough Mode Decision (`intra_rmd.v` + `hadamard_satd_4x4.v`) evaluates 4 Luma modes (`Planar`, `DC`, `Hor`, `Ver`) via 4×4-tiled Hadamard SATD across `4×4` to `32×32` CU/PU sizes alongside 5-candidate Chroma Intra RDO (`Planar`, `Ver`, `Hor`, `DC`, `DM_CHROMA`). Final reconstruction (`intra_pred_top.v`, `intra_angular.v`) supports all 35 HEVC Luma modes.
- **Inter Prediction & Motion Compensation (`rtl/inter/`):** Hardware Test Zone Search (`tz_search.v`) backed by a `128×128` on-chip Luma search-window cache (`ref_search_cache.v`), half-pel / quarter-pel FME (`fme_search.v`, 8-tap Luma / 4-tap Chroma), True Dual-Port DPB window fetch (`mc_window_fetch.v`, `subpel_interpolation_core.v`), and 12-bit quarter-pel spatial AMVP / Merge candidate derivation (`mvp_predictor.v`, `mode_decision.v`).

### 2. Transform & Quantization Engine
- **2D Transform (`rtl/transform/`):** Synthesizable 1D/2D core supporting `4×4`, `8×8`, `16×16`, and `32×32` DCT-II and `4×4` DST-VII with dual-port matrix transposition (`transpose_ram_32x32.v`), zero-CBF IDCT bypass, and 2-bank `pred_sram` Inter TU prefetch overlap (single-depth RQT, `PART_2Nx2N`).
- **Dual-Lane Quantization (`rtl/quant/`):** Dual-lane forward (`fwd_quant.v`) and inverse (`inv_quant.v`) quantization with ITU-T Table 8-10 Chroma QP mapping and banked `coeff_buffer.v`.

### 3. Reconstruction & In-Loop Filters
- **Deblocking Filter (`rtl/inloop_filters/`):** Normative luma-only CBF boundary strength (`boundary_strength.v`) with `Bs == 0` fast-skip in `deblock_top.v`, grid-stepped traversal, 2-stage pipelined Luma filtering (`db_filter_luma.v`), and unmodified write-back bypass.
- **Sample Adaptive Offset & Frame Store (`decoder_inloop_filters.v`, `frame_store.v`):** Dual-bank CTU Ping-Pong buffering, inline fused Band Offset (BO) and Edge Offset (EO `0°/90°/135°/45°`) datapaths with 3-plane parallel RDO (`sao_stats.v`), and decoupled AXI4 DRAM writeback (`frame_store.v`).

### 4. CABAC Entropy Coding & AXI4 SoC Integration
- **Split Front-End / Back-End CABAC (`rtl/entropy/`):** 186 context models (`ctx_model_store.v`), hardware binarizers (`syntax_cu.v`, `syntax_pred.v`, `syntax_coeff.v`) with zero-CG skipping, binary arithmetic range coder (`range_coder.v`), 4-entry `cu_fifo` / `tu_meta_fifo`, and dual-bank `ctu_bin_ram_0/1` queues emitting byte-aligned Annex-B NAL bitstreams (`param_set_writer.v`, `nal_unit_packer.v`).
- **AXI4 / AXI4-Lite Wrapper (`rtl/top/hevc_encoder_axi_top.v`):** Memory-mapped control/status registers and AXI4 master/stream data movers packaged in [`ip_repo/hevc_encoder_v1_0/`](ip_repo/hevc_encoder_v1_0/).

---

## Verification, Demo & Documentation

### Simulation & Conformance Verification

```bash
# Multi-threaded Verilator 5.054 (recommended)
python scripts/run_verilator.py 3f --verify         # Foreman 128x128 3 frames vs. HM 18.0
python scripts/run_verilator.py 15f --verify        # Foreman 128x128 15 frames vs. HM 18.0
python scripts/run_verilator.py 720p_60f --verify   # Foreman 1280x720 60 frames vs. HM 18.0

# AMD Vivado xsim
python scripts/run_xsim.py 3f --verify
python scripts/run_xsim.py 15f --verify
python scripts/run_xsim.py axi --verify             # AXI4-Lite / AXI4 SoC integration suite

# Rate-distortion sweep, Vivado OOC synthesis & IP packaging
python scripts/run_qp_sweep_and_bd_rate.py --sim xsim
synth\run_vivado.bat synth
synth\run_vivado.bat package
```

### Standalone 720p 60-Frame Demo (`demo/`)

```bash
cd demo
TAppDecoder.exe -b hw_compressed.bin -o hw_decoded.yuv -d 10
python play_yuv.py
```

See [`demo/play_yuv.py`](demo/play_yuv.py) for playback controls and headless validation (`python play_yuv.py --check-only`).

### Documentation

- **System Datapath & Pipeline:** [`docs/datapath.md`](docs/datapath.md)
- **Top-Level Algorithm Flowchart:** [`docs/algorithmflowchart.md`](docs/algorithmflowchart.md)
- **Top-Level Port Connections & Interfaces:** [`docs/port_connections_hevc_top.md`](docs/port_connections_hevc_top.md)
- **Major Subsystems Flowcharts:** [`docs/bif_modules_flowcharts.md`](docs/bif_modules_flowcharts.md)
- **CABAC Entropy Coding Subsystem:** [`docs/CABAC.md`](docs/CABAC.md)
- **TU Quadtree, Transform & Quantization:** [`docs/TUQuadtree,Transform&Quantization_flowchart.md`](docs/TUQuadtree,Transform&Quantization_flowchart.md)
- **RTL FSM Reference Suite:** [`docs/fsm_reference.md`](docs/fsm_reference.md) — covering [Top & Control](docs/fsm/top_and_control_fsms.md), [Partition & Mode Decision](docs/fsm/partition_and_mode_decision_fsms.md), [Intra Prediction](docs/fsm/intra_prediction_fsms.md), [Inter Prediction](docs/fsm/inter_prediction_fsms.md), [Transform/Quant/Recon/DPB/RC](docs/fsm/transform_quant_recon_fsms.md), [In-Loop Filters](docs/fsm/inloop_filters_fsms.md), and [Entropy & NAL](docs/fsm/entropy_and_nal_fsms.md)
- **ITU-T H.265 Conformance Matrix:** [`docs/H265_CONFORMANCE_MATRIX.md`](docs/H265_CONFORMANCE_MATRIX.md)
- **Design Case Studies & Walkthrough:** [`docs/CASE_STUDIES.md`](docs/CASE_STUDIES.md) and [`docs/WALKTHROUGH.md`](docs/WALKTHROUGH.md)
