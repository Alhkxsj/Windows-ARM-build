# Windows 11 ARM64 虚拟磁盘

在 GitHub Actions 打开 **Build Slim Windows 11 ARM64 VM Disk (GZVM Ready)**，点 **Run workflow**，填入微软 ARM64 ISO 直链。默认选择专业版，生成 32 GiB 的 qcow2，包含 ARM64 VirtIO 驱动。到 Releases 下载，分卷文件先解压，再用 ALS 或 QEMU 挂载。

默认跳过首次设置，以空密码管理员 `User` 自动登录。需要自己创建账户时，取消勾选 `skip_oobe`。

`strip_mode` 控制预装应用和后台策略。`standard` 去掉游戏、推广应用等，`core` 额外去掉便笺、时钟和录音机，`ultra-core`（默认）再去掉相机、照片、画图和截图工具，关闭搜索亮点，推迟 OneDrive 自启，限制商店应用后台运行，可能影响通知和同步。所有模式保留 Windows Update、Defender、商店和 WinRE。

优先保留 Edge，缺少时解包官方 ARM64 Firefox，提供开始菜单快捷方式，不强制设置默认浏览器。首次登录后可以重新固定应用。

如果首次启动反复提示“正在撤销更改”，请保留 `C:\Windows\Logs\CBS\CBS.log` 和 `C:\Windows\Panther\setupact.log`，核对失败的包名和错误码。
