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
      logos: Array.from(element.querySelectorAll('img'), img => ({
        ...box(img), path: new URL(img.src).pathname, loaded: img.complete && img.naturalWidth > 0,
      })),
    })),
  };
}

export function assertImportView({headings, card, choices}, colors) {
  assert.equal(headings.length, 3);
  assert.equal(headings[0].size, 26);
  assert.equal(headings[0].weight, '600');
  assert.equal(headings[0].color, colors.text);
  for (const heading of headings.slice(1)) {
    assert.equal(heading.size, 13);
    assert.equal(heading.color, colors.muted);
  }
  assert.ok(card.width <= 600 && card.fits);
  assert.deepEqual(choices.map(choice => choice.id), [
    'import-file-graph', 'import-notion', 'import-roam', 'import-workflowy',
    'import-sqlite-zip', 'import-sqlite-db', 'import-db-edn', 'import-debug-transit',
  ]);
  assert.ok(headings[1].y < choices[0].y);
  assert.ok(headings[2].y >= choices[3].y + choices[3].height && headings[2].y < choices[4].y);
  const logos = new Map([
    ['import-notion', '/img/import/notion.png'],
    ['import-roam', '/img/import/roam.png'],
    ['import-workflowy', '/img/import/workflowy.png'],
    ['import-sqlite-zip', '/img/logo.png'],
  ]);
  for (const [i, choice] of choices.entries()) {
    assert.ok(choice.height >= 44 && choice.fits);
    assert.equal(choice.x, choices[0].x);
    assert.equal(choice.width, choices[0].width);
    if (i > 0) assert.ok(choice.y >= choices[i - 1].y + choices[i - 1].height);
    if (logos.has(choice.id)) {
      assert.equal(choice.logos.length, 1);
      const [logo] = choice.logos;
      assert.equal(logo.path, logos.get(choice.id));
      assert.ok(logo.loaded && logo.width >= 24 && logo.width === logo.height);
    }
    assert.equal(choice.title.size, 14);
    assert.equal(choice.title.weight, '500');
    assert.equal(choice.title.color, colors.text);
    assert.equal(choice.description.size, 13);
    assert.equal(choice.description.line, 18);
    assert.equal(choice.description.color, colors.muted);
    assert.equal(choice.description.alignment, 'start');
  }
}
