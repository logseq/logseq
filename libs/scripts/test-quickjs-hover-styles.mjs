import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('column and row declarative hover/pressed/cursor props validate and serialize', async () => {
  for (const builder of [ui.column, ui.row]) {
    const node = builder({
      hoverBackground: 'surface-hover',
      hoverBorderColor: '#112233aa',
      hoverOpacity: 0.85,
      pressedBackground: '#223344',
      pressedOpacity: 0,
      cursor: 'pointer',
    }, [ui.text('card')])
    assert.equal(node.hoverBackground, 'surface-hover')
    assert.equal(node.hoverBorderColor, '#112233aa')
    assert.equal(node.hoverOpacity, 0.85)
    assert.equal(node.pressedBackground, '#223344')
    assert.equal(node.pressedOpacity, 0)
    assert.equal(node.cursor, 'pointer')
    for (const cursor of ['default', 'pointer', 'text']) {
      assert.doesNotThrow(() => builder({ cursor }, []))
    }
    assert.doesNotThrow(() => builder({ hoverOpacity: 1, pressedOpacity: 1 }, []))
    for (const key of ['hoverBackground', 'hoverBorderColor', 'pressedBackground']) {
      for (const bad of ['', '#fff', 'red;evil', 'UPPER', 123, null]) {
        assert.throws(() => builder({ [key]: bad }, []), TypeError)
      }
    }
    for (const key of ['hoverOpacity', 'pressedOpacity']) {
      for (const bad of [-0.01, 1.01, NaN, Infinity, '0.5', null]) {
        assert.throws(() => builder({ [key]: bad }, []), TypeError)
      }
    }
    for (const bad of ['', 'pencil', 'grab', 'auto', 1, null]) {
      assert.throws(() => builder({ cursor: bad }, []), TypeError)
    }
    assert.throws(() => builder({ hoverShadow: '0 1px 2px black' }, []))
    assert.throws(() => builder({ pressedBorderColor: '#112233' }, []))
  }

  // Reactive StateRef props unwrap cleanly at serialization time
  const hoverBg = logseq.state('surface-hover')
  const cursor = logseq.state('pointer')
  const hoverOpacity = logseq.state(0.9)
  const published = []
  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'hover-pane', title: 'Hover' }, () =>
      ui.column({
        hoverBackground: hoverBg,
        hoverOpacity,
        cursor,
      }, [
        ui.row({
          pressedBackground: '#112233',
          pressedOpacity: 0.7,
          hoverBorderColor: 'accent-11',
          cursor: 'text',
        }, [ui.text('item')]),
      ])
    )
    hoverBg.value = '#334455'
    cursor.value = 'default'
    hoverOpacity.value = 0.75
  })
  await activate({
    getPluginInfo: async () => ({ id: 'hover-test', runtime: 'quickjs', grantedCapabilities: ['editor_command'] }),
    registerSurface: async () => {},
    setUiTree: async (key, tree) => {
      if (key === 'hover-pane') published.push(tree)
    },
  })
  assert.equal(published.length, 2)
  assert.equal(published[0].hoverBackground, 'surface-hover')
  assert.equal(published[0].hoverOpacity, 0.9)
  assert.equal(published[0].cursor, 'pointer')
  assert.equal(published[0].children[0].pressedBackground, '#112233')
  assert.equal(published[0].children[0].pressedOpacity, 0.7)
  assert.equal(published[0].children[0].hoverBorderColor, 'accent-11')
  assert.equal(published[0].children[0].cursor, 'text')
  assert.equal(published[1].hoverBackground, '#334455')
  assert.equal(published[1].hoverOpacity, 0.75)
  assert.equal(published[1].cursor, 'default')
})
