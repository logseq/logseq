import assert from 'node:assert/strict';

export function measureTransferDialog(dialog) {
  const box = element => {
    const rect = element.getBoundingClientRect();
    const style = getComputedStyle(element);
    return {
      x: rect.x, y: rect.y, width: rect.width, height: rect.height,
      size: Number.parseFloat(style.fontSize), weight: style.fontWeight,
      line: Number.parseFloat(style.lineHeight), color: style.color,
      marginTop: Number.parseFloat(style.marginTop),
      marginBottom: Number.parseFloat(style.marginBottom),
    };
  };
  const close = dialog.querySelector('button[aria-label="Close"]');
  const title = dialog.querySelector('.ui__dialog-title');
  const hourlyNote = Array.from(dialog.querySelectorAll('span')).find(element =>
    element.textContent === 'Every hour while this graph is open. Database only.');
  assertPresent(close, 'Close button');
  assertPresent(title, 'Export title');
  assertPresent(hourlyNote, 'Backup schedule note');
  return {
    dialog: box(dialog), close: box(close), title: box(title),
    backup: box(dialog.querySelector('#ls-ex-backup button')),
    actions: Array.from(dialog.querySelectorAll('.ls-ex-list button'), button => {
      const [format, description] = button.querySelectorAll('.lui-text');
      return {target: box(button), format: box(format), description: box(description)};
    }),
    hourlyNote: box(hourlyNote),
  };

  function assertPresent(element, label) {
    if (!element) throw new Error(`${label} is missing from the mounted dialog`);
  }
}

export function assertDialogCloseGeometry(measurement) {
  const {dialog, close} = measurement;
  assert.ok(Math.abs(close.y - dialog.y - 9) < 0.6,
    `Close button must stay 8 points inside the card border: top offset ${close.y - dialog.y}`);
  assert.ok(Math.abs(dialog.x + dialog.width - close.x - close.width - 9) < 0.6,
    'Close button must use the card right edge');
}

export function assertExportTypography(measurement, colors) {
  const {title, actions, backup, hourlyNote} = measurement;
  assert.equal(title.size, 18);
  assert.equal(title.weight, '600');
  assert.equal(title.line, 18);
  assert.equal(title.marginTop, 0);
  assert.equal(title.marginBottom, 0);
  assert.equal(title.color, colors.title);
  assert.equal(hourlyNote.size, 13);
  assert.equal(hourlyNote.line, 18);
  assert.equal(actions.length, 4);
  assert.ok(backup.y + backup.height < actions[0].target.y);
  for (const {target, format, description} of actions) {
    assert.ok(target.height >= 40);
    assert.equal(format.color, colors.title);
    assert.equal(format.size, 14);
    assert.equal(format.weight, '500');
    assert.equal(format.line, 20);
    assert.equal(description.size, 13);
    assert.equal(description.line, 18);
    assert.equal(description.color, colors.description);
    assert.equal(description.x, actions[0].description.x);
    assert.ok(description.x >= format.x + format.width);
  }
}
