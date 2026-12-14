---
name: web-video-watch
description: Agent 按需观看 B 站等非本地视频。在 macOS 内置浏览器的隐藏临时标签里预览播放器、按需采集短片和声音，不抢前台。本地文件或附件优先用视频理解工具，仅查标题或简介无需采集。
---

# 后台观看网页视频

默认保持用户的窗口、标签、鼠标、键盘和音量原样。不要显示、激活、最大化或全屏浏览器。不要把用户切走理解成“需要重新拉回”。禁止用系统输入模拟操作。仅看获准访问和采集的内容，受保护黑屏或访问受限时停止。

## 默认路径

通过浏览器插件连接隐藏的内置浏览器（iab），读取用户链接，在自己的临时标签操作。保留 BV 号、分集 p 和起点 t，去掉不必要的跟踪参数。只用标签内的浏览器接口。切勿操作用户正在观看的原标签。已有可见浏览器时不要改它的可见性，等待独立的隐藏会话或说明限制。

在 Node 会话里使用本技能目录下的 scripts/hidden.mjs。下面假设 browser 是内置浏览器，url 是目标网址，安装在默认路径。

```js
var root = nodeRepl.homeDir + '/.codex/skills/web-video-watch'
var {openHidden} = await import(root + '/scripts/hidden.mjs')
var view = await openHidden(browser, url)
try {
  nodeRepl.write((await view.tab.playwright.domSnapshot()).match(/\d+:\d+ \/ \d+:\d+/)?.[0])
  await nodeRepl.emitImage((await view.frame()).bytes)
} finally {
  await view.close()
}
```

- 构图、风格等先取一帧，看清画面后按需补帧。核对标题和实际播放进度，首屏加载可能短暂空白。不要凭一帧判断动作或声音。看转场等需要连续画面的任务时，在上面 try 内调用 `nodeRepl.write(await view.record({seconds:5, fps:5}))`。较长录制可用 onEvent 回调消费 ready。为 Node 调用留足超时。最后关闭自己的临时标签。
- 工具检查视口中唯一完整的 video 元素。使用自定义播放器时先核查页面 DOM，再传入有依据的 CSS 选择器 `openHidden(browser, url, {selector})`。页面变化、窗口被显示、区域不明确时停止。不要转为前台重试。临时标签视口只在内存中裁切，只将播放器区域存入短片。
- 默认不采音。播放器本身仍可能出声，避免开启外放。需要声音时先找可用字幕。只有确定同应用无无关音源、允许有声播放且只有该临时标签时，才用 `scripts/watch windows` 核实 ChatGPT 窗口 ID，传入 `audioWindow: ID`。应用音频不保证逐标签隔离，不调整系统音量。检查 audio 是否为 signal，其他状态都不能声称听到了。
- 默认首段 2 秒，后续每 15 秒一段。按 start 排序，结合起点、倍速和卡顿核对时间。仅将检查过且适合上传的 ready 短片交给视频理解工具。每段分析完执行 `scripts/watch ack "$CLIP"`，使用 ready.path 的绝对路径。默认从启动算起，加录制时长、30 秒和 1800 秒后兜底清理。

## 已指定的普通窗口

仅当任务明确要采集某个已有窗口且能核实区域时，使用 `scripts/watch windows` 和 `scripts/watch record --window "$ID" --size "$SIZE" --crop "$RECT" --seconds 5 --mute`。SIZE 为宽x高，RECT 为窗口左上角起算的 x,y,宽,高（逻辑点）。无需置顶。不要在用户会切换标签的窗口录制，目标可能混入其他内容。隐藏或最小化、窗口变化、黑屏、停帧时停下，不抢回焦点。
