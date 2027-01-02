import { logseq, type EditorCommandProgram } from '@logseq/libs'

let activated = 0
let invoked = 0

void logseq.ready(async () => {
  if (++activated !== 1) throw new Error('Repeated activation')
  const register = logseq.Commands.registerEditorCommand
  const received: unknown[] = []
  await logseq.App.registerCommandPalette({ key: 'clip', label: 'Clip' }, context => {
    received.push(context?.pid, context?.key, context?.args[0])
    logseq.provideModel({ clip: payload => received.push(payload) })
  })
  await register({ key: 'check-links', label: 'Check links' }, () => {
    const expected = ['command-probe', 'clip', 'payload', 'a + %20 中', null]
    if (JSON.stringify(received) !== JSON.stringify(expected))
      throw Error('Unexpected external calls: ' + JSON.stringify(received))
    return []
  })
  let windowUpdates = 0
  let stopWindow: () => Promise<void>
  let tagged = false
  let changed = false
  let disposedCalled = false
  await register({ key: 'schema-test', label: 'Schema contract' }, async () => {
    const editor = logseq.Editor
    const page = await editor.createPage('schema test')
    const block = await editor.createBlock(page.uuid, 'plain title')
    const tag = await editor.createTag('PortableTag')
    const found = await editor.getTag('PortableTag')
    if (!tag.uuid || found?.uuid !== tag.uuid) throw Error('tag lookup failed')
    const prop = await editor.upsertProperty(
      'rating', { type: 'number', cardinality: 'one' }, { name: 'Review score' }
    )
    await editor.upsertProperty('rating', { hide: true, public: true })
    const visible = await logseq.DB.q(
      '[:find ?p . :in $ ?p :where [?p :logseq.property/public? true]]', prop.id
    )
    if (visible !== prop.id) throw Error('missing public flag')
    const updated = await editor.getProperty('rating')
    if (updated?.title !== 'Review score' || updated.type !== 'number')
      throw Error('partial update replaced the property name or type')
    if (!prop.id || (await editor.getProperty('rating'))?.id !== prop.id) throw Error('property lookup failed')
    if (!(await editor.getTagsByName('PortableTag')).some(item => item.uuid === tag.uuid))
      throw Error('tag lookup by name failed')
    if (!(await editor.getAllTags()).some(item => item.uuid === tag.uuid))
      throw Error('tag catalog missing tag')
    if (!(await editor.getAllProperties()).some(item => item.id === prop.id))
      throw Error('property catalog missing definition')
    const parent = await editor.createTag('ParentTag')
    await editor.addTagExtends(tag.uuid, parent.uuid)
    await editor.removeTagExtends(tag.uuid, parent.uuid)
    await editor.addTagProperty(tag.uuid, 'rating')
    const blockId = (await editor.getBlock(block.uuid))!.id!
    stopWindow = await logseq.DB.watchQuery({
      query: '[:find ?e ?title :in $ ?e :where [?e :block/title ?title]]',
      inputs: [blockId], limit: 1,
    }, update => {
      if (windowUpdates === 0 && (!update.reset || update.rows[0]?.[1] !== 'plain title'))
        throw Error('initial query projection')
      if (windowUpdates === 1 && update.rows[0]?.[1] !== 'updated projection')
        throw Error('changed query projection')
      windowUpdates++
    })
    const off = logseq.DB.onChanged(() => { disposedCalled = true })
    off()
    const stop = logseq.DB.onChanged(({ txData }) => {
      if (txData.some(([e, a, v, , added]) => a === ':block/tags' && v === tag.id && added && e > 0)) {
        changed = true
        stop()
      }
    })
    const stopBlock = logseq.DB.onBlockChanged(block.uuid, (updated, data) => {
      if (updated.title === 'plain title' && data.some(([, a]) => a === ':block/tags')) {
        tagged = true
        stopBlock()
      }
    })
    await editor.addBlockTag(block.uuid, tag.uuid)
    const objects = await editor.getTagObjects(tag.uuid)
    if (!objects?.some((value) => value.uuid === block.uuid)) throw Error('tag not attached')
    await editor.removeBlockTag(block.uuid, tag.uuid)
    await editor.removeTagProperty(tag.uuid, 'rating')
    await editor.upsertProperty('_rating', { type: 'number' })
    await editor.removeProperty('_rating')
    if ((await editor.getProperty('rating'))?.id !== prop.id)
      throw Error('removing _rating changed rating')
    await editor.removeProperty('rating')
    const links = await editor.upsertProperty('links', { type: 'node', cardinality: 'many' })
    await editor.setPropertyNodeTags(links.uuid, [tag.id])
    await editor.upsertBlockProperty(page.uuid, 'links', [objects[0].id], { entityId: true })
    await editor.upsertBlockProperty(page.uuid, 'links', [], { reset: true })
    await editor.removeProperty('links')
    await editor.upsertProperty('labels', { type: 'string', cardinality: 'many' })
    await editor.upsertProperty('labels', { hide: true })
    await editor.upsertBlockProperty(block.uuid, 'labels', ['one', 'two'])
    for (const type of ['url', 'string']) {
      const key = 'example-' + type
      await editor.upsertProperty(key, { type })
      await editor.upsertBlockProperty(block.uuid, key, 'https://example.org')
      const fields = await editor.getBlockProperties(block.uuid)
      if (!fields?.[':plugin.property.command-probe/' + key]) throw Error('missing ' + type)
    }
    await editor.upsertProperty('scheduled_at', { type: 'datetime', cardinality: 'one' })
    const scheduledMs = 1735430400000
    await editor.upsertBlockProperty(block.uuid, 'scheduled_at', scheduledMs)
    const dtFields = await editor.getBlockProperties(block.uuid)
    if (dtFields?.[':plugin.property.command-probe/scheduled_at'] !== scheduledMs)
      throw Error('missing datetime value')
    await editor.upsertBlockProperty(block.uuid, 'scheduled_at', [scheduledMs + 1])
    const updatedFields = await editor.getBlockProperties(block.uuid)
    if (updatedFields?.[':plugin.property.command-probe/scheduled_at'] !== scheduledMs + 1)
      throw Error('datetime array assignment failed')
    await editor.removeBlockProperty(block.uuid, 'scheduled_at')
    await editor.removeProperty('scheduled_at')
    for (const [type, suffix] of [['date', '113'], ['asset', '117']] as const) {
      const target = await editor.getBlock(`00000000-0000-0000-0000-000000000${suffix}`)
      if (!target?.id) throw Error('missing ' + type + ' fixture')
      const key = 'example-' + type
      await editor.upsertProperty(key, { type, cardinality: 'one' })
      try {
        await editor.upsertBlockProperty(block.uuid, key, target.id + 0.5, { entityId: true })
        throw Error('accepted fractional ' + type + ' ID')
      } catch (error) {
        if (!(error instanceof Error) || error.message !== 'Invalid_request') throw error
      }
      await editor.upsertBlockProperty(block.uuid, key, target.id, { entityId: true })
      const stored = await logseq.DB.q(
        `[:find ?v . :in $ ?b :where [?b :plugin.property.command-probe/${key} ?v]]`, blockId
      )
      if (stored !== target.id) throw Error('wrong ' + type + ' reference')
      await editor.removeProperty(key)
    }
    const bulk = await editor.createTag('BulkTag', {
      tagProperties: [
        { name: 'bulk_score', schema: { type: 'number', cardinality: 'one' } },
        { name: 'bulk_note' },
      ],
    })
    const bulkFound = await editor.getTag('BulkTag')
    const bulkScore = await editor.getProperty('bulk_score')
    const bulkNote = await editor.getProperty('bulk_note')
    if (!bulk.uuid || bulkFound?.uuid !== bulk.uuid) throw Error('batch tag lookup failed')
    if (bulkScore?.type !== 'number' || !bulkNote) throw Error('batch tag properties missing')
    const builtinRejected = await editor
      .createTag('builtin tag', { tagProperties: [{ name: 'bulk_builtin' }] })
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Unsupported'
      )
    if (!builtinRejected) throw Error('built-in tag mutation allowed')
    const taskTag = await editor.getTag(':logseq.class/Task')
    if (!taskTag?.uuid) throw Error('missing built-in Task tag')
    await editor.addBlockTag(block.uuid, taskTag.uuid)
    if (!(await editor.getTagObjects(taskTag.uuid))?.some((value) => value.uuid === block.uuid))
      throw Error('built-in Task tag not attached')
    await editor.removeBlockTag(block.uuid, taskTag.uuid)
    if ((await editor.getTagObjects(taskTag.uuid))?.some((value) => value.uuid === block.uuid))
      throw Error('built-in Task tag not removed')
    const privateTagAddRejected = await editor
      .addBlockTag(block.uuid, ':logseq.class/Journal')
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Unsupported'
      )
    if (!privateTagAddRejected) throw Error('private built-in tag attach allowed')
    const privateTagRemoveRejected = await editor
      .removeBlockTag(page.uuid, ':logseq.class/Page')
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Unsupported'
      )
    if (!privateTagRemoveRejected) throw Error('private built-in tag detach allowed')
    for (const structural of [':logseq.class/Comments', ':logseq.class/Comment', ':logseq.class/Code-block']) {
      const addRejected = await editor
        .addBlockTag(block.uuid, structural)
        .then(
          () => false,
          (error) => error instanceof Error && error.message === 'Unsupported'
        )
      if (!addRejected) throw Error('structural built-in tag attach allowed: ' + structural)
      const removeRejected = await editor
        .removeBlockTag(block.uuid, structural)
        .then(
          () => false,
          (error) => error instanceof Error && error.message === 'Unsupported'
        )
      if (!removeRejected) throw Error('structural built-in tag detach allowed: ' + structural)
    }
    // Public built-in properties and user-defined properties are writable at instance level.
    await editor.addBlockTag(block.uuid, taskTag.uuid)
    await editor.upsertBlockProperty(block.uuid, ':logseq.property/status', 'Done')
    await editor.upsertBlockProperty(block.uuid, ':logseq.property/priority', 'High')
    const taskScheduledMs = 1735430400000
    await editor.upsertBlockProperty(block.uuid, ':logseq.property/scheduled', taskScheduledMs)
    const storedTaskSched = await logseq.DB.q(
      `[:find ?v . :in $ ?b :where [?b :logseq.property/scheduled ?v]]`, blockId
    )
    if (storedTaskSched !== taskScheduledMs) throw Error('built-in scheduled write failed')
    await editor.removeBlockProperty(block.uuid, ':logseq.property/scheduled')
    const clearedTaskSched = await logseq.DB.q(
      `[:find ?v . :in $ ?b :where [?b :logseq.property/scheduled ?v]]`, blockId
    )
    if (clearedTaskSched !== null && clearedTaskSched !== undefined)
      throw Error('built-in scheduled removal failed')
    await editor.patchBlockProperties(block.uuid, {
      ':logseq.property/status': 'Todo',
      ':logseq.property/deadline': taskScheduledMs + 86400000,
    })
    await editor.removeBlockProperty(block.uuid, ':logseq.property/deadline')
    await editor.removeBlockTag(block.uuid, taskTag.uuid)

    await editor.upsertBlockProperty(block.uuid, ':user.property/portable-note', 'hello')
    const userNote = await logseq.DB.q(
      `[:find ?v . :in $ ?b :where [?b :user.property/portable-note ?v]]`, blockId
    )
    if (userNote !== 'hello') throw Error('user property write failed')
    await editor.removeBlockProperty(block.uuid, ':user.property/portable-note')

    // Private built-in, schema-scoped built-in, and other plugins' properties stay protected.
    for (const [deniedKey, deniedVal] of [
      [':logseq.property.asset/checksum', 'tampered'],
      [':logseq.property/enable-history?', true],
      [':plugin.property.other-plugin/secret', 'leaked'],
      [':block/tags', 'nope'],
    ] as const) {
      const writeDenied = await editor
        .upsertBlockProperty(block.uuid, deniedKey, deniedVal)
        .then(
          () => false,
          (error) => error instanceof Error && error.message === 'Permission_denied'
        )
      if (!writeDenied) throw Error('protected property write allowed: ' + deniedKey)
      const removeDenied = await editor
        .removeBlockProperty(block.uuid, deniedKey)
        .then(
          () => false,
          (error) => error instanceof Error && error.message === 'Permission_denied'
        )
      if (!removeDenied) throw Error('protected property removal allowed: ' + deniedKey)
    }
    const resetBlockTagsDenied = await editor
      .upsertBlockProperty(block.uuid, ':block/tags', [], { reset: true })
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Permission_denied'
      )
    if (!resetBlockTagsDenied) throw Error('block/tags reset allowed')
    for (const schemaTarget of [taskTag.uuid, '00000000-0000-0000-0000-000000000118'] as const) {
      const targetWriteDenied = await editor
        .upsertBlockProperty(schemaTarget, ':logseq.property/description', 'tampered')
        .then(
          () => false,
          (error) => error instanceof Error && error.message === 'Permission_denied'
        )
      if (!targetWriteDenied) throw Error('schema target property write allowed: ' + schemaTarget)
      const targetRemoveDenied = await editor
        .removeBlockProperty(schemaTarget, ':logseq.property/description')
        .then(
          () => false,
          (error) => error instanceof Error && error.message === 'Permission_denied'
        )
      if (!targetRemoveDenied) throw Error('schema target property removal allowed: ' + schemaTarget)
    }
    const dbIdRejected = await editor
      .upsertBlockProperty(block.uuid, ':db/id', 3)
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Invalid_request'
      )
    if (!dbIdRejected) throw Error('db/id property write allowed')
    const missingUserPropRejected = await editor
      .upsertBlockProperty(block.uuid, ':user.property/does-not-exist', 'nope')
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Invalid_request'
      )
    if (!missingUserPropRejected) throw Error('missing qualified property auto-created')
    const invalidOwnSuffixRejected = await editor
      .upsertBlockProperty(block.uuid, ':plugin.property.command-probe/release.v2', 'nope')
      .then(
        () => false,
        (error) => error instanceof Error && error.message === 'Invalid_request'
      )
    if (!invalidOwnSuffixRejected) throw Error('invalid qualified plugin property suffix auto-created')
    const journalPage = await editor.getBlock('00000000-0000-0000-0000-000000000113')
    if (!journalPage?.id) throw Error('missing journal page fixture')
    await editor.upsertBlockProperty(page.uuid, ':block/alias', [journalPage.id], { entityId: true })
    await editor.upsertBlockProperty(page.uuid, ':block/alias', [], { reset: true })
    await editor.updateBlock(block.uuid, 'updated projection')
    return []
  })
  await register({ key: 'schema-check', label: 'Check DB events' }, async () => {
    if (windowUpdates !== 2) throw Error('Unexpected projection count ' + windowUpdates)
    await stopWindow()
    if (!tagged || !changed || disposedCalled) throw Error('DB subscription contract')
    return []
  })
  let batchSeed: {
    page: { uuid: string; name: string; id: number }
    seed: { uuid: string }
  } | undefined
  let batchReceipts: readonly { uuid: string }[] | undefined
  // Spread the graph operations across invocations so they each have time
  // to finish their worker calls within the command deadline.
  await register(
    { key: 'portable-batch-seed', label: 'Portable batch setup' },
    async () => {
      const page = await logseq.Editor.createPage('portable batch')
      const seed = await logseq.Editor.createBlock(page.uuid, 'seed', {
        properties: { score: 0, enabled: false, label: '' },
      })
      await logseq.Editor.patchBlockProperties(seed.uuid, {
        score: 1,
        label: null,
      })
      await logseq.Editor.setBlockProperties(seed.uuid, { enabled: true })
      batchSeed = { page, seed }
      return []
    }
  )
  await register(
    { key: 'portable-batch', label: 'Portable batch insertion' },
    async () => {
      if (!batchSeed) throw new Error('Batch seed has not been created')
      const { seed } = batchSeed
      const receipts = await logseq.Editor.insertBatchBlock(
        seed.uuid,
        [
          {
            content: 'A [[batch reference]] #portable-batch-shared-tag',
            properties: { score: 2 },
            children: [{ content: 'A1', properties: { enabled: false } }],
          },
          {
            content: 'B [[batch reference]] #[[portable-batch-shared-tag]]',
            properties: { score: 3 },
          },
        ],
        { sibling: true }
      )
      const tags = await logseq.DB.q(
        '[:find ?tag (count ?block) :where [?tag :block/title "portable-batch-shared-tag"] [?tag :db/ident] [?block :block/tags ?tag]]'
      )
      if (
        !Array.isArray(tags) ||
        tags.length !== 1 ||
        !Array.isArray(tags[0]) ||
        tags[0][1] !== 2
      )
        throw new Error('Batch hashtags must share one referenced tag class')
      batchReceipts = receipts
      return []
    }
  )
  await register(
    { key: 'portable-batch-order', label: 'Portable batch order' },
    async () => {
      if (!batchSeed || !batchReceipts)
        throw new Error('Batch insertion has not completed')
      const { page, seed } = batchSeed
      const receipts = batchReceipts
      const first = await logseq.Editor.prependBlockInPage(page.name, 'first')
      const last = await logseq.Editor.appendBlockInPage(page.id, 'last', {
        properties: { label: 'end' },
      })
      if (
        receipts.length !== 3 ||
        [seed, ...receipts, first, last].some(
          (value) =>
            Object.keys(value).length !== 1 || typeof value.uuid !== 'string'
        )
      )
        throw new Error('Creation must return UUID-only receipts')
      const tree = await logseq.Editor.getPageBlocksTree(page.uuid)
      if (
        tree.map((block) => block.uuid).join() !==
          [first, seed, receipts[0], receipts[2], last]
            .map((value) => value.uuid)
            .join() ||
        !JSON.stringify(tree[2]?.children).includes(receipts[1].uuid)
      )
        throw new Error('Batch preorder and page edges must preserve parentage')
      return []
    }
  )
  await register(
    { key: 'portable-batch-verify', label: 'Portable batch verification' },
    async () => {
      if (!batchSeed) throw new Error('Batch seed has not been created')
      const { page, seed } = batchSeed
      const tree = await logseq.Editor.getPageBlocksTree(page.uuid)
      const properties = await logseq.Editor.getBlockProperties(seed.uuid)
      if (
        properties?.[':plugin.property.command-probe/score'] !== 1 ||
        properties?.[':plugin.property.command-probe/enabled'] !== true ||
        properties?.[':plugin.property.command-probe/label'] !== undefined
      )
        throw new Error('Property patch/set must preserve omitted assignments')
      let rejected = false
      try {
        await logseq.Editor.insertBatchBlock(page.uuid, [
          { content: 'must not exist', properties: { conflict: 1 } },
          {
            content: 'must not exist either',
            properties: { conflict: 'text' },
          },
        ])
      } catch (error) {
        rejected = (error as Error).message.includes('Unsupported')
      }
      if (
        !rejected ||
        JSON.stringify(await logseq.Editor.getPageBlocksTree(page.uuid)) !==
          JSON.stringify(tree)
      )
        throw new Error('Schema conflicts must not commit a valid prefix')
      let destinationRefused = false
      try {
        await logseq.Editor.insertBatchBlock(
          '00000000-0000-0000-0000-000000000115',
          { content: 'must not be acknowledged' }
        )
      } catch (error) {
        destinationRefused = (error as Error).message.includes('Unsupported')
      }
      if (!destinationRefused)
        throw new Error('A worker no-op must not produce creation receipts')
      return []
    }
  )
  await register(
    { key: 'delete-special-pages', label: 'Delete special pages' },
    async () => {
      for (const suffix of ['111', '112', '113']) {
        const uuid = `00000000-0000-0000-0000-000000000${suffix}`
        let refused = false
        try {
          await logseq.Editor.deletePage(uuid)
        } catch (error) {
          refused = (error as Error).message.includes('Unsupported')
        }
        if (
          !refused ||
          !(await logseq.DB.datascriptQuery(
            `[:find ?page . :where [?page :block/uuid #uuid "${uuid}"]]`
          ))
        )
          throw new Error(
            'Special page deletion must be refused without data loss'
          )
      }
      return []
    }
  )
  let treeFixture:
    | {
        page: { uuid: string; id: number }
        first: { uuid: string }
        second: { uuid: string }
        nested: { uuid: string }
      }
    | undefined
  const fixture = () => {
    if (!treeFixture) throw new Error('Tree fixture has not been created')
    return treeFixture
  }
  await register(
    { key: 'ordered-list-opt-out', label: 'Ordered list opt-out' },
    async () => {
      const seed = '00000000-0000-0000-0000-000000000099'
      const inherited = await logseq.Editor.insertBlock(seed, 'numbered', {
        sibling: true,
      })
      const bullet = await logseq.Editor.insertBlock(seed, 'bullet', {
        sibling: true,
        autoOrderedList: false,
      })
      const created = await logseq.Editor.createBlock(seed, 'bullet receipt', {
        sibling: true,
        autoOrderedList: false,
      })
      const hasNumbering = (uuid: string) =>
        logseq.DB.datascriptQuery(
          `[:find ?block . :where [?block :block/uuid #uuid "${uuid}"] [?block :logseq.property/order-list-type]]`
        )
      if (
        !inherited ||
        !bullet ||
        !(await hasNumbering(inherited.uuid)) ||
        (await hasNumbering(bullet.uuid)) ||
        (await hasNumbering(created.uuid))
      )
        throw new Error('Ordered-list inheritance must respect the opt-out')
      return []
    }
  )
  await register(
    { key: 'editor-api-v2', label: 'Portable trees and pages' },
    async () => {
      const page = await logseq.Editor.createPage(
        'portable page',
        {},
        {
          customUUID: '00000000-0000-0000-0000-000000000108',
          redirect: false,
        }
      )
      if (!page) throw new Error('Page creation')
      await logseq.Editor.upsertBlockProperty(page.uuid, 'private', 7)
      const existing = await logseq.Editor.createPage('portable page')
      if (existing.uuid !== page.uuid || 'properties' in existing)
        throw new Error('Page reuse must not bypass graph-read authority')
      const first = await logseq.Editor.insertBlock(page.uuid, 'first')
      if (!first) throw new Error('First block')
      const second = await logseq.Editor.insertBlock(first.uuid, 'second', {
        sibling: true,
      })
      const nested = await logseq.Editor.insertBlock(first.uuid, 'nested')
      if (!second || !nested) throw new Error('Nested insertion')
      treeFixture = { page, first, second, nested }
      return []
    }
  )
  await register(
    {
      key: 'editor-api-v2-read-patch',
      label: 'Portable tree reads and patches',
    },
    async () => {
      const { page, first, second, nested } = fixture()
      const tree = await logseq.Editor.getPageBlocksTree(page.uuid)
      if (
        tree.length !== 2 ||
        tree[0]?.uuid !== first.uuid ||
        tree[1]?.uuid !== second.uuid ||
        !JSON.stringify(tree[0]?.children).includes(nested.uuid)
      )
        throw new Error('Page tree shape')
      if (
        (await logseq.Editor.getBlockChildren(first.uuid))[0]?.uuid !==
        nested.uuid
      )
        throw new Error('Direct children')
      await logseq.Editor.updateBlock(second.uuid, 'patched', {
        properties: { score: 9, label: 'initial', flag: true },
      })
      await logseq.Editor.updateBlock(second.uuid, 'patched again', {
        properties: { score: null, label: 'replaced' },
      })
      const properties = await logseq.Editor.getBlockProperties(second.uuid)
      if (
        properties?.[':plugin.property.command-probe/score'] !== undefined ||
        properties?.[':plugin.property.command-probe/label'] !== 'replaced' ||
        properties?.[':plugin.property.command-probe/flag'] !== true
      )
        throw new Error('Property patch merge')
      return []
    }
  )
  await register(
    { key: 'editor-api-v2-move', label: 'Portable tree moves' },
    async () => {
      const { page, first, second, nested } = fixture()
      let tree
      await logseq.Editor.moveBlock(second.uuid, first.uuid, { before: true })
      tree = await logseq.Editor.getPageBlocksTree(page.id)
      if (tree[0]?.uuid !== second.uuid) throw new Error('Move before')
      await logseq.Editor.moveBlock(second.uuid, first.uuid, { children: true })
      if (
        !(await logseq.Editor.getBlockChildren(first.uuid)).some(
          (block) => block.uuid === second.uuid
        )
      )
        throw new Error('Move into')
      await logseq.Editor.moveBlock(second.uuid, first.uuid)
      tree = await logseq.Editor.getPageBlocksTree(page.uuid)
      if (tree[0]?.uuid !== first.uuid || tree[1]?.uuid !== second.uuid)
        throw new Error('Move after')
      try {
        await logseq.Editor.moveBlock(first.uuid, nested.uuid, {
          children: true,
        })
        throw new Error('Cycle must reject')
      } catch (error) {
        if (!(error instanceof Error) || error.message !== 'Invalid_request')
          throw error
      }
      return []
    }
  )
  await register(
    {
      key: 'editor-api-v2-delete',
      label: 'Portable page and subtree deletion',
    },
    async () => {
      const { page, first, second } = fixture()
      await logseq.Editor.removeBlock(first.uuid)
      const tree = await logseq.Editor.getPageBlocksTree(page.uuid)
      if (tree.length !== 1 || tree[0]?.uuid !== second.uuid)
        throw new Error('Subtree removal')
      if (!(await logseq.Editor.renamePage(page.uuid, 'portable renamed')))
        throw new Error('Page rename')
      if ((await logseq.Editor.getPage('portable renamed'))?.uuid !== page.uuid)
        throw new Error('Rename lookup')
      await logseq.Editor.deletePage('portable renamed')
      if (
        !(await logseq.DB.datascriptQuery(
          '[:find ?page . :where [?page :block/uuid #uuid "00000000-0000-0000-0000-000000000108"] [?page :logseq.property/deleted-at]]'
        ))
      )
        throw new Error('Page deletion')
      for (const action of [
        () => logseq.Editor.removeBlock('00000000-0000-0000-0000-000000000099'),
        () => logseq.Editor.deletePage('00000000-0000-0000-0000-000000000098'),
      ]) {
        try {
          await action()
          throw new Error('Current editor must be protected')
        } catch (error) {
          if (!(error instanceof Error) || error.message !== 'Unsupported')
            throw error
        }
      }
      return []
    }
  )
  await register(
    { key: 'editor-api-v1', label: 'Portable graph editor' },
    async () => {
      const page = await logseq.Editor.getCurrentPage()
      const current = await logseq.Editor.getCurrentBlock()
      if (
        page?.uuid !== '00000000-0000-0000-0000-000000000098' ||
        current?.uuid !== '00000000-0000-0000-0000-000000000099'
      )
        throw new Error('Editor snapshot')
      try {
        await logseq.Editor.updateBlock(current.uuid, 'overwrite buffer')
        throw new Error('Edited block must be protected')
      } catch (error) {
        if (!(error instanceof Error) || error.message !== 'Unsupported')
          throw error
      }
      const created = await logseq.Editor.insertBlock(
        page.uuid,
        'portable seed',
        {
          start: true,
          customUUID: '00000000-0000-0000-0000-000000000107',
        }
      )
      if (
        !created ||
        (await logseq.Editor.getBlock(created.id))?.title !== 'portable seed'
      ) {
        throw new Error('Insert round trip')
      }
      if (
        (await logseq.Editor.getPreviousSiblingBlock(created.uuid)) !== null ||
        (await logseq.Editor.getNextSiblingBlock(created.uuid))?.uuid !==
          current.uuid
      ) {
        throw new Error('First child placement')
      }
      await logseq.Editor.updateBlock(created.id, 'portable updated')
      if (
        (await logseq.Editor.getBlock({ uuid: created.uuid }))?.title !==
        'portable updated'
      ) {
        throw new Error('Update round trip')
      }
      await logseq.Editor.upsertBlockProperty(created.uuid, 'portable-score', 3)
      await logseq.Editor.upsertBlockProperty(created.uuid, 'portable-score', 4)
      const properties = await logseq.Editor.getBlockProperties(created.id)
      if (properties?.[':plugin.property.command-probe/portable-score'] !== 4) {
        throw new Error('Property round trip')
      }
      await logseq.Editor.removeBlockProperty(created.uuid, 'portable-score')
      const removed = await logseq.Editor.getBlockProperties(created.uuid)
      if (
        removed?.[':plugin.property.command-probe/portable-score'] !== undefined
      ) {
        throw new Error('Property removal')
      }
      return []
    }
  )
  await register({ key: 'greet', label: 'Portable greeting' }, async () => {
    const block = await logseq.Editor.getCurrentBlock()
    if (!block || (await logseq.Editor.checkEditing()) !== block.uuid) {
      throw new Error('Editor identity')
    }
    const text = await logseq.Editor.getEditingBlockContent()
    if (text !== '') throw new Error('Slash reservation must be hidden from command reads')
    const titles = await logseq.DB.datascriptQuery<string[]>(
      '[:find [?title ...] :where [?e :block/title ?title]]'
    )
    if (!titles.includes('quickjs command probe'))
      throw new Error('Graph query')
    console.info('command', ++invoked)
    return [{ kind: 'insertText', text: `Hello ${invoked} 🦉` }]
  })
  await register({ key: 'replace', label: 'Portable replace' }, async () => {
    const text = await logseq.Editor.getEditingBlockContent()
    if (text !== 'https://example.com') throw new Error(`Reserved slash text leaked: ${text}`)
    return [
      { kind: 'replaceBlock', text: `{{renderer :linkpreview,${text}}}` },
      { kind: 'exitEditing' },
    ]
  })
  await register({ key: 'date', label: 'Portable date' }, () => [
    { kind: 'insertText', text: 'Date' },
    { kind: 'showDatePicker' },
  ])
  await register({ key: 'exit', label: 'Portable exit' }, () => [
    { kind: 'exitEditing' },
  ])
  await register({ key: 'empty', label: 'Portable empty' }, () => [])
  await register({ key: 'late', label: 'Late registration' }, async () => {
    await register({ key: 'forbidden', label: 'Forbidden' }, () => [])
    return []
  })
  await register({ key: 'invalid', label: 'Invalid program' }, () => [
    { kind: 'exitEditing' },
    { kind: 'insertText', text: 'not applied' },
  ])
  await register({ key: 'read', label: 'Pending read' }, async () => {
    await logseq.Editor.getCurrentBlock()
    return [{ kind: 'insertText', text: 'late' }]
  })
  await register(
    { key: 'explicit', label: 'Explicit program' },
    (): EditorCommandProgram => [{ kind: 'insertText', text: 'explicit' }]
  )
})
