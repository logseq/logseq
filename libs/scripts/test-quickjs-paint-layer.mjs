import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('ui.paintLayer validates shapes and serializes large reactive batched layers', async () => {
  const layer = ui.paintLayer({
    key: 'graph',
    x: 10,
    y: -5,
    shapes: [
      { type: 'circle', cx: 10, cy: 20, r: 8, fill: '#112233', stroke: 'accent', strokeWidth: 2 },
      { type: 'rect', x: 0, y: 0, width: 40, height: 24, radius: 6, fill: 'surface-raised' },
      { type: 'line', x1: 0, y1: 0, x2: 100, y2: 50, stroke: 'border', strokeWidth: 1.5 },
      {
        type: 'path',
        commands: [
          { type: 'move', x: 0, y: 0 },
          { type: 'line', x: 20, y: 10 },
          { type: 'cubic', x1: 25, y1: 15, x2: 30, y2: 5, x: 40, y: 0 },
          { type: 'close' },
        ],
        fill: '#223344',
        stroke: '#556677',
      },
    ],
  })
  assert.equal(layer.type, 'layer')
  assert.equal(layer.key, 'graph')
  assert.doesNotThrow(() => ui.paintLayer({ key: 'empty', shapes: [] }))

  assert.throws(() => ui.paintLayer({ key: '', shapes: [] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', x: NaN, shapes: [] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', shapes: [{ type: 'circle', cx: 0, cy: 0, r: 5 }] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', shapes: [{ type: 'circle', cx: 0, cy: 0, r: 0, fill: '#fff' }] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', shapes: [{ type: 'rect', x: 0, y: 0, width: 10, height: 10, radius: -1, fill: '#fff' }] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', shapes: [{ type: 'line', x1: 0, y1: 0, x2: 1, y2: 1 }] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', shapes: [{ type: 'path', commands: [{ type: 'line', x: 1, y: 1 }], stroke: '#fff' }] }))
  assert.throws(() => ui.paintLayer({ key: 'bad', shapes: [{ type: 'circle', cx: 0, cy: 0, r: 5, fill: '#fff', extra: 1 }] }))
  assert.throws(() => ui.paintLayer({
    key: 'overflow',
    shapes: Array.from({ length: 2049 }, (_, i) => ({ type: 'circle', cx: i, cy: 0, r: 2, fill: '#fff' })),
  }))

  const trees = []
  const reactiveShapes = logseq.state(
    Array.from({ length: 1000 }, (_, i) => ({
      type: 'circle',
      cx: i * 10,
      cy: i * 5,
      r: 4,
      fill: '#334455',
    }))
  )
  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'canvas-pane', title: 'Canvas' }, () =>
      ui.canvas([ui.paintLayer({ key: 'nodes', shapes: reactiveShapes })])
    )
    reactiveShapes.value = [
      { type: 'line', x1: 0, y1: 0, x2: 50, y2: 50, stroke: '#ff0088', strokeWidth: 2 },
    ]
  })
  await activate({
    getPluginInfo: async () => ({ id: 'paint-test', runtime: 'quickjs', grantedCapabilities: ['editor_command'] }),
    registerSurface: async () => {},
    setUiTree: async (key, tree) => {
      if (key === 'canvas-pane') trees.push(tree)
    },
  })
  assert.equal(trees.length, 2)
  assert.equal(trees[0].type, 'canvas')
  assert.equal(trees[0].children.length, 1)
  assert.equal(trees[0].children[0].type, 'layer')
  assert.equal(trees[0].children[0].shapes.length, 1000)
  assert.equal(trees[1].children[0].shapes.length, 1)
  assert.equal(trees[1].children[0].shapes[0].stroke, '#ff0088')
})
