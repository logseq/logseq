import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('ui builders accept and validate optional key props', () => {
  const keyState = logseq.state('reactive-key')
  const noop = () => {}

  assert.equal(ui.column({ key: 'col-1' }, []).key, 'col-1')
  assert.equal(ui.row({ key: 'row-1' }, []).key, 'row-1')
  assert.equal(ui.grid({ key: 'grid-1', columns: 3 }, []).key, 'grid-1')
  assert.equal(ui.text({ key: 'txt-1', content: 'hi' }).key, 'txt-1')
  assert.equal(ui.button({ key: 'btn-1', label: 'Go', onPress: noop }).key, 'btn-1')
  assert.equal(ui.input({ key: 'inp-1', onChange: noop }).key, 'inp-1')
  assert.equal(ui.searchField({ key: 'sf-1', onChange: noop }).key, 'sf-1')
  assert.equal(ui.checkbox({ key: 'chk-1', label: 'Ok', onToggle: noop }).key, 'chk-1')
  assert.equal(ui.link({ key: 'lnk-1', label: 'Site', url: 'https://example.com' }).key, 'lnk-1')
  assert.equal(ui.circle({ key: 'cir-1', diameter: 12, fill: '#112233' }).key, 'cir-1')
  assert.equal(ui.slider({ key: 'sld-1', value: 0.5, label: 'Size', onChange: noop }).key, 'sld-1')
  assert.equal(ui.overlay({ key: 'ov-1' }, [ui.text('base')]).key, 'ov-1')
  assert.equal(ui.align({ key: 'al-1', alignment: 'center', child: ui.text('x') }).key, 'al-1')
  assert.equal(ui.hoverable({ key: 'hov-1', child: ui.text('x'), onHover: noop }).key, 'hov-1')
  assert.equal(ui.viewport(ui.text('x'), { key: 'vp-1', anchor: 'end', resetToken: 0 }).key, 'vp-1')
  assert.equal(ui.scroll(ui.text('x'), { key: 'scr-1', orientation: 'horizontal' }).key, 'scr-1')
  assert.equal(ui.scroll(ui.text('x'), { key: 'scr-2' }).key, 'scr-2')
  assert.equal(ui.divider({ key: 'div-1' }).key, 'div-1')
  assert.equal(ui.spacer(8, { key: 'sp-1' }).key, 'sp-1')
  assert.equal(ui.progress(0.5, { key: 'pr-1' }).key, 'pr-1')
  assert.equal(ui.canvas({ key: 'cv-1' }, []).key, 'cv-1')
  assert.equal(ui.image({ key: 'img-1', url: 'https://example.com/a.png' }).key, 'img-1')
  assert.equal(ui.media({ key: 'med-1', kind: 'audio', url: 'https://example.com/a.mp3' }).key, 'med-1')
  assert.equal(ui.math({ key: 'm-1', tex: 'x^2' }).key, 'm-1')
  assert.equal(ui.richText({ key: 'rt-1', runs: [{ kind: 'text', text: 'hi' }] }).key, 'rt-1')
  assert.equal(ui.block({ key: 'blk-1', uuid: '00000000-0000-0000-0000-000000000001' }).key, 'blk-1')
  assert.equal(ui.actionCard({ key: 'ac-1', title: 'Card' }).key, 'ac-1')
  assert.equal(ui.shortcutDock({ key: 'sd-1', items: [], onSelect: noop }).key, 'sd-1')
  assert.equal(ui.tabList({ key: 'tl-1', items: [], onSelect: noop }).key, 'tl-1')
  assert.equal(ui.sidebar({ key: 'sb-1', content: ui.text('body') }).key, 'sb-1')
  assert.equal(ui.column({ key: keyState }, []).key, keyState)

  for (const badKey of ['', 'bad\nkey', 'bad\x7fkey', 'a'.repeat(129), 42, null]) {
    assert.throws(() => ui.column({ key: badKey }, []), /Invalid_request/)
    assert.throws(() => ui.text({ key: badKey, content: 'x' }), /Invalid_request/)
    assert.throws(() => ui.divider({ key: badKey }), /Invalid_request/)
    assert.throws(() => ui.scroll(ui.text('x'), { key: badKey }), /Invalid_request/)
  }
})

test('keyed children keep stable handler slots across insertions and reorders', async () => {
  const trees = new Map()
  const descriptors = new Map()
  const surfaceHandlers = []
  let allocations = 0
  let releases = 0
  const calls = []
  const errors = []

  const host = {
    getPluginInfo: async () => ({
      id: 'keyed-test',
      runtime: 'quickjs',
      grantedCapabilities: ['editor_command'],
      workspace: { version: 1, granted: true, operations: ['UI.surfaceActions'] },
    }),
    allocateCallback: async fn => {
      const slot = ++allocations
      surfaceHandlers.push(event => fn(host, event))
      return { slot }
    },
    releaseCallbacks: async slots => {
      releases += slots.length
    },
    registerSurface: async descriptor => descriptors.set(descriptor.key, descriptor),
    setUiTree: async (key, tree) => trees.set(key, tree),
  }

  const cards = logseq.state(['alpha', 'beta'])
  const version = logseq.state(1)
  const reactiveKey = logseq.state('card-alpha')

  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'board', title: 'Board' }, () =>
      ui.column([
        ui.input({
          value: 'unkeyed-0',
          onChange: ({ value }) => calls.push(['unkeyed-0', version.value, value]),
        }),
        ...cards.value.map(id => {
          const v = version.value
          return ui.column({ key: id === 'alpha' ? reactiveKey : id }, [
            ui.input({
              value: id,
              onChange: ({ value }) => calls.push([id, v, value]),
            }),
            ui.checkbox({
              label: id,
              checked: false,
              onToggle: () => calls.push(['toggle:' + id, v]),
            }),
          ])
        }),
        ui.input({
          key: '0',
          value: 'key-zero',
          onChange: ({ value }) => calls.push(['key-0', version.value, value]),
        }),
        ui.button({
          label: 'Reorder',
          actionKey: 'reorder',
          onPress: () => {
            version.value = 2
            cards.value = ['gamma', 'beta', 'alpha']
          },
        }),
        ui.button({
          label: 'VerifyValidation',
          actionKey: 'verify-validation',
          onPress: async () => {
            try {
              await logseq.UI.setTree(
                'board',
                ui.column([
                  ui.text({ key: 'dup', content: 'one' }),
                  ui.text({ key: 'dup', content: 'two' }),
                ])
              )
              errors.push('duplicate-accepted')
            } catch (error) {
              errors.push(String(error.message ?? error))
            }
            const cycle = logseq.state(null)
            cycle.value = cycle
            await assert.rejects(logseq.UI.setTree('board', ui.column([ui.text({ key: cycle, content: 'x' })])), /Invalid_request/)
            await assert.rejects(logseq.UI.setTree('board', ui.column([cycle])), /Invalid_request/)
            const badReactive = logseq.state('')
            try {
              await logseq.UI.setTree('board', ui.column([ui.text({ key: badReactive, content: 'x' })]))
              errors.push('empty-reactive-accepted')
            } catch (error) {
              errors.push(String(error.message ?? error))
            }
            await logseq.UI.setTree(
              'board',
              ui.row([
                ui.column({ key: 'left' }, [ui.text({ key: 'card', content: 'a' })]),
                ui.column({ key: 'right' }, [ui.text({ key: 'card', content: 'b' })]),
              ])
            )
            errors.push('separate-containers-ok')
          },
        }),
      ])
    )
  })

  await activate(host)

  const send = surfaceHandlers[descriptors.get('board').actionSlot - 1]
  const initialChildren = trees.get('board').children
  assert.equal(initialChildren[1].key, 'card-alpha')
  assert.equal(initialChildren[2].key, 'beta')
  assert.equal(initialChildren[3].key, '0')

  const unkeyedZeroSlot = initialChildren[0].onChange.slot
  const alphaInputSlot = initialChildren[1].children[0].onChange.slot
  const alphaToggleSlot = initialChildren[1].children[1].onToggle.slot
  const betaInputSlot = initialChildren[2].children[0].onChange.slot
  const keyedZeroSlot = initialChildren[3].onChange.slot
  const reorderSlot = initialChildren[4].onPress.slot
  const verifySlot = initialChildren[5].onPress.slot

  // Key "0" must never alias unkeyed array index 0.
  assert.notEqual(unkeyedZeroSlot, keyedZeroSlot)

  // Trigger prepend + reorder ("gamma", "beta", "alpha") and bump version to 2.
  await send({ key: 'board', action: reorderSlot, args: null })

  const nextChildren = trees.get('board').children
  assert.deepEqual(
    nextChildren.slice(1, 5).map(node => node.key),
    ['gamma', 'beta', 'card-alpha', '0']
  )

  // Surviving keyed children keep their exact callback slots after prepend + reorder.
  assert.equal(nextChildren[2].children[0].onChange.slot, betaInputSlot)
  assert.equal(nextChildren[3].children[0].onChange.slot, alphaInputSlot)
  assert.equal(nextChildren[3].children[1].onToggle.slot, alphaToggleSlot)
  assert.equal(nextChildren[4].onChange.slot, keyedZeroSlot)
  assert.equal(nextChildren[0].onChange.slot, unkeyedZeroSlot)

  // Firing the preserved slots invokes the latest version=2 closures for each keyed card.
  await send({ key: 'board', action: alphaInputSlot, args: { value: 'edited-a' } })
  await send({ key: 'board', action: alphaToggleSlot, args: { checked: true } })
  await send({ key: 'board', action: betaInputSlot, args: { value: 'edited-b' } })
  await send({ key: 'board', action: keyedZeroSlot, args: { value: 'edited-0' } })
  assert.deepEqual(calls, [
    ['alpha', 2, 'edited-a'],
    ['toggle:alpha', 2],
    ['beta', 2, 'edited-b'],
    ['key-0', 2, 'edited-0'],
  ])

  // Verify duplicate sibling rejection, reactive invalid key rejection, and cross-container reuse.
  await send({ key: 'board', action: verifySlot, args: null })
  assert.equal(errors.length, 3)
  assert.match(errors[0], /Duplicate sibling UI key/)
  assert.match(errors[1], /Invalid_request/)
  assert.equal(errors[2], 'separate-containers-ok')
  assert.equal(trees.get('board').type, 'row')

  assert.equal(allocations, 1)
  assert.equal(releases, 0)
})
