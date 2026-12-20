# patches/

## 0001-add-bvc2-decoder.patch

给 jellyfin-ffmpeg 加上 bytevc2 解码能力。**15 个文件 / 107 行插入**。

### 来源

移植自 [librempeg](https://github.com/librempeg/librempeg) 的两个提交（作者 Paul B Mahol）：

| 提交 | 内容 |
| --- | --- |
| `c0984cae71` (2025-11-27) `avcodec: add BVC2 decoder` | 主体：codec id / descriptor / CBS / vvc 入口 / isom tag |
| `54e926c86b` (2026-02-24) `avcodec: add back BVC2 support` | `cbs_bvc2_split_fragment` + `ff_cbs_type_bvc2`（拆分后的 CBS 布局） |

**不能直接 cherry-pick**：jellyfin-ffmpeg 8.1.3 的 `libavutil` 是 60.x，librempeg master 是 61.x；
而且 librempeg 的首个提交写的是**拆分前**的 `cbs_h2645.c` 单文件布局，jellyfin 已经拆成
`cbs_h264.c` / `cbs_h265.c` / `cbs_h266.c`。所以本 patch 是按 jellyfin 的实际布局**手工重写**的，
不是 git 导出的原始 diff。

### 改动清单

| 文件 | 改动 |
| --- | --- |
| `configure` | `CONFIG_EXTRA` 加 `cbs_bvc2`；`cbs_bvc2_select`；`bvc2_decoder_select="cabac cbs_bvc2 golomb videodsp vvc_sei"` |
| `libavcodec/Makefile` | `OBJS-$(CONFIG_CBS_BVC2)` + `OBJS-$(CONFIG_BVC2_DECODER)` |
| `libavcodec/codec_id.h` | 新增 `AV_CODEC_ID_BVC2` |
| `libavcodec/codec_desc.c` | 新增 bvc2 描述（复用 `ff_vvc_profiles`） |
| `libavcodec/allcodecs.c` | `extern const FFCodec ff_bvc2_decoder` |
| `libavcodec/cbs_internal.h` | `CBS_BVC2` 宏 + `type_bvc2` 声明 |
| `libavcodec/cbs.c` | 类型表与 codec id 表各加一项 |
| `libavcodec/cbs_h266.c` | `cbs_bvc2_split_fragment()` + `ff_cbs_type_bvc2`（**核心**） |
| `libavcodec/cbs_h2645.c` | `ff_cbs_h2645_unit_requires_zero_byte` 认 BVC2 |
| `libavcodec/cbs_sei.c` | `ff_cbs_sei_find_type` 的 H266 分支并入 BVC2 |
| `libavcodec/h2645_parse.c` | NAL 头按 VVC 规则解析 |
| `libavcodec/vvc/dec.c` | `ff_cbs_init(ctx->codec_id)` + `ff_bvc2_decoder` 注册 |
| `libavcodec/vvc/Makefile` | bvc2 复用 vvc 的 15 个 .o |
| `libavformat/cbs.h` | `CBS_BVC2 0` |
| `libavformat/isom_tags.c` | `bvc2` 四字码 → `AV_CODEC_ID_BVC2` |

### 关键设计点

`cbs_bvc2_split_fragment` **不做 VVCC 头解析**，而是直接把 `bv2C` 盒里的数据按 4 字节长度前缀切 NAL。
这是 bvc2 与 vvc 唯一的容器层差异——也解释了为什么「把 `bv2C` 改写成 `vvcC`」骗不过去：
参数集的布局本身不同，vvc 的解析器第一步就会 reject。

`ff_cbs_init(&s->cbc, avctx->codec_id, avctx)` 是把硬编码的 `AV_CODEC_ID_VVC` 换成
`avctx->codec_id`，让 bvc2 能选中自己的 CBS 类型。**这行是整条链路的枢纽**，
上游若重构该调用点，patch 会失败——正是想要的告警。

### 维护

上游升级用 `bash scripts/prepare.sh` 验证；`git apply --3way` 失败时按 `.rej` 手工修本 patch。

### 许可

源自 GPLv3 的 librempeg。因此构建必须带 `--enable-gpl --enable-version3`，产物按 GPLv3 分发。

---

## 0002-bvc2-mp4-tag.patch

在 `libavformat/movenc.c` 的 `codec_mp4_tags[]` 補上一行：

```c
{ AV_CODEC_ID_BVC2,            MKTAG('b', 'v', 'c', '2') },
```

### 為什麼需要這個 patch

- `0001-add-bvc2-decoder.patch` 只在 `libavformat/isom_tags.c`（`ff_codec_movvideo_tags`）註冊了 `bvc2`，使 `-f mov` 與解封裝可以運作；但 `-c copy -f mp4` 封裝時會查詢 `movenc.c` 的 `codec_mp4_tags[]`，缺少該項目會報錯：
  `Could not find tag for codec bvc2 in stream #0, codec not currently supported in container`
- 加上 `-tag:v bvc2` 也無法繞過，因為 `validate_codec_tag()` 要求 `(codec_id, tag)` 必須成對出現在 `codec_mp4_tags[]` 中。

### 往返機制

- **寫入**：`mov_write_video_tag()` 沒有 `bvc2` 專屬分支，會落到 `else if (extradata_size > 0) mov_write_glbl_tag()`，將 extradata 寫入 `glbl` box。
- **讀回**：`mov.c` 的 atom 表已有 `{ 'g','l','b','l', mov_read_glbl }`，可原樣讀回，不需第三個 patch。

### 接線斷言

`scripts/prepare.sh` 會在套用 `patches/*.patch` 後執行 `grep -q 'AV_CODEC_ID_BVC2' libavformat/movenc.c`，確保本 patch 確實套入。
