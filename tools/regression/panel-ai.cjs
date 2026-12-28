'use strict'
// Exercise native menu builders and their production selection handlers offline.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const source = readFileSync(join(__dirname, '../../entry/src/main/ets/components/AiConfigDialog.ets'), 'utf8')
  .replaceAll('\r', '')
const constants = source.slice(source.indexOf('const AI_TASK_KINDS'), source.indexOf('interface AiActivityRow'))
const methods = ['SettingChoice', 'PresetChoice', 'FormatChoice', 'RouteChoices', 'SummaryChoice',
  'applyPreset', 'patchSelected', 'setTaskRoute', 'saveTaskRoutes'].map(name => {
  const start = source.indexOf('  private ' + name + '(')
  assert.ok(start >= 0, name)
  return source.slice(start, source.indexOf('\n  }', start) + 4)
})
const make = Function('Select', 'PreferencesUtil', stripTypeScriptTypes(
  constants + '\nclass Panel {\n' + methods.join('\n') + '\n}\n') + 'return Panel')

function mount() {
  const writes = [], menus = {}
  const Select = items => {
    const data = { items: items.map(item => item.value) }
    const native = new Proxy({}, {
      get: (_, prop) => value => {
        data[prop] = value
        if (prop === 'accessibilityText') menus[value] = data
        return native
      }
    })
    return native
  }
  const Panel = make(Select, new Proxy({}, { get: (_, key) => value => writes.push([key, value]) }))
  const panel = Object.assign(new Panel(), {
    endpoints: [{ id: 'a', url: 'https://local.invalid', format: 'gemini' }, { id: 'b', url: '', format: 'local' }],
    selectedId: 'a', disposed: false, ui: { control: 44, secondary: 15 }, routeStrategy: 'roundRobin',
    maxSwitchIndex: 2, summaryMode: 'multiConcat', taskRouteIds: { summary: 'b' },
    FieldLabel() {}, resetProbe() {}, toast() {}, persistEndpoints() { writes.push(['endpoints']) }
  })
  panel.PresetChoice(panel.endpoints[0])
  panel.FormatChoice(panel.endpoints[0])
  panel.RouteChoices()
  panel.SummaryChoice()
  return { menus, panel, writes }
}

test('AI settings expose explicit focusable lists and do not change any value on display or cancellation', () => {
  const { menus, writes } = mount()
  assert.deepEqual(Object.keys(menus), ['常用服务商', '接口格式', '路由策略', '失败最大切换次数', '总结模式'])
  assert.equal(menus['常用服务商'].selected, -1)
  assert.equal(menus['常用服务商'].value, '选择服务商')
  assert.equal(menus['接口格式'].value, 'Gemini')
  assert.equal(menus['失败最大切换次数'].value, '3')
  assert.equal(menus['总结模式'].value, '多轮拼接')
  for (const menu of Object.values(menus)) {
    assert.equal(menu.focusable, true)
    assert.equal(menu.width, '100%')
    assert.equal(menu.constraintSize.minHeight, 44)
    for (const i of [-1, 0.5, NaN, menu.items.length]) menu.onSelect(i)
  }
  assert.deepEqual(writes, [])
  for (const name of ['PresetChoice', 'FormatChoice', 'RouteChoices', 'SummaryChoice']) {
    assert.ok(source.includes('this.' + name + '('))
  }
})

test('provider presets still fill their matching URL and format and all five formats remain available', () => {
  const { menus, panel } = mount()
  const ep = panel.endpoints[0]
  assert.deepEqual(menus['常用服务商'].items, ['智谱 GLM', 'DeepSeek', 'OpenRouter', 'Ollama 本地'])
  const addresses = ['https://open.bigmodel.cn/api/paas/v4', 'https://api.deepseek.com',
    'https://openrouter.ai/api/v1', 'http://127.0.0.1:11434']
  addresses.forEach((url, i) => {
    menus['常用服务商'].onSelect(i)
    assert.equal(ep.url, url)
    assert.equal(ep.format, i === 3 ? 'ollama' : 'openai')
    panel.PresetChoice(ep)
    assert.equal(menus['常用服务商'].selected, i)
  })
  assert.deepEqual(menus['接口格式'].items, ['OpenAI 兼容', 'Gemini', 'Anthropic', 'Ollama', '端侧模型'])
  for (const [i, key] of ['openai', 'gemini', 'anthropic', 'ollama', 'local'].entries()) {
    menus['接口格式'].onSelect(i)
    assert.equal(ep.format, key)
    assert.equal(ep.url, addresses[3])
  }
})

test('route, failover count and summary choices persist exactly their displayed selection', () => {
  const { menus, writes } = mount()
  for (const [label, setter, values] of [
    ['路由策略', 'setAiRouteStrategy', ['roundRobin', 'failover']],
    ['失败最大切换次数', 'setAiMaxSwitch', [1, 2, 3, 4, 5]],
    ['总结模式', 'setAiSummaryMode', ['single', 'multiConcat', 'multiSum']]
  ]) {
    assert.equal(menus[label].items.length, values.length)
    values.forEach((value, i) => {
      menus[label].onSelect(i)
      assert.deepEqual(writes.pop(), [setter, value])
    })
  }
  assert.deepEqual(writes, [])
})

test('detached AI pages, changed endpoints and invalid task indices cannot overwrite preferences', () => {
  const { panel, menus, writes } = mount()
  panel.selectedId = 'b'
  menus['常用服务商'].onSelect(0)
  menus['接口格式'].onSelect(1)
  for (const index of [-1, NaN, 1.5, 3]) panel.setTaskRoute('summary', index)
  assert.deepEqual(writes, [])
  assert.equal(panel.taskRouteIds.summary, 'b')
  panel.setTaskRoute('summary', 1)
  assert.equal(panel.taskRouteIds.summary, 'a')
  panel.setTaskRoute('summary', 0)
  assert.equal(panel.taskRouteIds.summary, '')
  assert.equal(writes.length, 2)
  panel.disposed = true
  for (const menu of Object.values(menus)) menu.onSelect(0)
  panel.setTaskRoute('summary', 2)
  assert.equal(writes.length, 2)
})
