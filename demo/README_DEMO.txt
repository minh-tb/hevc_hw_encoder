================================================================================
H.265 / HEVC MAIN10 HARDWARE ENCODER IP (v4.1-720p-60f)
GOI DEMO & BAO CAO DO DAC 60 FRAME 720p (FOREMAN 1280x720 10-BIT, 30 FPS)
Target FPGA: AMD Zynq UltraScale+ (xczu19eg-ffvc1760-2-i) | Reference: HM 18.0
================================================================================

1. DANH SACH FILE TRONG GOI DEMO
--------------------------------------------------------------------------------
- orig_foreman_720p_60f_1280x720_10b.yuv : Video goc Foreman 1280x720, 10-bit
                                           YUV420p (yuv420p10le, 60 frame,
                                           dung luong 165.888.000 bytes).
- hw_compressed.bin                      : Bitstream HEVC (.bin) sinh ra truc tiep
                                           tu RTL phan cung (GOP IPBBBB...,
                                           60 frame, SAO ON, 2.067.958 bytes,
                                           SHA-256: 34F660D8CD7DD369...).
- hw_recon.yuv                           : Anh tai tao noi bo sau Deblock + SAO
                                           trong phan cung (165.888.000 bytes,
                                           SHA-256: 4750E493385032C2...).
- hw_decoded.yuv                         : Anh giai ma tu hw_compressed.bin bang
                                           HM 18.0 (165.888.000 bytes, SHA-256
                                           trung khop tuyet doi voi hw_recon.yuv).
- sim_720p_60f.log                       : Log mo phong chi tiet 60 frame 720p
                                           tren Verilator 5.054 (14.400 CTU
                                           profiler, Frame WallClock, 5.744.699 B).
- TAppDecoder.exe                        : Bo giai ma chuan HM 18.0 chay doc lap
                                           (kem 3 DLL MinGW: libgcc_s_seh-1.dll,
                                           libstdc++-6.dll, libwinpthread-1.dll).
- play_yuv.py                            : Trinh phat video YUV420p 10-bit
                                           (mac dinh 1280x720, 30 fps, auto-fit).

2. HUONG DAN CHAY DEMO NHANH (TRONG THU MUC DEMO)
--------------------------------------------------------------------------------
A. Giai ma bitstream phan cung bang bo giai ma chuan HM 18.0 (chay doc lap):
   TAppDecoder.exe -b hw_compressed.bin -o hw_decoded.yuv -d 10

B. Kiem tra tai file YUV 720p (headless check, khong can cua so GUI):
   python play_yuv.py --check-only

C. Trinh chieu so sanh song song 3 video 720p (mac dinh 30 fps, Space=Pause, Q=Thoat):
   python play_yuv.py

   Hoac chi xem goc + giai ma o ty le 50% (640x360 moi khung):
   python play_yuv.py --scale 0.5 orig_foreman_720p_60f_1280x720_10b.yuv hw_decoded.yuv

3. KET QUA DO DAC THUC TE TREN 60 FRAME 720p (14.400 CTU, SAO = ON)
--------------------------------------------------------------------------------
3.1. Chu ky chay & FPS thuc te tren khung hinh HD 720p (1280x720 = 20x12 = 240 CTU/frame,
     gom hang CTU duoi bien mot phan 64x16):
  - Frame 0 (I-slice)        : 5.526.202 chu ky -> 30,70 ms @ 180 MHz | 29,32 ms @ 188,5 MHz
  - Frame 1 (P-slice)        : 7.974.368 chu ky -> 44,30 ms @ 180 MHz | 42,30 ms @ 188,5 MHz
  - Frame 2..59 (58 B-frame) : TB 6.581.084 chu ky (min 4.921.065, max 8.143.299)
  - Trung binh ca 60 frame   : 6.586.724 chu ky/frame
      * @ 180,0 MHz (Post-Synth dat WNS +0,250 ns) : 36,59 ms/frame -> 27,33 fps
      * @ 188,5 MHz (Fmax OOC uoc tinh)            : 34,94 ms/frame -> 28,62 fps
      * @ 200,0 MHz (Tham chieu)                   : 32,93 ms/frame -> 30,36 fps

  - Thong ke Pipeline 14.400 CTU (60 frame):
      * T_fill (CTU 0 nap pipeline, TB 60 frame)   : 50.326,9 chu ky
      * T_steady (CTU 1..239 steady-state)         : 27.348,9 chu ky/CTU
      * T_avg (trung binh toan bo 14.400 CTU)      : 27.444,7 chu ky/CTU
      * T_DB trung binh (Deblock 4x4 grid gating)  :  5.994,4 chu ky/CTU
      * Stall_CABAC = 0,00% | Stall_Inloop = 0,92%

3.2. Ty le nen, Chat luong PSNR & Bit-Exact doi chieu HM 18.0:
  - Raw 10-bit packed (60 frame 720p) : 103.680.000 bytes (file yuv420p10le: 165.888.000 B)
  - HW Encoder bitstream              :   2.067.958 bytes (ty le nen 50,14 : 1)
  - Toc do bit @ 30 fps               :   8.271,83 kbps (0,29918 bpp)
  - PSNR 10-bit (so voi orig 720p)    :
      * Y-PSNR = 41,5605 dB | Cb-PSNR = 43,9146 dB | Cr-PSNR = 45,0601 dB
      * YUV-PSNR (6:1:1) = 42,2922 dB
  - Kiem chung Bit-Exact (hw_recon.yuv vs hw_decoded.yuv):
      * 60 / 60 frame dat 100,00% Bit-Exact: 82.944.000 / 82.944.000 mau khop tuyet doi
        (max_diff = 0 tren ca Y, Cb, Cr voi Deblocking + SAO bat day du).

4. CAC BAN VA RTL DA AP DUNG (TU KIEM CHUNG 60 FRAME 720p)
--------------------------------------------------------------------------------
  1) boundary_strength.v : Chi dung luma CBF cho bS = 1 theo H.265 Clause 8.7.2.4.
  2) mode_decision.v & hevc_encoder_top.v : Mo rong duong MV khong gian / AMVP / Merge
     tu 10-bit len 12-bit signed quarter-pel (loai bo tran MV > +/-511 qpel).
  3) tz_search.v         : Cong tru mo rong dau 11-bit va gioi han integer MV [-480, +480].
  4) hevc_encoder_top.v  : Double-buffer left_col va bao toan goc tren-trai CTU B2.
  5) hevc_encoder_top.v  : Dong bo AMVP rqt_root_cbf == 0 de bo qua IDCT/DC gia chroma
     khop tuyet doi voi syntax_coeff.v va HM 18.0.

5. TAI NGUYEN & TIMING TONG HOP (Post-Synthesis OOC, xczu19eg)
--------------------------------------------------------------------------------
  - Timing    : Fmax = 188,50 MHz | WNS = +0,250 ns @ 180 MHz | TNS = 0,000 ns
  - Tai nguyen: 243.266 LUT (46,54%) | 169.846 FF (16,25%) | 60,0 BRAM (6,10%) | 54 DSP (2,74%)
  - Cong suat : 5,031 W (Dynamic 3,892 W + Static 1,139 W) | IP-XACT 64/64
================================================================================
