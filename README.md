# ffmpeg-bvc2

基於 [jellyfin-ffmpeg](https://github.com/jellyfin/jellyfin-ffmpeg) 建置、**附加 ByteVC2（`bvc2`）解碼與 MP4 重新封裝能力**的精簡靜態版 FFmpeg（Windows x86_64）。

ByteVC2 是字節跳動的私有視訊編碼（≈ H.266/VVC 的衍生實作）。主線與 Jellyfin 版 FFmpeg 皆未內建其解碼器，
讀取這類片源會回報 `codec_name=unknown`。本倉庫在上游之上套用兩份小型 patch（`0001` 約 107 行、`0002` 補上 MP4 封裝 tag），將
[librempeg](https://github.com/librempeg/librempeg) 的 `bvc2` 支援移植過來，並透過 `--disable-everything`
白名單編譯出單檔靜態精簡版 `ffmpeg.exe` 與 `ffprobe.exe`。

## 為什麼是 patch 而不是完整 fork

`bvc2` 的改動量很小：**15 個檔案 / 107 行插入**（外加 `movenc.c` 1 行 MP4 tag），且主體直接**複用上游既有的 VVC 解碼器**
（`libavcodec/vvc/*` 幾乎不需改動，僅新增一個 `FFCodec` 入口與一個 CBS 類型）。

| | patch（本倉庫） | fork 整個 FFmpeg |
| --- | --- | --- |
| 倉庫體積 | 數十 KB | 完整 FFmpeg 歷史（數 GB） |
| 上游升級 | 改 `UPSTREAM_COMMIT`；patch 對不上**立刻建置失敗** | merge；衝突容易靜默錯位 |
| 程式碼審查 | 只需檢視這兩份小 patch | 淹沒在 FFmpeg 歷史中 |

「patch 對不上就失敗」是刻意設計：寧可建置亮紅燈，也不要靜默產出不含 `bvc2` 的執行檔。

## `bvc2` 的工作原理

關鍵在於**容器層的差異**，而非編碼演算法本身：

1. `libavformat/isom_tags.c` 將 MP4 的 `bvc2` 四字碼映射到 `AV_CODEC_ID_BVC2`（`0001` patch）；
2. `libavformat/movenc.c` 在 `codec_mp4_tags[]` 補上 `AV_CODEC_ID_BVC2` ↔ `bvc2`，使 `-c copy -f mp4` 重新封裝可正常寫出並透過 `glbl` box 往返（`0002` patch）；
3. `libavcodec/cbs_h266.c` 新增 `ff_cbs_type_bvc2`，複用 VVC 的 NAL 讀寫，
   但使用自己的 `cbs_bvc2_split_fragment`——**不做 VVCC 標頭解析**，
   直接將 `bv2C` 中的原始資料依 4 位元組長度前綴切分 NAL；
4. `libavcodec/vvc/dec.c` 將 `ff_cbs_init(&s->cbc, AV_CODEC_ID_VVC, ...)` 改為
   `avctx->codec_id`，讓 `bvc2` 走上述 CBS 類型；
5. 額外註冊 `ff_bvc2_decoder`，其餘皆複用 VVC 解碼器。

> 這也是為什麼「把 `bv2C` 改寫成 `vvcC`、把 `bvc2` 改寫成 `vvc1`」無法繞過：
> 參數集盒的結構本身不同，VVC 的 VVCC 解析器會在第一步直接失敗。

## 用法

由 [Releases](../../releases) 下載最新 `ffmpeg-bvc2-win64-<sha>.tar.xz` 解壓縮取得 `bin\ffmpeg.exe` 與 `bin\ffprobe.exe`：

```cmd
:: 驗證 bvc2 解碼器與編碼器
ffmpeg.exe -hide_banner -decoders | findstr /i "bvc2"
ffmpeg.exe -hide_banner -encoders | findstr /i "nvenc qsv libx26 wrapped_avframe pcm_s16le"

:: 純解封裝／無損重封裝（MP4 重新封裝已支援 bvc2）
ffmpeg.exe -i input.mp4 -c copy -movflags +faststart -f mp4 out.mp4

:: 轉成 H.264 / HEVC（軟體或硬體加速）
ffmpeg.exe -i input.mp4 -c:v libx264 -c:a copy out_h264.mp4
ffmpeg.exe -i input.mp4 -c:v libx265 -c:a copy out_hevc.mp4
ffmpeg.exe -i input.mp4 -c:v hevc_nvenc -c:a copy out_nvenc.mp4
```

帶 CENC 加密的片源可加上 `-decryption_key <hex>`。

## 建置與 CI 流程

GitHub Actions（`.github/workflows/build.yml`）在推送 `main` 或 `v*` 標籤時會自動執行：

1. **`Verify patch applies`**：檢出 `UPSTREAM_COMMIT` 並驗證 `patches/`（`0001` + `0002`）可乾淨套用與接線完整（含 `movenc.c` 斷言）。
2. **`Windows x86_64`**（MSYS2 `CLANG64`，全靜態連結）：
   - 安裝精簡工具鏈（`clang`、`lld`、`nasm`、`pkgconf`、`x264`、`x265`、`libvpl`、`zlib`、`libxml2`）與釘版 `nv-codec-headers`（NVENC API 13.0，對應 570+ 驅動）。
   - 執行 `scripts/build.sh` 編譯並做編解碼器／容器／濾鏡斷言（含 `bvc2`、`pcm_u8`、`wrapped_avframe`、`pcm_s16le`、`dash`）。
   - 執行 `scripts/smoke-test-windows.ps1` 自動軟體冒煙測試（補靜音、封面轉檔含無副檔名 `png_pipe`、`concat` 合併、`libx265` 軟編、`ffprobe` 探測；暫存皆置於 `RUNNER_TEMP` 不混入產物）。
   - 執行 `scripts/test-bvc2-suite.ps1` 驗收測試套件（免真實 `bvc2` 片源即可驗證合成 `bvc2` 容器 MP4／MOV 重封裝、`glbl` box、`-f null -` 解碼抽驗與主要管線）。
   - 打包為 `ffmpeg-bvc2-win64-<sha>.tar.xz`。
3. **`Release`**（僅於推送 `v*` 標籤時執行）：自動發布永久 GitHub Release 並附上產物壓縮檔。

### 本地驗收測試（Windows PowerShell 5.1）

```powershell
# 免真實片源驗證（MP4/MOV 重封裝、glbl box、null 解碼抽驗、concat、補靜音、封面轉檔）
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\test-bvc2-suite.ps1 -BinDir C:\path\to\bin

# 帶真實片源驗證（可選 -Key、沒有 NVIDIA 顯卡時加 -NoNvenc）
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\test-bvc2-suite.ps1 `
    -BinDir C:\path\to\bin `
    -RealFile X:\input.enc.mp4 -Key 0123456789abcdef0123456789abcdef
```

### 本地復現建置（MSYS2 `CLANG64` 或 Linux 環境）

```bash
bash scripts/prepare.sh /tmp/src          # clone + pin + 套用 patch + 接線斷言
bash scripts/build.sh   /tmp/src /tmp/dist
```

`scripts/build.sh` 與 CI 使用同一份建置腳本，本地失敗可直接對照除錯。

### 上游升級

```bash
# 1. 更新釘選提交
echo <新提交 SHA> > UPSTREAM_COMMIT
# 2. 本地驗證 patch 套用與接線斷言
bash scripts/prepare.sh /tmp/src
# 3. 若 patch 對不上，依 .rej 修正 patches/*.patch 後重新驗證
```

## 產物內容與啟用元件

| 平台 | 產物檔名 | 內含執行檔 |
| --- | --- | --- |
| Windows x86_64 | `ffmpeg-bvc2-win64-<sha>.tar.xz` | `bin/ffmpeg.exe`、`bin/ffprobe.exe` |

本倉庫採用 `--disable-everything` 白名單精簡編譯，啟用元件如下：

- **解碼器**：`bvc2`、`vvc`、`h264`、`hevc`、`aac`、`flac`、`mp3`、`ac3`、`eac3`、`opus`、`vorbis`、`pcm_s16le`、`pcm_u8`、`mjpeg`、`png`、`webp`
- **編碼器**：`aac`、`mjpeg`、`libx264`、`libx265`、`h264_nvenc`、`hevc_nvenc`（NVENC API 13.0）、`h264_qsv`、`hevc_qsv`（Intel oneVPL / `libvpl`）、`wrapped_avframe`、`pcm_s16le`（供 `-f null -` 解碼抽驗）
- **解封裝器／輸入裝置**：`mov`、`mpegts`、`hls`、`dash`（`libxml2`）、`matroska`、`mp3`、`wav`、`flac`、`ogg`、`aac`、`concat`、`image2`、`jpeg_pipe`、`png_pipe`、`webp_pipe`、`lavfi`
- **封裝器**：`mp4`、`mpegts`、`matroska`、`null`、`image2`
- **濾鏡**：`scale`、`format`、`aformat`、`aresample`、`atrim`、`trim`、`crop`、`transpose`、`null`、`apad`、`anullsrc`
- **協定／TLS**：`file`、`pipe`、`http`、`https`、`tcp`、`tls`、`crypto`、`data`（Windows 內建 SChannel TLS + `zlib`）
- **解析器／BSF**：`h264`、`hevc`、`vvc`、`aac`、`mjpeg`、`png`、`webp`；`h264_mp4toannexb`、`hevc_mp4toannexb`、`vvc_mp4toannexb`、`aac_adtstoasc`
- **刻意未啟用**：字幕（`libass`／`subtitles`／`ass`）、`ffplay`

> 編譯時啟用 `--enable-gpl --enable-version3`（`bvc2` 程式碼來自 GPLv3 的 `librempeg`，
> 且 `x264`／`x265` 本身為 GPL）。因此產物以 **GPLv3** 授權，散布時須一併提供對應原始碼（本倉庫 + 上游提交）。

## 授權

本倉庫的 patch 移植自 [librempeg](https://github.com/librempeg/librempeg)（作者 Paul B Mahol，GPLv3），
上游基底為 [jellyfin-ffmpeg](https://github.com/jellyfin/jellyfin-ffmpeg)。建置產物因包含 GPL 元件，依 **GPLv3** 條款散布。
