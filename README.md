# Windows 11 ARM64 虚拟磁盘

在 GitHub Actions 打开 **Build Slim Windows 11 ARM64 VM Disk (GZVM Ready)**，点 **Run workflow**，填入微软 ARM64 ISO 直链。默认选择专业版，生成 32 GiB 的 qcow2，包含 ARM64 VirtIO 驱动。到 Releases 下载，分卷文件先解压，再用 ALS 或 QEMU 挂载。

默认跳过首次设置，以空密码管理员 `User` 自动登录。需要自己创建账户时，取消勾选 `skip_oobe`。

`strip_mode` 控制预装应用和后台策略。`standard` 去掉游戏、推广应用等，`core` 额外去掉便笺、时钟和录音机，`ultra-core`（默认）再去掉相机、照片、画图和截图工具，关闭搜索亮点，推迟 OneDrive 自启，限制商店应用后台运行，可能影响通知和同步。所有模式保留 Windows Update、Defender、商店和 WinRE。

默认模式通过 DISM 移除可选的手写、OCR、语音、数学识别、人脸识别、旧媒体播放器、传真、打印管理控制台、步骤记录器和扩展壁纸。需要这些功能可选 core。分页文件从 512 MiB 起步，可增长至 2 GiB。

只提供一个浏览器。保留系统 Edge，缺少时使用官方 ARM64 Firefox。默认模式关闭 Edge 预启动、后台驻留和新标签页资讯，空闲标签页 5 分钟后可休眠。LZX 仅压缩筛选过的浏览器文件，逐个核对 SHA-256。

构建检查组件存储、待处理事务、MOF 安装程序、UEFI 引导和磁盘结构。首次安装和更新会增加磁盘占用，请预留空间。若反复撤销更新，检查 C:\Windows\Logs\CBS\CBS.log 和 C:\Windows\Panther\setupact.log。
