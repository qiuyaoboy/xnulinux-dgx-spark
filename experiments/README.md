# 实验记录目录

用于存放 xnulinux 的构建、启动与调试复现记录。建议每次实验一个文件，例如 `2026-12-28-krunkit-ubuntu.md`，包含：

- 宿主机信息：硬件型号、Linux 发行版与内核版本、页大小、内存、PAC 状态
- 上游快照版本与使用的脚本/参数
- 完整命令与关键输出（失败时保留报错原文）
- 结论与下一步

当前归档：`freecad-glr/` —— FreeCAD 1.1.4 GLR 白屏修复的 PoC 源码（`gldrawable24.m`、对照版 `gldrawable21.m`）、运行日志与验证截图；完整分析见 `docs/FreeCAD_GLR_修复说明.md`。

注意：不要提交苹果系统盘镜像、kernelcache、kexts、信任缓存、SSH 密钥或其他凭据。
