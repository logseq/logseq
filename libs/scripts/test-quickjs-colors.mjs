import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { activate, logseq, PluginError, SEMANTIC_COLORS, ui } from '../src/LSPlugin.quickjs.ts'

test('SEMANTIC_COLORS matches Plugin_ui.semantic_colors exactly', () => {
  const contractPath = resolve(import.meta.dirname, '../../deps/ui/src/contracts/plugin_ui.ml')
  const source = readFileSync(contractPath, 'utf8')
  const match = source.match(/let semantic_colors\s*=\s*\[([^\]]+)\]/)
  assert.ok(match, 'Plugin_ui.semantic_colors definition must exist')
  const ocamlTokens = [...match[1].matchAll(/"([^"]+)"/g)].map(m => m[1])
  assert.deepEqual([...SEMANTIC_COLORS], ocamlTokens)
  assert.equal(new Set(SEMANTIC_COLORS).size, SEMANTIC_COLORS.length)
})

test('UI builders accept every canonical semantic color, transparent, and hex colors', () => {
  const validColors = [...SEMANTIC_COLORS, 'transparent', '#112233', '#112233aa', '#AABBCCDD']
  for (const color of validColors) {
    assert.equal(ui.text({ content: 'hello', color }).color, color)
    assert.equal(ui.column({ background: color, borderColor: color }, []).background, color)
    assert.equal(ui.row({ background: color, borderColor: color }, []).borderColor, color)
    assert.equal(ui.circle({ diameter: 16, fill: color, stroke: color }).fill, color)
    assert.equal(ui.canvas({ background: color }, []).background, color)
    assert.equal(
      ui.path({ key: 'p', x: 0, y: 0, commands: [{ type: 'move', x: 0, y: 0 }], stroke: color, strokeWidth: 2 }).stroke,
      color
    )
    assert.equal(ui.math({ tex: 'x^2', color }).color, color)
    assert.doesNotThrow(() => ui.richText([{ kind: 'text', text: 'hi', background: color }]))
  }
})

test('UI builders reject unknown, typoed, or malformed colors fail-fast', () => {
  const invalidColors = [
    'muted-fg',
    'text-primary',
    'surface-elevated',
    'accent-11',
    'accent-1',
    'red',
    'red;evil',
    'hsl(var(--background))',
    '#fff',
    '#12345',
    '#1234567',
    '#gggggg',
    '',
    123,
    null,
  ]
  const expectInvalid = fn =>
    assert.throws(fn, err => err instanceof PluginError && err.code === 'Invalid_request')

  for (const bad of invalidColors) {
    expectInvalid(() => ui.text({ content: 'x', color: bad }))
    expectInvalid(() => ui.column({ background: bad }, []))
    expectInvalid(() => ui.column({ borderColor: bad }, []))
    expectInvalid(() => ui.row({ background: bad }, []))
    expectInvalid(() => ui.row({ borderColor: bad }, []))
    expectInvalid(() => ui.circle({ diameter: 16, fill: bad }))
    expectInvalid(() => ui.circle({ diameter: 16, fill: 'accent', stroke: bad }))
    expectInvalid(() => ui.canvas({ background: bad }, []))
    expectInvalid(() =>
      ui.path({ key: 'p', x: 0, y: 0, commands: [{ type: 'move', x: 0, y: 0 }], stroke: bad, strokeWidth: 1 })
    )
    expectInvalid(() => ui.math({ tex: 'x', color: bad }))
    expectInvalid(() => ui.richText([{ kind: 'text', text: 'hi', background: bad }]))
    expectInvalid(() => ui.richText({ runs: [{ kind: 'text', text: 'hi', background: bad }] }))
  }
  expectInvalid(() => ui.circle({ diameter: 16, fill: undefined }))
  expectInvalid(() =>
    ui.path({ key: 'p', x: 0, y: 0, commands: [{ type: 'move', x: 0, y: 0 }], stroke: undefined, strokeWidth: 1 })
  )
})

test('reactive StateRef colors are validated when serialized for publication', async () => {
  const color = logseq.state('muted-fg')
  const bg = logseq.state('surface')
  assert.doesNotThrow(() => ui.text({ content: 'x', color }))
  assert.doesNotThrow(() => ui.column({ background: bg }, [ui.text({ content: 'ok', color: 'foreground' })]))

  const host = {
    getPluginInfo: async () => ({ id: 'color-test', runtime: 'quickjs', grantedCapabilities: ['editor_command'] }),
    registerSurface: async () => {},
    setUiTree: async () => {},
  }
  const errors = []
  void logseq.ready(async () => {
    try {
      await logseq.UI.pane({ key: 'bad-text', title: 'Bad' }, () => ui.text({ content: 'x', color }))
    } catch (error) {
      errors.push(error)
    }
    const valid = logseq.state('popover-foreground')
    await logseq.UI.pane({ key: 'good-text', title: 'Good' }, () =>
      ui.column({ background: 'popover', borderColor: 'border' }, [
        ui.text({ content: 'ok', color: valid }),
        ui.richText([{ kind: 'text', text: 'hl', background: bg }]),
      ])
    )
    try {
      await logseq.UI.setTree('good-text', { type: 'text', content: 'x', color: 'text-primary' })
    } catch (error) {
      errors.push(error)
    }
  })
  await activate(host)
  assert.equal(errors.length, 2)
  for (const error of errors) {
    assert.ok(error instanceof PluginError && error.code === 'Invalid_request')
  }
})

test('paint and interaction colors share the theme palette', () => {
  const layer = fill => ui.paintLayer({
    key: 'overlay', shapes: [{ type: 'circle', cx: 0, cy: 0, r: 5, fill }],
  })
  assert.doesNotThrow(() => layer('accent'))
  assert.throws(() => layer('unknown-token'))
  for (const key of ['hoverBackground', 'hoverBorderColor', 'pressedBackground']) {
    assert.doesNotThrow(() => ui.row({ [key]: 'primary' }, []))
    assert.throws(() => ui.column({ [key]: 'unknown-token' }, []))
  }
})
