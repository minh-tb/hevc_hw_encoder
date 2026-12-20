# Runtime resolution and extended video interface

The two catalog cores use one RTL tree. Version 1.0 uses `hevc_encoder_axi_top` and the original 32-bit video bus. Version 2.0 uses `hevc_encoder_v2_axi_top` with a 64-bit bus. Both default to a 1920×1080 ceiling. The legacy preset overrides both dimensions to 128, and the small AXI and RAL fixtures override both to 64.

## Programming sequence

1. Read the ceiling at `0x20`. Set the active resolution at `0x4C` while idle. Both use width in bits 31–16 and height in bits 15–0. Zero in either half selects that half's configured maximum. Dimensions must be multiples of eight and at least 16.
2. On v2, check `0x54` before programming `0x50`. Select one of the formats in the table below. Write the low byte while idle. The upper bytes are reserved.
3. Issue START. A rejected request sets `0x48[0]`. On v2, inspect `0x58` for sticky diagnostics. Write ones to clear individual bits. A simultaneous fault takes precedence over clearing.
4. Supply the input only on accepted AXI-Stream transfers. Check the status again at completion. An out-of-space segment stops accepting bytes before issuing a write past its reservation. Abort and reset the core if this occurs.

| v2 address | Reset | Meaning |
| --- | --- | --- |
| `0x50` | `0x05` | Bits 1–0 select monochrome, 4:2:0, 4:2:2 or 4:4:4. Bits 3–2 select 8, 10, 12 or invalid. Bit 4 enables both implicit intra and explicit inter RDPCM. Bit 5 enables cross-component prediction on 4:4:4. Bit 6 enables IBC signaling and bit 7 enables Palette coding. |
| `0x54` | `0xFFFF` | Read-only. Each supported format sets bit `3 × chroma_format_idc + depth_code`. Bits 15–12 correspond to the four tool bits. |
| `0x58` | `0` | Bits 0–7 indicate unsupported format, unsupported tools, framing or padding, DDR address bounds, read response, write response, capacity overflow, and a format write while busy. |

Version 1.0 reads zero at the three extension addresses and ignores their writes. The existing registers through `0x4C` retain their original layout.

## Runtime formats

| Sampling | 8-bit | 10-bit | 12-bit | Cb and Cr dimensions for a W × H picture | Crop units (horizontal × vertical) |
| --- | --- | --- | --- | --- | --- |
| Monochrome | `0x00` | `0x04` | `0x08` | No chroma planes | 1 × 1 |
| 4:2:0 | `0x01` | `0x05` | `0x09` | W/2 × H/2 | 2 × 2 |
| 4:2:2 | `0x02` | `0x06` | `0x0A` | W/2 × H | 2 × 1 |
| 4:4:4 | `0x03` | `0x07` | `0x0B` | W × H | 1 × 1 |

With RDPCM and SCC off, 4:2:2 at 8 or 10 bits signals Main 4:2:2 10. At 12 bits it signals Main 4:2:2 12. The 4:4:4 profiles signal the selected depth and use a single coding tree with `separate_colour_plane_flag = 0`. Both color formats use profile ID 4.

## Runtime bit depth

The v2 wrapper uses one 12-bit sample path. Set the depth before START and keep it fixed for the sequence. For 4:2:0 with RDPCM and SCC off the encoder signals Main for 8 bits, Main 10 for 10 bits and Main 12 (profile 4) for 12 bits. Extended precision processing stays off.

The luma QP register accepts 0 through 51. The transform uses a seven-bit internal QP after adding 0, 12 or 24 according to bit depth. The encoder adds the chroma offsets before applying the bit-depth bias. The 4:2:0 quantizer uses the nonlinear chroma table. For 4:2:2 and 4:4:4 the mapped value is `min(qPi, 51)`. All DPB samples occupy 16 bits, even at 8 bits. For planar verification files only, use one byte per 8-bit sample or two little-endian bytes per 10- or 12-bit sample.

## Residual DPCM

On v2, check `0x54[12]` and OR `0x10` into any format in the table before START. This enables both RDPCM flags for the sequence. For example, `0x15` keeps the default 4:2:0 10-bit input and enables RDPCM. Return to `0x05` for Main 10.

With SCC off, RDPCM requires the Main 4:4:4 family of range extension profiles (profile ID 4) at the selected depth. This applies to all four input formats. The chroma format in the SPS and the DDR plane dimensions still match the selected input. A decoder limited to Main 10 cannot be assumed to support this profile.

Intra blocks with horizontal or vertical prediction use implicit RDPCM for 4×4 transform skip and for transquant bypass at 4×4 through 32×32. Eligible inter blocks signal whether to use RDPCM and, when active, the direction. The skip path feeds reconstructed residuals back into the predictor. Its extra cycles depend on the number of directional trials.

## Cross-component prediction

Check `0x54[13]` before setting `0x50[5]`. CCP is available on 4:4:4 at all three depths. With SCC off, the valid codes are `0x23`, `0x27`, `0x2B` for CCP and `0x33`, `0x37`, `0x3B` for CCP with RDPCM. Other chroma formats with bit 5 set cause START to fail and set `0x58[1]`. Use the matching Main 4:4:4 range extension profile or the Screen-Extended Main 4:4:4 family below.

CCP uses the reconstructed luma residual before clipping and filtering. It can change Cb or Cr even when that component has no coded coefficients. The PPS enables CCP, and the SPS advertises the range extension. The encoder chooses a scale for each eligible chroma plane. Chroma replay increases latency and needs no additional external memory.

## Screen content coding

Check `0x54[14]` for IBC and `0x54[15]` for Palette before setting the corresponding format bits. Both are available on monochrome, 4:2:0 and 4:4:4 at 8 or 10 bits. START rejects SCC on 4:2:2 or at 12 bits with `0x58[1]` set. The combination rules for CCP still apply.

Setting either bit selects profile ID 9. Use a Screen-Extended Main or Main 10 decoder for 4:2:0 without RDPCM. All other SCC formats require the Screen-Extended Main 4:4:4 family at the selected depth. For example, `0x55` enables IBC signaling and RDPCM on 10-bit 4:2:0. The SPS still describes 4:2:0 samples and the input packing is unchanged.

[Stage 8C](phase8c_verification.md) covers the 78 accepted format bytes and 178 invalid STARTs. [Stage 8D](phase8d_verification.md) adds pre-filter storage and candidate lookup. With IBC enabled, reserve the extra DDR space below before START. [Stage 8F](phase8f_verification.md) enables one-entry Palette coding for uniform 8×8, 16×16 and 32×32 leaves. The frontend keeps the 128-entry predictor on chip and restores it at WPP row starts. Palette adds no DDR surface. Multi-entry and escape-coded candidates remain unselected at this checkpoint.

IBC uses explicit uni-L0 prediction for square 8×8, 16×16 and 32×32 CUs. An IDR picture carries a P slice with only the current picture in L0. In subsequent P and B slices, L0 ends with the current picture and L1 retains its temporal references. Weight tables and weighted prediction apply only to temporal references. Current-picture prediction reads committed samples before deblocking or SAO.

The stream uses `use_integer_mv_flag = 0`. Temporal vectors retain quarter-sample precision. Current-picture differences use integer luma samples. An odd displacement on a subsampled axis uses four chroma taps. The complete footprint must stay inside the picture, tile and independent slice and satisfy the coding order and wavefront constraints. If the signed difference cannot fit the 12-bit syntax FIFO, the encoder discards that candidate.

## Monochrome

With RDPCM and SCC off, the monochrome profiles use profile ID 4 with the matching bit depth and monochrome constraints. The encoder writes one Y plane, sends one checksum and omits chroma prediction, chroma CBFs, chroma SAO and chroma weighting syntax. I_PCM emits only Y samples. The DPB has no Cb or Cr region. The source reorder buffer keeps the same fixed CTU allocation with both unused lanes zeroed.

Set the format before programming the right and bottom crop at `0x2C`. The CSR takes pixel offsets. For an axis with a crop unit of two, the low bit reads back as zero. Rewrite the crop on a format change if its intended display window changes.

## Input transfers

Each transfer carries one luma sample. In v1 the three 10-bit samples start at bits 0, 10 and 20. In v2 the right-aligned Y, Cb and Cr lanes start at bits 0, 16 and 32. Zero all unused bits, including bits 63–48 and both chroma lanes for monochrome. Keep data and sidebands stable while stalled.

Send CTUs in raster order and all 4096 samples within each CTU in raster order. Assert TUSER on the first accepted beat of each frame and TLAST on beat 4095 of each CTU, counting from zero. Replicate the final valid column and row outside the active rectangle. For a padded coordinate, clamp to the active picture before deriving chroma coordinates. In 4:2:0 repeat each chroma value across 2×2 luma positions. In 4:2:2 repeat horizontally across 2×1 positions. In 4:4:4 each sample is distinct. Only use a format when its capability bit is set.

| Active size | CTU grid | Transfers per frame |
| --- | --- | ---: |
| 64×64 | 1×1 | 4,096 |
| 136×136 | 3×3 | 36,864 |
| 1920×1080 | 30×17 | 2,088,960 |

## DDR reservation

Use coded dimensions before display cropping. Let `P = width × height` and `N = ceil(width / 64) × ceil(height / 64)`. Each DPB picture has 16-bit planar samples, so its byte stride S is 2P, 3P, 4P or 6P for monochrome through 4:4:4. The first eight slots hold reconstructions. Sixteen original-picture slots begin at byte 8S. A single segment scratch area follows the original-picture slots.

| Interface | Source bytes per CTU per slot | Segment bytes per CTU | Exclusive end | 1920×1080 reset format |
| --- | ---: | ---: | --- | ---: |
| v1 | 16,384 | 32,768 | 8S + 294912N | 200,171,520 |
| v2 with IBC off | 32,768 | 65,536 | 8S + 589824N | 350,576,640 |

The Verilator models index the full AXI word address and allocate only touched words. The extended wrapper records address faults on accepted address transactions. That diagnostic does not provide bus isolation.

With IBC off, reserve **400,343,040 bytes** for 1920×1080 v2 if any sequence can use 4:4:4. This covers eight slots of 12,441,600 bytes plus source and segment storage for 510 CTUs. Recalculate the offsets after switching formats.

When `0x50[6]` is set, the pre-filter surface starts at the previous exclusive end `8S + 589824N`. Reserve another `32768N` bytes, giving an exclusive end of `8S + 622592N`. The 1920×1080 reservation for 4:4:4 with IBC is **417,054,720 bytes**. The segment store retains its original limit. Palette alone does not change the allocation.

Each raster CTU has a 32 KiB region with 8 KiB per plane in Y, Cb, Cr order and 8 KiB reserved. A 32-byte AXI beat stores one 4×4 block of sixteen zero-extended 16-bit samples in raster order. The byte address relative to the surface is `32768 × ctuAddrRs + 8192 × plane + 32 × (16 × blockY + blockX)`, where block coordinates are in the component grid of the CTU. Unused areas, padding and absent chroma planes receive no writes. The hardware reuses the region after frame completion.

## Reproducing the checks

In Windows PowerShell 5.1, run the commands from the repository root with Icarus, Verilator, Vivado, ModelSim and the local HM 18.0 binaries available. A local HM debug dump that processes three components unconditionally can crash on monochrome pictures. The monochrome test builds a private HM 18.0 decoder with CMake and MinGW when it detects that loop. The only source change is the loop bound in the optional pre-filter dump. HM still applies its usual decoding, filtering and checksum checks.

Check each native command's exit code before continuing. Use a new build directory per revision.

```powershell
$build = Join-Path $PWD 'build_verilator/extended_gate'
$env:VIVADO_PART = 'xczu7ev-ffvc1156-2-e'
foreach ($version in '1','2') {
    $env:HEVC_IP_VERSION = $version
    foreach ($flow in 'package_ip','verify_ip_catalog') {
        vivado.bat -mode batch -nojournal -nolog -source "synth/$flow.tcl"
        if ($LASTEXITCODE) { throw "$flow failed for v$version" }
    }
}
python -B uvm/run_extended_ral.py
if ($LASTEXITCODE) { throw 'Extended register audit failed' }
python -B scripts/extended_checks.py --build-dir $build
if ($LASTEXITCODE) { throw 'Directed checks failed' }
python -B scripts/depth_checks.py --build-dir $build
if ($LASTEXITCODE) { throw 'Depth checks failed' }
python -B scripts/depth_checks.py --monochrome --build-dir $build
if ($LASTEXITCODE) { throw 'Monochrome checks failed' }
foreach ($format in '422','444') {
    python -B scripts/depth_checks.py --chroma $format --build-dir $build
    if ($LASTEXITCODE) { throw "Chroma checks failed for $format" }
}
python -B scripts/depth_checks.py --chroma 444 --switch-only --build-dir $build
if ($LASTEXITCODE) { throw 'Chroma transitions failed' }
python -B scripts/rdpcm_checks.py --build-dir $build
if ($LASTEXITCODE) { throw 'RDPCM checks failed' }
python -B scripts/ccp_checks.py --build-dir $build
if ($LASTEXITCODE) { throw 'CCP checks failed' }
python -B scripts/format_checks.py --build-dir $build
if ($LASTEXITCODE) { throw 'Runtime format matrix failed' }
python -B scripts/rext_integration.py --build-dir $build
if ($LASTEXITCODE) { throw 'RExt integration failed' }
python -B scripts/ceiling_checks.py --build-dir $build --small
if ($LASTEXITCODE) { throw 'Partial-frame AXI checks failed' }
python -B scripts/ceiling_checks.py --build-dir $build
if ($LASTEXITCODE) { throw 'Full-frame AXI checks failed' }
foreach ($version in 'v1','v2') {
    $flags = @()
    if ($version -eq 'v2') { $flags += '--extended' }
    python -B scripts/phase5_integration.py --jobs 3 --name "$build/legacy/$version" @flags
    if ($LASTEXITCODE) { throw "Legacy suite failed for $version" }
    python -B scripts/verify.py --streams --axi-res --jobs 3 --threads 1 --build-dir "$build/$version" @flags
    if ($LASTEXITCODE) { throw "Stream suite failed for $version" }
}
python -B scripts/extended_checks.py --compare --build-dir $build
if ($LASTEXITCODE) { throw 'Main10 parity failed' }
```

The legacy and stream suites instantiate the shared encoder core. The four AXI sequences exercise the catalog top levels without resetting between sequences. The AXI testbench exports the bitstream only, so its reconstruction digest is calculated from the HM output. The core comparisons check every reconstructed sample against the decoder. They allow the two layouts to take different cycle counts.
