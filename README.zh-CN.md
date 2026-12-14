# Web Video Watch

[English](README.md) · [Agent 使用说明](SKILL.md) · [MIT 许可证](LICENSE)

想知道视频里橘子变成黑白蒙版时，旁白说了什么？Agent 可以在浏览器里播放那几秒，把画面和声音一起交给视频模型。

Web Video Watch 是一个 macOS 命令行工具，也可以作为 Codex 技能使用。它通过 ScreenCaptureKit 采集指定窗口的局部画面，用硬件编码成 HEVC + AAC 的 MP4，每完成一段就输出一行 JSON。Agent 负责操作播放器、确定区域、调用视频模型，可以边录边分析。

## 安装

需要 macOS 14 或更高版本、HEVC 硬件编码、Xcode 命令行工具、Python 3.9+ 和用于检查声音的 FFmpeg。实测环境为 Apple 芯片、macOS 27.2，较早系统尚未实测。

```sh
# 只安装缺少的依赖
xcode-select --install
brew install ffmpeg

git clone https://github.com/Asterracy/web-video-watch.git ~/.codex/skills/web-video-watch
cd ~/.codex/skills/web-video-watch
./scripts/watch windows
```

首次运行会在本地编译 Swift。请在“系统设置 → 隐私与安全性”中允许宿主应用录制屏幕与系统音频，必要时重启宿主。只用命令行可以克隆到其他位置。让 Agent 自行观看还需要浏览器操作能力和能读取 HEVC MP4 的视频工具。

## 录一小段

播放自己有权录制的视频，先从 windows 输出中确认窗口。下例假定窗口 ID 为 123，尺寸为 1512 × 949。请按实际情况替换。裁切区域从窗口左上角起算，依次填写横坐标、纵坐标、宽、高，单位为逻辑点。浏览器工具栏和缩放会影响换算，建议先录两秒在本地核对。

```sh
./scripts/watch record --window 123 --size 1512x949 --crop 0,50,1512,848 --seconds 30
```

| 模式 | 长边上限 | 帧率上限 | 适用场景 |
| --- | ---: | ---: | --- |
| auto（默认） | 960 | 15 fps | 根据运动调整，变化少时约 4 fps |
| talk | 768 | 5 fps | 讲座、课件 |
| detail | 1536 | 30 fps | 快速动作、小字 |

用 `--mode talk` 或 `--mode detail` 切换。静止窗口的帧率可能更低。音频为 24 kHz 单声道，`--mute` 只录画面。每次可录 1–600 秒，默认 15 秒一段，`--segment` 可设 2–60 秒。

逐行读取输出。正常顺序为 session、started、若干 ready、done。检查退出码，采集失败时已经输出的文件也可能被清理。

- 每条 ready 中的 path 指向已完成的文件。按 start 排序，单位为从录制开始算起的秒数。回推原视频时间要考虑播放起点、卡顿和倍速。
- audio 会报告 signal、silent、missing、unverified 或 off。signal 仅表示有声音信号。dropped 记录编码器来不及接收的样本数。
- 分析完把 path 赋给 CLIP，执行 `./scripts/watch ack "$CLIP"` 即可删除该片段。

## 隐私和边界

仅录制有许可的内容，遇到播放保护就停止。录制时保持目标标签页可见。窗口尺寸变化会中断采集，同一窗口内切换标签可能录入无关内容。同一应用的其他标签页也可能混入声音。工具不请求麦克风。

录制在本地完成，后续视频模型可能上传片段，交给模型前请检查内容和数据处理方式。缓存位于 `~/Library/Caches/web-video-watch`。从启动算起，录制时长加 30 秒宽限和 `--ttl` 保留期（默认 1800 秒）后，辅助进程清理会话。若进程中断，下次调用会清扫超过 71 分钟的遗留会话。本地清理仅影响本机副本。

## 测试

用自己的宣传片在 B 站实测，auto 模式录制 20 秒，设为每 6 秒分段，得到 4 个文件，共约 1.33 MB。四段均可解码并检测到声音。视频模型从第一段识别出了蒙版变化和对应旁白。实际大小和延迟随内容、硬件而变。

运行 `python3 -m unittest discover -s tests -v` 可在无需录屏权限的情况下测试命令行。实测录制时，可分别在播放器有声和静音状态下录一小段，核对画面和 audio，再用 ack 清理。
