// Runs inside the agent's Node session with a browser handle. No desktop input.
import { spawn, execFileSync } from 'node:child_process'
import { once } from 'node:events'
import { createInterface } from 'node:readline'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'

const watch = fileURLToPath(new URL('./watch', import.meta.url))
const origin = url => new URL(url).origin
const identity = url => {
  const u = new URL(url)
  if (u.hostname === 'www.bilibili.com') u.searchParams.delete('vd_source')
  return u.href
}

async function player(tab, selector) {
  return tab.playwright.evaluate(sel => {
    const boxes = [...document.querySelectorAll(sel)].map(el => {
      const r = el.getBoundingClientRect()
      const x = Math.ceil(r.left), y = Math.ceil(r.top)
      const width = Math.floor((r.right - x) / 2) * 2
      const height = Math.floor((r.bottom - y) / 2) * 2
      if (x < 0 || y < 0 || r.right > innerWidth || r.bottom > innerHeight ||
          width < 160 || height < 90 || width > 4096 || height > 4096) return null
      return {x, y, width, height, vw:innerWidth, vh:innerHeight}
    }).filter(Boolean)
    return boxes.length === 1 ? boxes[0] : null
  }, selector)
}

// Keep ownership of the disposable tab. Never navigate, close or activate a user's tab.
export async function openHidden(browser, url, {selector = 'video', timeout = 8000} = {}) {
  if (!/^https?:$/.test(new URL(url).protocol)) throw Error('Expected a web URL')
  const visibility = await browser.capabilities.get('visibility')
  async function hidden() {
    if (await visibility.get() !== false) throw Error('Browser visible; leaving it untouched')
  }
  await hidden()
  const tab = await browser.tabs.new()
  let closed = false
  async function close() {
    if (!closed) { await tab.close(); closed = true }
  }
  try {
    await tab.goto(url)
    const target = identity(await tab.url())
    if (origin(target) !== origin(url)) throw Error('Unexpected redirect; check access')
    if (new URL(target).hostname === 'www.bilibili.com' &&
        new URL(target).pathname.replace(/\/$/, '') !== new URL(url).pathname.replace(/\/$/, ''))
      throw Error('Unexpected video redirect')
    const deadline = Date.now() + timeout
    let box, lastBox, since
    do {
      const rect = await player(tab, selector)
      if (!rect || !lastBox || Object.keys(rect).some(k => rect[k] !== lastBox[k])) {
        lastBox = rect
        since = Date.now()
      } else if (Date.now() - since >= 500) {
        box = rect
        break
      }
      await delay(125)
    } while (Date.now() < deadline)
    if (!box) throw Error('Expected one fully visible player in the viewport')
    const region = [box.vw,box.vh,box.x,box.y,box.width,box.height].join(',')
    const check = async (audio = false) => {
      await hidden()
      const current = await tab.url()
      const rect = await player(tab, selector)
      const tabs = audio ? await browser.tabs.list() : null
      if (closed || identity(current) !== target ||
          !rect || Object.keys(box).some(k => rect[k] !== box[k]))
        throw Error('Player or page changed; stopped')
      if (audio && (tabs.length !== 1 || tabs[0].id !== tab.id))
        throw Error('App audio requires an isolated browser tab')
    }
    async function snapshot(audio = false) {
      await check(audio)
      const begin = Date.now()
      const bytes = await tab.screenshot({})
      const end = Date.now()
      await check(audio)
      return {bytes, stamp: Math.round((begin + end) / 2), captureMs: end - begin}
    }
    async function frame() {
      const result = await snapshot()
      result.bytes = execFileSync(watch, ['preview','--region',region], {
        input: result.bytes, maxBuffer: 16*1024*1024, timeout: 30000
      })
      return result
    }
    async function record(options = {}) {
      await check(!!options.audioWindow)
      return encode(snapshot, region, options)
    }
    return {tab, box: {...box}, frame, record, close}
  } catch (e) {
    await close()
    throw e
  }
}

async function encode(frame, region, {
  seconds = 5, fps = 5, first = 2, segment = 15, audioWindow = 0,
  mode = 'auto', onEvent = () => {}, signal
}) {
  for (const [value, low, high] of [[seconds,1,600],[fps,1,15],[first,1,60],
                                   [segment,2,60],[audioWindow,0,4294967295]]) {
    if (!Number.isInteger(value) || value < low || value > high) throw Error('Invalid capture options')
  }
  if (!['auto','talk','detail'].includes(mode)) throw Error('Unknown mode')
  signal?.throwIfAborted()
  const args = ['pipe','--region',region,'--seconds',seconds,
    '--segment',segment,'--first',first,'--mode',mode,'--audio-window',audioWindow]
  const proc = spawn(watch, args.map(String), {stdio:['pipe','pipe','inherit']})
  const exited = once(proc, 'close').then(([code]) => code, () => -1)
  const lines = createInterface({input:proc.stdout})
  const clips = []
  let failed, done = false, sending
  proc.stdin.on('error', e => { failed ??= e })
  async function send() {
    let start, count = 0
    while (!failed) {
      signal?.throwIfAborted()
      if (start && Date.now() - start >= seconds * 1000) break
      const {bytes, stamp} = await frame(!!audioWindow)
      signal?.throwIfAborted()
      if (failed) return
      start ??= stamp
      if (stamp >= start + seconds * 1000) break
      const line = stamp + ' ' + Buffer.from(bytes).toString('base64') + '\n'
      await new Promise((resolve, reject) => {
        proc.stdin.write(line, e => e ? reject(e) : resolve())
      })
      // Skip missed slots rather than queueing more browser requests.
      count = Math.max(count + 1, Math.ceil((Date.now() - start) * fps / 1000))
      await delay(Math.max(0, start + count * 1000 / fps - Date.now()), undefined, {signal})
    }
    signal?.throwIfAborted()
    if (!failed) proc.stdin.end('end\n')
  }
  try {
    for await (const line of lines) {
      const row = JSON.parse(line)
      if (row.event === 'error') throw failed ?? Error(row.message)
      if (row.event === 'listening') {
        sending = send().catch(e => { failed = e; proc.stdin.destroy() })
      }
      if (row.event === 'ready') clips.push(row)
      if (row.event === 'done') done = true
      await onEvent(row)
    }
    if (!done) failed ??= Error('Encoder stopped before completion')
    await sending
    if (failed) throw failed
    if (await exited !== 0 || !done) throw Error('Capture interrupted')
    return clips.sort((a,b) => a.start - b.start)
  } finally {
    if (!done) {
      failed ??= Error('Stopped')
      proc.stdin.destroy()
      proc.kill()
    }
    await exited
  }
}
