# Windows-ARM-build

在 GitHub Actions (`windows-latest`, DISM 26100+) 上离线构建适用于 **GZVM / QEMU AArch64 (`edk2-aarch64-gzvm`)** 的精简 Windows 11 ARM64 虚拟磁盘镜像（`.qcow2` / `.raw.zst`）。

> 离线灌装、VirtIO 驱动注入、Appx/FoD 卸载、WOF CompactOS LZX 压缩与 ARM64 UEFI BCD 生成强依赖 Windows 原生 `DISM`、`Wof` 微过滤驱动与 `bcdboot/bcdedit`，因此构建在 Windows Runner 上执行，不建议在 Linux 环境本地拼装。

## 精简模式

| 模式 | 保留项 | 移除/禁用项 |
| :--- | :--- | :--- |
| `standard` | Windows Update、Defender、WinRE、Store | 消费级预装 Appx、无用 FoD（手写/OCR/语音/TTS/HelloFace/打印传真）、休眠、遥测、预留存储 |
| `core` | 完整 WinSxS、EdgeWebView、Store | 以上全部 + WinRE（同步设 BCD `recoveryenabled No`）、Edge 浏览器、Defender 服务、Windows Update、多国无用 IME、壁纸/帮助/迁移工具 |
| `ultra-core` | 核心桌面、Shell/设置、VirtIO/NVMe/存储/显示/USB/ACPI 驱动、全部 SxS 运行库与活动硬链 | 以上全部 + Store/照片/画图/相机/EdgeWebView + 物理机打印机/调制解调器/高通/独显驱动 + 硬链安全的 WinSxS 无引用冗余备份 |

所有模式都会在精简后对非启动关键目录执行 **WOF CompactOS LZX** 二次压缩（同时强制保持 `Windows\Boot`、`config`、`ntoskrnl.exe`、`winload.efi`、`viostor.sys` 等早期启动文件不压缩），并通过 **两段分区 + 碎片整理 + 缩容单遍清零 + 扩容 + VHDX Compact** 彻底清除已删文件残留的高熵“幽灵扇区”。

## 缓存策略（哪些该缓、哪些不该缓）

GitHub Actions 仓库缓存总配额为 **10 GiB**，7 天未访问自动淘汰：

| 资产 | 策略 | 体积 | 原因 |
| :--- | :--- | :--- | :--- |
| 独立 `qemu-img.exe` + 最小 DLL | **缓存**（`qemu-img-ucrt64-v1`） | ~20 MB | 仅从 MSYS2 `qemu-image-util` 提取，不装/不缓 600 MB 全套 QEMU 模拟器，恢复耗时 1–2 秒 |
| 提取后的 `w11\ARM64` VirtIO 驱动 | **缓存**（`virtio-w11-arm64-<上游版本>`） | ~10 MB | 只提取 ARM64 驱动，不缓存 837 MB 整张 ISO；通过探测 Fedora 重定向版本号自动失效刷新 |
| 完整多版本源 Windows ISO | **绝不缓存** | 8.2+ GB | 占满 82% 仓库配额、tar+zstd 保存耗时比直连微软 CDN 下载还慢、且常驻 C: 极易爆盘 |
| 抽离后的单版本 `source-single.wim` | **默认关闭，按需开启**（`cache_source_image=true`） | ~5 GB | 仅在需要 7 天内反复调试且防微软 24h 直链过期时开启；命中缓存后灌装完立即删本地副本释放 C: |
| 临时 VHDX / 构建成品 | **绝不缓存** | 3–15 GB | 每次产物不同，直接发布到 GitHub Release 或 Google Drive |

## GZVM 适配项

- 自动注入最新稳定版 `virtio-win` ARM64 驱动（`viostor`、`vioscsi`、`netkvm`、`viogpudo`、`vioinput`、`vioserial`、`viofs`、`balloon`、`viorng`、`viosock`、`pvpanic`、`viomem`）并校验关键驱动。
- 预建 `S:\EFI\Boot` 与 `S:\EFI\Microsoft\Boot`，避免 Server 2025 `bcdboot` `EFI_EX` 报 `0x3` 错误。
- 可选直接写入 `bcdedit /set {default} debug on`（配合 `edk2-aarch64-gzvm` 方案一动态 SGI 跳板）、`bootstatuspolicy IgnoreAllFailures`，并在移除 WinRE 时自动设置 `recoveryenabled No`。
- 自动检测系统语言并写入完整 ARM64 `Unattend.xml`（`specialize` + `oobeSystem` 区域/键盘 + 免 OOBE + `User` 空密码自动登录）。

## 触发构建

在 GitHub Actions 页面运行 **Build Slim Windows 11 ARM64 VM Disk (GZVM Ready)**，或使用 CLI：

```bash
gh workflow run build-tiny-win11-arm64-disk.yml \
  -R Alhkxsj/Windows-ARM-build \
  -f iso_url="<微软官方 ARM64 ISO 直链>" \
  -f strip_mode=ultra-core \
  -f output_format=qcow2
```
