import assert from 'node:assert/strict';

export function measureImportView(root) {
  const box = element => {
    const rect = element.getBoundingClientRect();
    const style = getComputedStyle(element);
    return {
      x: rect.x, y: rect.y, width: rect.width, height: rect.height,
      size: Number.parseFloat(style.fontSize), weight: style.fontWeight,
      line: Number.parseFloat(style.lineHeight), color: style.color,
      alignment: style.textAlign, radius: Number.parseFloat(style.borderRadius),
      fits: element.scrollWidth <= element.clientWidth,
    };
  };
  return {
    headings: Array.from(root.querySelectorAll('h1,h2'), box),
    card: box(root.querySelector('#import-options')),
    choices: Array.from(root.querySelectorAll('#import-choices button'), element => ({
      ...box(element), id: element.id, title: box(element.querySelector('strong')),
      description: box(element.querySelector('small')),
    })),
  };
}

export function assertImportView({headings, card, choices}, colors) {
  assert.equal(headings.length, 2);
  assert.equal(headings[0].size, 26);
  assert.equal(headings[0].weight, '600');
  assert.equal(headings[0].color, colors.text);
  assert.equal(headings[1].size, 13);
  assert.equal(headings[1].color, colors.muted);
  assert.ok(card.width <= 600 && card.fits);
  const ids = choices.map(c => c.id);
  assert.deepEqual(ids.slice(0, 2), ['import-file-graph', 'import-sqlite-zip']);
  assert.deepEqual(ids.slice(-3), ['import-sqlite-db', 'import-db-edn', 'import-debug-transit']);
  const sources = ids.slice(2, -3);
  assert.ok(sources.includes('import-roam'));
  assert.deepEqual(sources, [...new Set(sources)].sort());
  assert.equal(choices[0].y, choices[1].y);
  assert.ok(choices[1].x >= choices[0].x + choices[0].width + 12);
  assert.equal(choices[0].height, choices[1].height);
  for (const [i, choice] of choices.entries()) {
    const primary = i < 2;
    assert.ok(choice.height >= 44 && choice.fits);
    assert.equal(choice.radius, primary ? 12 : 8);
    assert.equal(choice.title.size, primary ? 16 : 14);
    assert.equal(choice.title.weight, primary ? '600' : '500');
    assert.equal(choice.title.color, colors.text);
    assert.equal(choice.description.size, 13);
    assert.equal(choice.description.line, 18);
    assert.equal(choice.description.color, colors.muted);
    assert.equal(choice.description.alignment, 'start');
    if (!primary) {
      assert.equal(choice.width, card.width);
      assert.ok(choice.y >= choices[i - 1].y + choices[i - 1].height);
    }
  }
}
