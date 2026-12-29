# Plugin canvas: measurement feedback for graph-style layouts

Status: design draft (orchestrator notes, pre-implementation)

## Problem

Mind-map-style plugins (mark-map, 126k downloads) lay out a tree whose node
sizes depend on rendered content. The portable runtime has no DOM, so the
plugin cannot measure text itself — and should not: the whole point of the
block-embed vocabulary is that the HOST renders node content with the real
outliner machinery. Layout algorithms themselves are pure JS and run fine in
the QuickJS sandbox (verified: d3-flextree, d3-linkHorizontal connectors,
markmap-lib markdown transform all evaluate without a DOM), but they need
width/height per node as input.

## Proposal

Sizes are an output of host rendering, so layout is a convergent two-phase
protocol rather than a query API:

1. The plugin pushes a canvas tree. Canvas children that need measurement
   carry `measure: true` (or a numeric measure id in their key).
2. The host renders, measures each flagged child's laid-out frame, and
   reports the sizes back through a plugin-visible event/callback
   (`onMeasure` batch: key → width/height), once per layout pass whose
   results changed.
3. The plugin recomputes positions (flextree with real sizes) and pushes
   updated coordinates. Positions are reactive props, so the second pass is
   a cheap signal update, not a remount.

Convergence: one extra round-trip per structural or content change. This is
the same shape as the reactive panel update loop that already works — state
write → tree push → host render — extended with one host-to-plugin size
report. No synchronous cross-boundary measurement call is ever needed, which
keeps the QuickJS activation budget model intact.

## Alternatives considered

### Synchronous measurement

Measuring requires layout. Layout happens
in the host render pass, and the plugin runtime cannot block on the host
mid-render without re-entrancy the bridge explicitly forbids.

## Interaction with the paint primitive

Connectors (bezier links) are pure functions of node positions and sizes —
the plugin computes them after measurement and emits typed path ops. The
paint primitive (lui vector paint, in progress upstream) replays them
natively. Nodes are positioned declarative subtrees (block embeds or text),
painted by the host. The plugin never measures, rasterizes or reimplements
either side.

## Pan/zoom and viewport

v1 fixed viewport at canvas origin. Pan/zoom is viewport transform state;
when added, it should be host-applied (a transform on the canvas element),
because a host-side transform keeps text sharp at any scale — the NSH
replay-at-resolution argument. Plugin-controlled viewport state belongs in
the canvas node props when that lands.

## Acceptance criteria

- A size change produces one batch of measurements keyed by child.
- Applying the updated positions preserves mounted children. An unchanged layout emits no further measurements.

## Risks

- If a position change also changes wrapping, successive measurements can trigger repeated layout passes.

## References

- nsh canvas docs: https://nsh.dev/docs/canvas.md (record-replay pattern)
- nsh clone: ~/repos/nsh (js/canvas.rs recording, platform canvas.rs replay)
- mygo clone: ~/repos/mygo (ui/paint.go — GPU tessellation variant)
- markmap analysis (2026-12-04 workflow): d3-flextree layout with supplied
  sizes, d3-linkHorizontal connectors, both verified QuickJS-clean
