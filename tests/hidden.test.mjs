import test from 'node:test'
import assert from 'node:assert/strict'
import {openHidden} from '../scripts/hidden.mjs'

const url = 'https://www.bilibili.com/video/BVdemo/?t=10'
function fixture() {
  const state = {url, visible:false, other:false, opened:0, closed:0, shots:0,
    box:{x:10,y:10,width:320,height:180,vw:640,vh:480}}
  // Exposes no focus, click, resize, mouse, key or visibility setters.
  const tab = {
    id: 'test',
    goto: async request => assert.equal(request, url),
    url: async () => state.url,
    playwright: {evaluate:async () => ({...state.box})},
    screenshot: async () => { state.shots++; state.onShot?.(); return Buffer.alloc(0) },
    close: async () => { state.closed++ }
  }
  const browser = {
    capabilities: {get: async key => {
      assert.equal(key, 'visibility')
      return {get: async () => state.visible}
    }},
    tabs: {new:async () => { state.opened++; return tab },
           list:async () => state.other ? [tab,{id:'other'}] : [tab]}
  }
  return {state, browser}
}

test('leave an already visible browser alone', async () => {
  const {state,browser} = fixture()
  state.visible = true
  await assert.rejects(openHidden(browser,url), /visible/)
  assert.equal(state.opened,0)
})
test('close only the temporary tab when redirected', async () => {
  const {state,browser} = fixture()
  state.url = 'https://example.com/login'
  await assert.rejects(openHidden(browser,url), /redirect/)
  assert.equal(state.closed,1)
})
test('stop on geometry, navigation or visibility changes, never grab focus', async () => {
  const {state,browser} = fixture()
  const session = await openHidden(browser,url)
  state.box.width += 2
  await assert.rejects(session.frame(), /changed/)
  state.box.width -= 2
  state.url = url + '&p=2'
  await assert.rejects(session.frame(), /changed/)
  state.url = url + '&vd_source=test'
  state.visible = true
  await assert.rejects(session.frame(), /visible/)
  state.visible = false
  state.other = true
  await assert.rejects(session.record({audioWindow:42}), /isolated/)
  await assert.rejects(session.record({fps:0}), /Invalid/)
  assert.equal(state.shots,0)
  state.onShot = () => {state.url = 'https://example.org/'}
  await assert.rejects(session.frame(),/changed/)
  assert.equal(state.shots,1)
  await session.close()
  await session.close()
  assert.equal(state.closed,1)
})
