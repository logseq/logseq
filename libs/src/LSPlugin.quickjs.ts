import type { LayoutProvider, SidebarProvider } from './LSPlugin.workspace'
export type { LayoutProvider, SidebarProvider, TabViewport, TabWindow } from './LSPlugin.workspace'
import type { BlockEntity, PageEntity } from './LSPlugin.entities'
export type {
  EntityID,
  BlockUUID,
  BlockUUIDTuple,
  IEntityID,
  BlockEntity,
  PageEntity,
} from './LSPlugin.entities'

type ErrorCode =
  | 'Invalid_request'
  | 'Unsupported'
  | 'Permission_denied'
  | 'Stale_context'
  | 'Cancelled'
  | 'Resource_limit'
  | 'Runtime_failure'

type Data = null | boolean | number | string | Data[] | { [key: string]: Data }
type Identity = string | number | { uuid: string }
type LogLevel = 'debug' | 'info' | 'warn' | 'error'
type EditingState = { blockUuid: string; text: string } | null
type PageResult = PageEntity | { name: string; title: string; uuid?: string }
export interface InsertBlockOptions {
  before?: boolean
  sibling?: boolean
  start?: boolean
  end?: boolean
  autoOrderedList?: boolean
  customUUID?: string
}
export type PropertyValue = string | number | boolean
export type PropertySet = Readonly<Record<string, PropertyValue>>
export type PropertyPatch = Readonly<Record<string, PropertyValue | null>>
export type CreatedBlock = Readonly<{ uuid: string }>
export interface CreateBlockOptions extends InsertBlockOptions {
  properties?: PropertySet
}
export interface PortableBatchBlock {
  readonly content: string
  readonly properties?: PropertySet
  readonly children?: ReadonlyArray<PortableBatchBlock>
}
export interface BatchInsertOptions {
  readonly before?: boolean
  readonly sibling?: boolean
  readonly keepUUID?: false
}
export interface PageInsertOptions {
  readonly properties?: PropertySet
}
type NormalizedBatchBlock = {
  content: string
  properties: PropertySet
  children: NormalizedBatchBlock[]
}
export type CreatedPage = Pick<PageEntity, 'id' | 'uuid' | 'name'>
export interface MoveBlockOptions {
  before?: boolean
  children?: boolean
}
export interface CreatePageOptions {
  customUUID?: string
  redirect?: false
}
export interface UpdateBlockOptions {
  properties?: Record<string, PropertyValue | null>
}

export interface NetworkRequest {
  readonly url: string
  readonly method?:
    | 'GET'
    | 'POST'
    | 'PUT'
    | 'PATCH'
    | 'DELETE'
    | 'HEAD'
    | string
  readonly headers?: Readonly<Record<string, string>>
  readonly body?: string
}
export interface NetworkResponse {
  readonly status: number
  readonly headers: Readonly<Record<string, string>>
  readonly body: string
}
export interface NetworkStreamHandlers {
  readonly onResponse?: (response: {
    status: number
    headers: Readonly<Record<string, string>>
  }) => unknown
  readonly onChunk?: (chunk: string) => unknown
  readonly onDone?: (result: { truncated: boolean }) => unknown
  readonly onError?: (error: { error: string }) => unknown
}
export interface NetworkStreamHandle {
  readonly streamId: number
  cancel(): Promise<void>
}

/* The portable console surface the SDK installs. Declared here so plugin
   sources typecheck without the DOM lib, which would also hand them browser
   globals this runtime deliberately does not provide. */
export interface QuickjsConsole {
  log(...values: unknown[]): void
  info(...values: unknown[]): void
  warn(...values: unknown[]): void
  error(...values: unknown[]): void
  debug(...values: unknown[]): void
}

declare global {
  interface Console extends QuickjsConsole {}
  var console: Console
}

const capabilityNames = [
  'editor_read',
  'editor_command',
  'graph_read',
  'db_query',
  'graph_write',
  'assets',
  'network',
  'local_services',
] as const

export type QuickjsCapability = (typeof capabilityNames)[number]

export type EditorCommandAction =
  | { readonly kind: 'insertText'; readonly text: string }
  | { readonly kind: 'replaceBlock'; readonly text: string }
  | { readonly kind: 'showDatePicker' }
  | { readonly kind: 'exitEditing' }
export type EditorCommandProgram = readonly EditorCommandAction[]
export interface EditorCommandDescriptor {
  readonly key: string
  readonly label: string
}

export interface PortablePluginInfo {
  readonly id: string
  readonly runtime: 'quickjs'
  readonly grantedCapabilities: readonly QuickjsCapability[]
  readonly workspace?: {
    readonly version: number
    readonly operations: readonly string[]
    readonly granted: boolean
  }
}

export interface PortablePageMetadata {
  readonly id: number
  readonly uuid: string
  readonly name: string
  readonly title: string
  readonly createdAt?: number
  readonly updatedAt?: number
}

export interface PropertySchema {
  type: string
  cardinality: 'one' | 'many'
  hide: boolean
  public: boolean
}
export type IDatom = [number, string, Data, number, boolean]
export type TransactionMeta = { outlinerOp?: string; [key: string]: unknown }
export interface DBChange {
  blocks: BlockEntity[]
  deletedBlockUuids: string[]
  txData: IDatom[]
  txMeta?: TransactionMeta
  truncated?: boolean
}

export interface WorkspaceTab {
  readonly id: number
  readonly index: number
  readonly active: boolean
  readonly split: boolean
  readonly closable: boolean
}
export type Rating = 'again' | 'hard' | 'good' | 'easy'
export interface AnswerFooter {
  readonly ratings: readonly Rating[]
  readonly split: boolean
}
export interface FooterPresentation {
  readonly ratings: readonly Rating[]
  readonly showIntervals: boolean
}

export interface LayoutSize { readonly width: number; readonly height: number }
export interface LayoutFrame extends LayoutSize { readonly x: number; readonly y: number }
/** Pure synchronous callbacks. Coordinates are logical units in child order. */
export interface ColumnLayout {
  widths(input: { width: number; count: number }): readonly number[]
  layout(input: { width: number; sizes: readonly LayoutSize[] }): {
    height: number
    frames: readonly LayoutFrame[]
  }
}

type WorkspaceRequests = {
  'ui.layout': {
    [K in keyof ColumnLayout]: { method: K; input: Parameters<ColumnLayout[K]>[0] }
  }[keyof ColumnLayout]
  layout: {
    [K in keyof LayoutProvider]: { method: K; input: Parameters<LayoutProvider[K]>[0] }
  }[keyof LayoutProvider]
  sidebar: { method: 'sections'; input: Record<string, never> }
  'workspace.tab': { method: 'badge'; input: WorkspaceTab }
  'flashcards.answer.footer': { method: 'ratings'; input: AnswerFooter }
}

export interface QuickjsHost {
  graphSchema(args: Data[]): Promise<Data>
  patchBlockProperties(
    identity: Identity,
    properties: PropertyPatch
  ): Promise<void>
  createBlockWithProperties(
    identity: Identity,
    content: string,
    options: InsertBlockOptions,
    properties: PropertySet
  ): Promise<CreatedBlock>
  insertBatchBlock(
    identity: Identity,
    roots: NormalizedBatchBlock[],
    options: BatchInsertOptions
  ): Promise<ReadonlyArray<CreatedBlock>>
  insertPageBlock(
    identity: Identity,
    content: string,
    edge: 'prepend' | 'append',
    properties: PropertySet
  ): Promise<CreatedBlock>
  getPluginInfo(): Promise<PortablePluginInfo>
  getEditingState(): Promise<EditingState>
  getCurrentBlock(): Promise<BlockEntity | null>
  getCurrentPage(): Promise<PageResult | null>
  getBlock(identity: Identity): Promise<BlockEntity | null>
  getBlockTree(identity: Identity): Promise<BlockEntity | null>
  getPage(identity: Identity): Promise<PageEntity | null>
  getCurrentPageBlocksTree(): Promise<BlockEntity[]>
  getSelectedBlocks(): Promise<BlockEntity[]>
  getBlockProperty(identity: Identity, key: string): Promise<Data>
  getPageProperties(identity: Identity): Promise<Record<string, Data> | null>
  getTodayPage(): Promise<PageEntity | null>
  getAllPages(): Promise<PortablePageMetadata[]>
  getBlockProperties(identity: Identity): Promise<Record<string, Data> | null>
  insertBlock(
    identity: Identity,
    content: string,
    options: InsertBlockOptions
  ): Promise<BlockEntity | null>
  updateBlock(
    identity: Identity,
    content: string,
    properties: Record<string, PropertyValue | null>
  ): Promise<void>
  getPageBlocksTree(identity: Identity): Promise<BlockEntity[]>
  getBlockChildren(identity: Identity): Promise<BlockEntity[]>
  removeBlock(identity: Identity): Promise<void>
  moveBlock(
    source: Identity,
    target: Identity,
    options: MoveBlockOptions
  ): Promise<void>
  createPage(name: string, options: CreatePageOptions): Promise<CreatedPage>
  renamePage(identity: Identity, name: string): Promise<boolean>
  deletePage(identity: Identity): Promise<void>
  upsertBlockProperty(
    identity: Identity,
    key: string,
    value: PropertyValue
  ): Promise<void>
  removeBlockProperty(identity: Identity, key: string): Promise<void>
  getPageLinkedReferences(
    identity: Identity
  ): Promise<Array<[PageEntity, BlockEntity[]]> | null>
  getSiblingBlock(
    direction: 'previous' | 'next',
    identity: Identity
  ): Promise<BlockEntity | null>
  datascriptQuery(query: string, inputs: Data[]): Promise<Data>
  queryWindow(request: Data[]): Promise<Data>
  querySimple(request: Data): Promise<Data>
  log(level: LogLevel, text: string): Promise<void>
  registerEditorCommand(
    descriptor: EditorCommandDescriptor,
    handler: (host: QuickjsHost) => Promise<EditorCommandProgram>
  ): Promise<void>
  allocateCallback(
    handler: (host: QuickjsHost, args: Data) => Promise<EditorCommandProgram>
  ): Promise<{ slot: number }>
  releaseCallbacks(slots: number[]): Promise<void>
  registerSurface(descriptor: UiSurfaceDescriptor): Promise<void>
  setUiTree(key: string, tree: Data): Promise<void>
  setSurfaceVisible(key: string, visible: boolean): Promise<void>
  setSurfaceAnchor(key: string, anchor: Data): Promise<void>
  exportSurfacePng(key: string, filename: string): Promise<void>
  exportSurfaceSvg(key: string, filename: string): Promise<void>
  setBulletThreading(config: Data): Promise<void>
  useSettingsSchema(schema: Data[]): Promise<void>
  getSettings(): Promise<Data>
  updateSetting(key: string, value: Data): Promise<void>
  navigate(target: Data): Promise<void>
  navigateBack(): Promise<void>
  navigateForward(): Promise<void>
  getHostInfo(): Promise<Data>
  workspace(op: string, id: string, before: string): Promise<Data>
  registerWorkspaceProvider<K extends keyof WorkspaceRequests>(
    kind: K, key: string, project: (request: WorkspaceRequests[K]) => unknown
  ): Promise<void>
  registerChrome(descriptor: Data, fn: unknown): Promise<void>
  subscribeEvent(name: string, fn: unknown): Promise<void>
  terminalOpen(command: string, args: string[]): Promise<unknown>
  onDispose?(callback: () => null): Promise<void>
  provideService(names: string[], handler: unknown): Promise<void>
  serviceCancelled(): Promise<never>
  serviceCall(name: string, input: Data): Promise<Data>
  processExec(command: string, args: string[]): Promise<Data>
  processSpawn(command: string, args: string[]): Promise<Data>
  socketConnect(url: string): Promise<Data>
  channelWrite(id: number, binary: boolean, data: string): Promise<void>
  channelTimer(ms: number): Promise<Data>
  channelClose(id: number): Promise<void>
  networkFetch(request: Data): Promise<Data>
  networkFetchStream(request: Data): Promise<Data>
  networkCancelStream(streamId: number): Promise<Data>
  writeClipboardText(text: string): Promise<void>
  showToast(message: string, severity: string): Promise<Data>
  showContextMenu(descriptor: Data): Promise<void>
}

export interface SettingSchemaEntry {
  readonly key: string
  readonly type: 'boolean' | 'number' | 'string' | 'enum'
  readonly title?: string
  readonly description?: string
  readonly default?: boolean | number | string
  readonly choices?: readonly string[]
}

export interface PaneDescriptor {
  readonly key: string
  readonly title: string
  /** Allow a scoped caller to discover and open this pane. */
  readonly agentOpen?: boolean
}
export interface PaneView {
  readonly visible: boolean
  readonly focused: boolean
  /** The native content area, in logical pixels. Null until the first frame. */
  readonly size: { readonly width: number; readonly height: number } | null
}
export interface PaneInstance {
  /** Opaque and unique within this plugin activation. */
  readonly id: string
  /** Workspace pane ID for this opening on v3 hosts. */
  readonly paneId?: string
  onViewChange(listener: (view: PaneView) => void): () => void
  onClose(dispose: () => void): void
  effect(setup: Effect): () => void
}

export interface UiSurfaceDescriptor {
  readonly key: string
  readonly title: string
  /** Optional popup size as a fraction of the host viewport, in (0, 1].
   * Reserve `logseq.UI.popup` for transient anchored popovers or modal
   * overlays; use `logseq.UI.pane` or `logseq.UI.paneFactory` with
   * `logseq.Workspace.openPane` for full-canvas or full-page workspace views
   * (mindmaps, boards, graphs). Popups without a viewport fraction stay
   * compact and anchored below the toolbar button; viewport-fraction popups
   * center within the usable viewport and respect the host window titlebar
   * safe area so native window controls stay unobstructed. */
  readonly width?: number
  readonly height?: number
  /** `'framed'` carries the host popover header, border and padding;
   * `'frameless'` omits host popover chrome for transient overlays (such as
   * hover preview cards or custom-framed overlays) whose content provides its
   * own framing. The surface title remains accessibility metadata. */
  readonly chrome?: 'framed' | 'frameless'
}

export type UiView = () => UiTree | Promise<UiTree>
export type UiEventHandler = (args: Data) => unknown
export interface UiKeyEvent {
  readonly key: string
  readonly code: string
  readonly shift: boolean
  readonly ctrl: boolean
  readonly alt: boolean
  readonly meta: boolean
  readonly repeat: boolean
}
export interface UiPointerEvent {
  readonly type: 'down' | 'move' | 'up' | 'cancel'
  readonly x: number
  readonly y: number
  readonly deltaX: number
  readonly deltaY: number
  readonly button: number
  readonly shift: boolean
  readonly ctrl: boolean
  readonly alt: boolean
  readonly meta: boolean
}
export interface UiContextMenuEvent {
  readonly x: number
  readonly y: number
  readonly button: number
  readonly ctrl: boolean
  readonly shift: boolean
  readonly meta: boolean
  readonly alt: boolean
}
export type ContextMenuTone = 'default' | 'destructive'
export type ContextMenuItem =
  | {
      readonly id: string
      readonly label: string
      readonly icon?: string
      readonly shortcut?: string
      readonly tone?: ContextMenuTone
      readonly disabled?: boolean
    }
  | { readonly type: 'separator' }
export interface ShowContextMenuOptions {
  readonly x: number
  readonly y: number
  readonly items: readonly ContextMenuItem[]
  readonly onSelect: (id: string) => unknown
  readonly onDismiss?: () => unknown
}
export interface UiWheelEvent {
  /* canvas-world coordinates, matching UiPointerEvent x/y; deltas are
     host wheel units with the platform's native sign convention */
  readonly x: number
  readonly y: number
  readonly deltaX: number
  readonly deltaY: number
  readonly shift: boolean
  readonly ctrl: boolean
  readonly alt: boolean
  readonly meta: boolean
}
export interface UiViewport {
  readonly offsetX: number
  readonly offsetY: number
  readonly scale: number
}
export interface UiMeasuredNode {
  readonly x: number
  readonly y: number
  readonly width: number
  readonly height: number
}
export interface UiMeasureEvent {
  readonly measurements: Readonly<Record<string, UiMeasuredNode>>
}
export type UiMeasureHandler = (event: UiMeasureEvent) => unknown
export const SEMANTIC_COLORS = [
  'background',
  'foreground',
  'card',
  'card-foreground',
  'popover',
  'popover-foreground',
  'primary',
  'primary-foreground',
  'secondary',
  'secondary-foreground',
  'muted',
  'muted-foreground',
  'accent',
  'accent-foreground',
  'destructive',
  'destructive-foreground',
  'success',
  'success-foreground',
  'warning',
  'warning-foreground',
  'error',
  'error-foreground',
  'info',
  'info-foreground',
  'surface',
  'surface-foreground',
  'surface-raised',
  'surface-raised-foreground',
  'border',
  'input',
  'ring',
] as const

export type SemanticColor = (typeof SEMANTIC_COLORS)[number]
export type UiColor = SemanticColor | 'transparent' | `#${string}`

export type UiInlineLinkTarget =
  | { readonly kind: 'external'; readonly url: ReactiveValue<string> }
  | { readonly kind: 'page'; readonly name: ReactiveValue<string> }
  | { readonly kind: 'block'; readonly uuid: ReactiveValue<string> }

export interface UiInlineTextRun {
  readonly kind: 'text'
  readonly text: ReactiveValue<string>
  readonly bold?: ReactiveValue<boolean>
  readonly italic?: ReactiveValue<boolean>
  readonly strikethrough?: ReactiveValue<boolean>
  readonly background?: ReactiveValue<UiColor>
}

export interface UiInlineLinkRun {
  readonly kind: 'link'
  readonly text: ReactiveValue<string>
  readonly badge?: ReactiveValue<boolean>
  readonly target: UiInlineLinkTarget
}

export interface UiInlineImageRun {
  readonly kind: 'image'
  readonly url: ReactiveValue<string>
  readonly alt?: ReactiveValue<string>
  readonly width?: ReactiveValue<number>
  readonly height?: ReactiveValue<number>
}

export type UiInlineRun = UiInlineTextRun | UiInlineLinkRun | UiInlineImageRun
export interface UiDragEvent {
  /* element identity supplied by the plugin, plus pointer coordinates in
     host logical pixels. target* describe the innermost drop target under
     the pointer when one exists; their meaning is deliberately plugin-owned. */
  readonly key: string
  readonly group: string
  readonly x: number
  readonly y: number
  readonly targetKey?: string | null
  readonly targetX?: number | null
  readonly targetY?: number | null
  readonly targetWidth?: number | null
  readonly targetHeight?: number | null
}
const buttonVariants = [
  'default', 'primary', 'secondary', 'outline', 'ghost', 'destructive',
  'accent', 'danger', 'warning', 'info', 'success',
] as const
export type ButtonVariant = typeof buttonVariants[number]

type ReactiveValue<T> = T | StateRef<T>

export type ContainerCursor = 'default' | 'pointer' | 'text'
export type CrossAlignment = 'start' | 'center' | 'end' | 'stretch'
export type TextWhiteSpace = 'normal' | 'nowrap' | 'pre-wrap'

export type StackProps = {
  /** Stable sibling identity within a column, row, or grid container. */
  key?: ReactiveValue<string>
  gap?: ReactiveValue<number>
  padding?: ReactiveValue<number>
  paddingHorizontal?: ReactiveValue<number>
  paddingVertical?: ReactiveValue<number>
  main?: ReactiveValue<'start' | 'center' | 'end' | 'space-between'>
  cross?: ReactiveValue<CrossAlignment>
  background?: ReactiveValue<UiColor>
  borderColor?: ReactiveValue<UiColor>
  borderWidth?: ReactiveValue<number>
  cornerRadius?: ReactiveValue<number>
  shadow?: ReactiveValue<boolean>
  /** Host-managed hover fill (semantic token or #rrggbb/#rrggbbaa); applies without a QuickJS round-trip. */
  hoverBackground?: ReactiveValue<string>
  /** Host-managed hover border color (semantic token or #rrggbb/#rrggbbaa); applies without a QuickJS round-trip. */
  hoverBorderColor?: ReactiveValue<string>
  /** Host-managed hover opacity in [0, 1]; applies without a QuickJS round-trip. */
  hoverOpacity?: ReactiveValue<number>
  /** Host-managed pressed fill (semantic token or #rrggbb/#rrggbbaa); applies without a QuickJS round-trip. */
  pressedBackground?: ReactiveValue<string>
  /** Host-managed pressed opacity in [0, 1]; applies without a QuickJS round-trip. */
  pressedOpacity?: ReactiveValue<number>
  /** Host-managed pointer cursor over this container. */
  cursor?: ReactiveValue<ContainerCursor>
  /** Omit dimensions to fit the parent. Explicit sizes are integer pixels. */
  width?: ReactiveValue<number>
  minWidth?: ReactiveValue<number>
  maxWidth?: ReactiveValue<number>
  height?: ReactiveValue<number>
  minHeight?: ReactiveValue<number>
  maxHeight?: ReactiveValue<number>
  widthViewport?: ReactiveValue<number>
  heightViewport?: ReactiveValue<number>
  grow?: ReactiveValue<number>
  shrink?: ReactiveValue<number>
  flexBasis?: ReactiveValue<number>
  onPress?: () => unknown
  onContextMenu?: (event: UiContextMenuEvent) => unknown
  children?: UiTree[]
}
export type ColumnProps = StackProps & { layout?: string }
export type RowProps = StackProps & { flexWrap?: ReactiveValue<boolean> }
export type GridProps = {
  /** Stable sibling identity within a column, row, or grid container. */
  key?: ReactiveValue<string>
  columns: ReactiveValue<number>
  gap?: ReactiveValue<number>
  padding?: ReactiveValue<number>
  cross?: ReactiveValue<CrossAlignment>
  minWidth?: ReactiveValue<number>
  minHeight?: ReactiveValue<number>
  grow?: ReactiveValue<number>
  children?: UiTree[]
}

export type TextProps = {
  key?: ReactiveValue<string>
  content: ReactiveValue<string>
  size?: ReactiveValue<number>
  weight?: ReactiveValue<number>
  /** Absolute line height in pixels. Omit for the theme default. */
  lineHeight?: ReactiveValue<number>
  color?: ReactiveValue<UiColor>
  mono?: ReactiveValue<boolean>
  align?: ReactiveValue<'start' | 'center' | 'end'>
  strikethrough?: ReactiveValue<boolean>
  maxLines?: ReactiveValue<number>
  whiteSpace?: ReactiveValue<TextWhiteSpace>
  ellipsis?: ReactiveValue<boolean>
}

export type ActionCardProps = {
  key?: ReactiveValue<string>
  title: string
  body?: string
  actions?: readonly { label: string; variant?: ButtonVariant; onPress: () => unknown }[]
}

export type NavigationItem = {
  /** Stable across selection, filtering and reordering. */
  readonly id: string
  readonly label: string
  readonly icon?: string
}

export type ShortcutDockProps = {
  key?: ReactiveValue<string>
  items: readonly NavigationItem[]
  onSelect: (id: string) => unknown
}

export type TabListProps = ShortcutDockProps & {
  selected?: string
  /** Displayed as supplied. Include a count here if useful. */
  heading?: string
  /** Up to three icon buttons beside the collapsible heading. Labels are also tooltips. */
  headingActions?: readonly { label: string; icon: string; onPress: () => unknown }[]
  emptyLabel?: string
  onClose?: (id: string) => unknown
  /** Move id to the position occupied by targetId before the move. */
  onReorder?: (id: string, targetId: string) => unknown
}

export interface DatePickerValue {
  /** Wall-clock calendar ISO date (`YYYY-MM-DD`) or date-time (`YYYY-MM-DDTHH:mm` when `includeTime` is true), preserved without timezone/DST shifting. */
  readonly date: string
  readonly year: number
  readonly month: number
  readonly day: number
  /** Logseq journal day integer (`YYYYMMDD`). */
  readonly dayInt: number
  readonly hour?: number
  readonly minute?: number
}

export interface DatePickerProps {
  /** Initial/selected wall-clock calendar date (`YYYY-MM-DD`, or `YYYY-MM-DDTHH:mm` when `includeTime` is true, years `1000..9999`), or `null` when unset. */
  value?: string | null | StateRef<string> | StateRef<string | null>
  /** Include hour/minute controls alongside the calendar grid. Defaults to `false`. */
  includeTime?: ReactiveValue<boolean>
  onPick: (value: DatePickerValue) => unknown
  onClear?: () => unknown
}

export type SelectOption = {
  /** Unique nonempty option identifier (at most 256 UTF-8 bytes). */
  readonly value: string
  readonly label: string
  /** Optional lowercase app icon name (e.g. 'flag'). */
  readonly icon?: string
  readonly disabled?: boolean
}

export type SelectProps = {
  /** Selected option value, or null when unset. */
  value?: string | null | StateRef<string> | StateRef<string | null>
  placeholder?: ReactiveValue<string>
  label?: ReactiveValue<string>
  disabled?: ReactiveValue<boolean>
  options: readonly SelectOption[]
  onChange: (event: { readonly value: string }) => unknown
}

export type PopoverSide = 'above' | 'below' | 'left' | 'right'
export type PopoverAlign = 'start' | 'center' | 'end'

export type PopoverProps = {
  open: ReactiveValue<boolean>
  /** Preferred side relative to the trigger (default 'below'). */
  side?: ReactiveValue<PopoverSide>
  /** Cross-axis alignment relative to the trigger (default 'start'). */
  align?: ReactiveValue<PopoverAlign>
  /** Gap in logical pixels from the trigger edge (0..64, default 4). */
  offset?: ReactiveValue<number>
  trigger: UiTree
  content: UiTree
  onDismiss: () => unknown
}

export type SplitCommonProps = {
  /** Gap in logical pixels between panes (0..64, default 4). */
  gap?: ReactiveValue<number>
  label?: ReactiveValue<string>
  first: UiTree
  second: UiTree
}

export type SplitFractionProps = SplitCommonProps & {
  /** First pane share of available width (0.05..0.95, default 0.5). Mutually exclusive with firstWidth. */
  fraction?: ReactiveValue<number>
  firstWidth?: never
  onResize?: (event: { readonly fraction: number }) => unknown
}

export type SplitFirstWidthProps = SplitCommonProps & {
  /** First pane fixed width in integer logical pixels (40..4096). Mutually exclusive with fraction. */
  firstWidth: ReactiveValue<number>
  fraction?: never
  onResize?: (event: { readonly firstWidth: number }) => unknown
}

export type SplitProps = SplitFractionProps | SplitFirstWidthProps

export type UiTree = { readonly type: string; readonly [key: string]: unknown }
export type UiCanvasChild = {
  readonly type: 'node' | 'path' | 'layer'
  readonly [key: string]: unknown
}
export type UiPathCommand =
  | { readonly type: 'move'; readonly x: number; readonly y: number }
  | { readonly type: 'line'; readonly x: number; readonly y: number }
  | {
      readonly type: 'cubic'
      readonly x1: number
      readonly y1: number
      readonly x2: number
      readonly y2: number
      readonly x: number
      readonly y: number
    }
  | { readonly type: 'close' }
export type UiPaintShape =
  | {
      readonly type: 'circle'
      readonly cx: number
      readonly cy: number
      readonly r: number
      readonly fill?: string
      readonly stroke?: string
      readonly strokeWidth?: number
    }
  | {
      readonly type: 'rect'
      readonly x: number
      readonly y: number
      readonly width: number
      readonly height: number
      readonly radius?: number
      readonly fill?: string
      readonly stroke?: string
      readonly strokeWidth?: number
    }
  | {
      readonly type: 'line'
      readonly x1: number
      readonly y1: number
      readonly x2: number
      readonly y2: number
      readonly stroke: string
      readonly strokeWidth?: number
    }
  | {
      readonly type: 'path'
      readonly commands: readonly UiPathCommand[]
      readonly fill?: string
      readonly stroke?: string
      readonly strokeWidth?: number
    }
export interface UiCanvasLayerProps {
  readonly key: ReactiveValue<string>
  readonly shapes: ReactiveValue<readonly UiPaintShape[]>
  readonly x?: ReactiveValue<number>
  readonly y?: ReactiveValue<number>
}

export class PluginError extends Error {
  constructor(readonly code: ErrorCode, detail?: string) {
    super(detail ? code + ': ' + detail : code)
    this.name = 'PluginError'
  }
}

const errorCodes = new Set<ErrorCode>([
  'Invalid_request',
  'Unsupported',
  'Permission_denied',
  'Stale_context',
  'Cancelled',
  'Resource_limit',
  'Runtime_failure',
])

function failure(code: ErrorCode): never {
  throw new PluginError(code)
}

function bytes(text: string): number {
  let total = 0
  for (const char of text) {
    const code = char.codePointAt(0)!
    if (code >= 0xd800 && code <= 0xdfff) failure('Invalid_request')
    total += code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4
  }
  return total
}

function data(value: unknown): Data {
  let nodes = 0
  let size = 0
  const ancestors = new Set<object>()
  function string(text: string): string {
    const count = bytes(text)
    size += count
    if (count > 32768 || size > 65536) failure('Resource_limit')
    return text
  }
  function visit(item: unknown, depth: number): Data {
    if (++nodes > 4096 || depth > 16 || (size += 16) > 65536) {
      failure('Resource_limit')
    }
    if (item === null) return null
    if (typeof item === 'boolean') return item
    if (typeof item === 'string') return string(item)
    if (typeof item === 'number') {
      if (!Number.isFinite(item)) failure('Invalid_request')
      return item
    }
    if (typeof item !== 'object' || ancestors.has(item))
      failure('Invalid_request')
    const array = Array.isArray(item)
    const prototype = Object.getPrototypeOf(item)
    if (
      array
        ? prototype !== Array.prototype
        : prototype !== Object.prototype && prototype !== null
    ) {
      failure('Invalid_request')
    }
    ancestors.add(item)
    try {
      const descriptors = Object.getOwnPropertyDescriptors(item)
      if (Reflect.ownKeys(descriptors).some((key) => typeof key !== 'string')) {
        failure('Invalid_request')
      }
      if (array) {
        if (item.length > 4096) failure('Resource_limit')
        if (Object.keys(descriptors).length !== item.length + 1)
          failure('Invalid_request')
        return Array.from({ length: item.length }, (_, index) => {
          const descriptor = descriptors[String(index)]
          if (!descriptor || !('value' in descriptor))
            failure('Invalid_request')
          return visit(descriptor.value, depth + 1)
        })
      }
      const result: { [key: string]: Data } = Object.create(null)
      for (const key of Object.keys(descriptors)) {
        const descriptor = descriptors[key]
        if (!('value' in descriptor)) failure('Invalid_request')
        /* An explicitly undefined property is an omitted optional field, not
           a value: callers routinely forward `{ before: maybe }`. */
        if (descriptor.value === undefined) continue
        result[string(key)] = visit(descriptor.value, depth + 1)
      }
      return result
    } finally {
      ancestors.delete(item)
    }
  }
  return visit(value, 0)
}

function identity(value: Identity): Identity {
  if (typeof value === 'number') {
    if (!Number.isInteger(value) || value <= 0 || value > 2147483647)
      failure('Invalid_request')
    return value
  }
  if (typeof value === 'string') {
    data(value)
    if (!value.length) failure('Invalid_request')
    return value
  }
  const copy = data(value)
  if (
    !copy ||
    typeof copy !== 'object' ||
    Array.isArray(copy) ||
    Object.keys(copy).length !== 1 ||
    typeof copy.uuid !== 'string'
  ) {
    failure('Invalid_request')
  }
  return { uuid: copy.uuid }
}

function options(value?: { includeChildren?: boolean }): boolean {
  if (value === undefined) return false
  const copy = data(value)
  if (
    !copy ||
    typeof copy !== 'object' ||
    Array.isArray(copy) ||
    Object.keys(copy).some((key) => key !== 'includeChildren') ||
    ('includeChildren' in copy && typeof copy.includeChildren !== 'boolean')
  ) {
    failure('Invalid_request')
  }
  return copy.includeChildren === true
}

function propertyIdent(value: string): string {
  if (typeof value !== 'string') failure('Invalid_request')
  data(value)
  const key = value.startsWith(':') ? value.slice(1) : value
  if (!/^[^\u0000-\u0020\u007f:/]+\/[^\u0000-\u0020\u007f:/]+$/u.test(key)) {
    failure('Invalid_request')
  }
  return key
}

function surface<T extends object>(value: T): Readonly<T> {
  return new Proxy(Object.freeze(value), {
    get(target, key, receiver) {
      if (key === 'then') return undefined
      if (
        typeof key === 'string' &&
        !Object.prototype.hasOwnProperty.call(target, key)
      ) {
        failure('Unsupported')
      }
      return Reflect.get(target, key, receiver)
    },
  })
}

function headerSurface(
  headers: Record<string, string>
): Readonly<Record<string, string>> {
  return Object.freeze(Object.assign(Object.create(null), headers))
}

function insertionOptions(value: unknown): InsertBlockOptions {
  const copy = data(value === undefined ? {} : value)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  for (const [key, entry] of Object.entries(copy)) {
    if (['properties', 'schema'].includes(key))
      failure('Unsupported')
    if (key === 'customUUID') {
      if (
        typeof entry !== 'string' ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(
          entry
        )
      )
        failure('Invalid_request')
    } else if (
      !['before', 'sibling', 'start', 'end', 'autoOrderedList'].includes(key) ||
      typeof entry !== 'boolean'
    ) {
      failure('Invalid_request')
    }
  }
  if (
    (copy.start && copy.end) ||
    ((copy.before || copy.sibling) && (copy.start || copy.end))
  )
    failure('Invalid_request')
  return copy as InsertBlockOptions
}

function propertyValues(value: unknown, patch: true): PropertyPatch
function propertyValues(value: unknown, patch?: false): PropertySet
function propertyValues(value: unknown, patch = false): PropertyPatch {
  const copy = data(value)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  const entries = Object.entries(copy)
  if (entries.length > 32) failure('Resource_limit')
  for (const [key, value] of entries) {
    propertyRef(key)
    if (value === null) {
      if (!patch) failure('Invalid_request')
    } else if (
      typeof value !== 'string' &&
      typeof value !== 'number' &&
      typeof value !== 'boolean'
    ) {
      failure('Unsupported')
    }
  }
  return Object.fromEntries(entries) as PropertyPatch
}

function batchOptions(value: unknown): BatchInsertOptions {
  const copy = data(value)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  for (const [key, value] of Object.entries(copy)) {
    if (key === 'uuid' || key === 'customUUID') failure('Unsupported')
    if (
      !['before', 'sibling', 'keepUUID'].includes(key) ||
      typeof value !== 'boolean'
    )
      failure('Invalid_request')
    if (key === 'keepUUID' && value) failure('Unsupported')
  }
  return { before: copy.before === true, sibling: copy.sibling === true }
}

function batchBlocks(value: unknown): NormalizedBatchBlock[] {
  const copy = data(value)
  let count = 0,
    assignments = 0
  const node = (value: Data): NormalizedBatchBlock => {
    if (++count > 32) failure('Resource_limit')
    if (!value || typeof value !== 'object' || Array.isArray(value))
      failure('Invalid_request')
    for (const key of Object.keys(value)) {
      if (key === 'uuid' || key === 'customUUID') failure('Unsupported')
      if (!['content', 'properties', 'children'].includes(key))
        failure('Invalid_request')
    }
    if (typeof value.content !== 'string') failure('Invalid_request')
    const properties = propertyValues(
      'properties' in value ? value.properties : {}
    )
    assignments += Object.keys(properties).length
    if (assignments > 32) failure('Resource_limit')
    if ('children' in value && !Array.isArray(value.children))
      failure('Invalid_request')
    return {
      content: content(value.content),
      properties,
      children: Array.isArray(value.children) ? value.children.map(node) : [],
    }
  }
  return (Array.isArray(copy) ? copy : [copy]).map(node)
}

function pageInsertOptions(value: unknown): PropertySet {
  const copy = data(value)
  if (
    !copy ||
    typeof copy !== 'object' ||
    Array.isArray(copy) ||
    Object.keys(copy).some((key) => key !== 'properties')
  )
    failure('Invalid_request')
  return propertyValues('properties' in copy ? copy.properties : {})
}

function propertyKey(value: string): string {
  if (
    typeof value !== 'string' ||
    !value.length ||
    !/^[a-zA-Z0-9_-]+$/.test(value)
  )
    failure('Invalid_request')
  if (bytes(value) > 64) failure('Resource_limit')
  return value
}

function propertyRef(value: string): string {
  if (typeof value !== 'string') failure('Invalid_request')
  return value.includes('/') ? propertyIdent(value) : propertyKey(value)
}

function content(value: string): string {
  if (typeof value !== 'string') failure('Invalid_request')
  return data(value) as string
}

function emptyOptions(
  value: unknown,
  unsupported: string[],
  flags = false
): void {
  if (value === undefined) return
  const copy = data(value)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  for (const [key, entry] of Object.entries(copy)) {
    if (!unsupported.includes(key)) failure('Invalid_request')
    if (flags && typeof entry !== 'boolean') failure('Invalid_request')
    if (!flags || entry !== false) failure('Unsupported')
  }
}

function pluginInfo(value: PortablePluginInfo): Readonly<PortablePluginInfo> {
  const grants = value.grantedCapabilities
  if (!Array.isArray(grants)) failure('Unsupported')
  if (
    typeof value.id !== 'string' ||
    value.runtime !== 'quickjs' ||
    grants.length > capabilityNames.length ||
    grants.some((capability) => !capabilityNames.includes(capability)) ||
    new Set(grants).size !== grants.length
  ) {
    failure('Invalid_request')
  }
  const workspace = value.workspace
  if (workspace !== undefined && (
    !Number.isSafeInteger(workspace?.version) || workspace.version < 1 ||
    !Array.isArray(workspace.operations) ||
    workspace.operations.some(name => typeof name !== 'string') ||
    workspace.granted !== grants.includes('editor_command')
  )) failure('Invalid_request')
  return surface({
    workspace: workspace && Object.freeze({
      version: workspace.version, granted: workspace.granted,
      operations: Object.freeze([...workspace.operations]),
    }),
    id: value.id,
    runtime: value.runtime,
    grantedCapabilities: Object.freeze([...grants]),
  })
}

let activeHost: QuickjsHost | null = null
let info: PortablePluginInfo | null = null
let initialized = false
let activating = false
const pending = new Set<Promise<unknown>>()
const registrations: {
  callback?: (info: PortablePluginInfo) => unknown
  resolve(): void
  reject(error: unknown): void
}[] = []
const diagnostics: { level: LogLevel; text: string }[] = []
let diagnosticBytes = 0

function track<T>(task: Promise<T>): Promise<T> {
  pending.add(task)
  // Avoid recursively tracking the readiness observer itself.
  void Promise.prototype.then.call(
    task,
    () => pending.delete(task),
    () => pending.delete(task)
  )
  return task
}

class ReadyPromise<T> extends Promise<T> {
  then<TResult1 = T, TResult2 = never>(
    fulfilled?: ((value: T) => TResult1 | PromiseLike<TResult1>) | null,
    rejected?: ((reason: unknown) => TResult2 | PromiseLike<TResult2>) | null
  ): Promise<TResult1 | TResult2> {
    return track(super.then(fulfilled, rejected))
  }
}

function call<T>(action: (host: QuickjsHost) => Promise<T>): Promise<T> {
  if (!activeHost) return Promise.reject(new PluginError('Invalid_request'))
  const task = action(activeHost).catch((error: unknown) => {
    if (typeof error === 'string' && errorCodes.has(error as ErrorCode)) {
      throw new PluginError(error as ErrorCode)
    }
    throw error
  })
  return track(task)
}

type ExternalModel = Record<string, (payload: string | null) => unknown>
type CommandContext = { pid: string; key: string; args: [string | null] }
const models = new Map<string, ExternalModel[string]>()

function subscribeModels() {
  return onHostEvent('external-model', ({ key, payload }) => {
    if (typeof key === 'string' && (typeof payload === 'string' || payload === null))
      return models.get(key)?.(payload)
  })
}

function provideModel(model: ExternalModel) {
  const first = !models.size
  for (const [key, handler] of Object.entries(model)) {
    if (typeof handler === 'function') models.set(key, handler)
  }
  if (first && models.size && initialized && !activating) void subscribeModels()
  return logseq
}

function ready(
  modelOrCallback?: ExternalModel | ((info: PortablePluginInfo) => unknown),
  callback?: (info: PortablePluginInfo) => unknown
): Promise<void> {
  if (typeof modelOrCallback === 'function') callback = modelOrCallback
  else if (modelOrCallback && typeof modelOrCallback === 'object')
    provideModel(modelOrCallback)
  else if (modelOrCallback !== undefined)
    return Promise.reject(new PluginError('Unsupported'))
  if (callback !== undefined && typeof callback !== 'function') {
    return Promise.reject(new PluginError('Unsupported'))
  }
  if (initialized) {
    return callback === undefined
      ? Promise.resolve()
      : Promise.reject(new PluginError('Unsupported'))
  }
  return new ReadyPromise((resolve, reject) =>
    registrations.push({ callback, resolve, reject })
  )
}

/* Console output is diagnostics, never a control path. A plugin that logs in a
   loop, logs a value too large for the bridge to carry, or logs malformed
   Unicode must not fail its own invocation — least of all retire the runtime
   through the terminal Resource_limit class. Overflow is dropped and reported
   to the host once, at flush time. */
const diagnosticEntryLimit = 32
const diagnosticByteLimit = 8192
/* Per-entry share, so one oversized value cannot starve the rest of the
   invocation's output. */
const diagnosticEntryByteLimit = 2048
let diagnosticDropped = 0

function diagnosticValue(value: unknown): string {
  if (value instanceof Error) {
    const message = Object.getOwnPropertyDescriptor(value, 'message')
    if (!message || !('value' in message) || typeof message.value !== 'string')
      return 'Error'
    return message.value
  }
  if (typeof value === 'string') return value
  try {
    return JSON.stringify(data(value))
  } catch (error) {
    if (error instanceof PluginError) return `<${error.code}>`
    throw error
  }
}

/* UTF-8 byte bound without splitting a code point; lone surrogates are dropped
   because the bridge rejects them outright. */
function diagnosticText(text: string, limit: number): string {
  let size = 0
  let out = ''
  for (const char of text) {
    const code = char.codePointAt(0)!
    if (code >= 0xd800 && code <= 0xdfff) continue
    const width = code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4
    if (size + width > limit) break
    out += char
    size += width
  }
  return out
}

function diagnostic(level: LogLevel, values: unknown[]): void {
  if (diagnostics.length >= diagnosticEntryLimit) {
    diagnosticDropped++
    return
  }
  const text = diagnosticText(
    values.map(diagnosticValue).join(' '),
    diagnosticEntryByteLimit
  )
  const size = bytes(text)
  if (diagnosticBytes + size > diagnosticByteLimit) {
    diagnosticDropped++
    return
  }
  diagnosticBytes += size
  diagnostics.push({ level, text })
}

function datascriptQuery<T = Data>(
  query: string,
  ...inputs: Data[]
): Promise<T> {
  if (typeof query !== 'string' || !query.length) failure('Invalid_request')
  const request = data({ query, inputs }) as { query: string; inputs: Data[] }
  return call((host) =>
    host.datascriptQuery(request.query, request.inputs)
  ) as Promise<T>
}

/* Legacy simple queries (the {{query ...}} language) are evaluated by the
   graph worker. Portable DB.q deliberately means raw DataScript, so this is
   the narrow compatibility capability for plugins whose source format is the
   simple-query DSL; it is not a general query expansion. The legacy pagination
   arguments (sourceBlockUuid, cursor, limit) are host-side graph state the
   portable boundary does not carry, so they are rejected instead of silently
   ignored. */
function querySimple<T = Data>(request: { text: string }): Promise<T | null> {
  const copy = data(request) as Record<string, unknown>
  if (!copy || typeof copy.text !== 'string' || !copy.text.length)
    failure('Invalid_request')
  for (const key of Object.keys(copy)) if (key !== 'text') failure('Unsupported')
  return call((host) => host.querySimple(copy as Data)) as Promise<T | null>
}

/* Event handler slots are keyed by tree path + prop name rather than
   closure identity: reactive view functions produce fresh closures on
   every run, so identity-keyed allocation would churn slots and defeat
   in-place updates. The stashed host callback is a stable trampoline
   that looks up the current handler for its slot key at event time. */
const uiHandlers = new Map<string, UiEventHandler>()
const uiSlots = new Map<string, Promise<number>>()
/* Keys of the last tree the host accepted for each surface. Only committed
   keys live here: a render allocates provisionally and a rejected render hands
   those slots back without disturbing the tree that is still visible. */
const surfaceSlots = new Map<string, Set<string>>()

/* Length-prefixed parts: declarative keys are plugin-controlled strings, so a
   separator-joined path could alias (`['a/b']` and `['a','b']`). */
function slotKey(path: string[]): string {
  let key = ''
  for (const part of path) key += `${part.length}:${part}`
  return key
}

function allocateUiCallback(fn: UiEventHandler): Promise<number> {
  return call((host) =>
    host.allocateCallback((current, args) =>
      withHost(current, async () => {
        await fn(args == null ? null : args)
        return []
      })
    )
  ).then((reply) => {
    if (
      !reply ||
      typeof reply !== 'object' ||
      typeof reply.slot !== 'number' ||
      !Number.isInteger(reply.slot) ||
      reply.slot < 1
    )
      failure('Invalid_request')
    return reply.slot
  })
}

/* Handler bindings are transactional: serialization collects them into
   a per-render pending map and the caller commits them only after the
   host accepts the tree. A rejected render therefore never rebinds the
   controls that are still visible. Slot keys are namespaced by surface
   key, so identical paths in different panels stay independent. */
function slotFor(
  path: string[],
  fn: UiEventHandler,
  pending: Map<string, UiEventHandler>
): Promise<number> {
  const key = slotKey(path)
  pending.set(key, fn)
  let slot = uiSlots.get(key)
  if (!slot) {
    slot = allocateUiCallback((args) => {
      const current = uiHandlers.get(key)
      if (current) return current(args) as never
    })
    uiSlots.set(key, slot)
  }
  return slot
}

/* Detach one handler key and return the slot allocation to hand back, or null
   when the key had none. */
function detachSlot(key: string): Promise<number> | null {
  uiHandlers.delete(key)
  const slot = uiSlots.get(key)
  if (!slot) return null
  uiSlots.delete(key)
  return slot
}

/* One bounded release request per render: replacing N controls must not issue
   N host calls, or a layout switch of 128 controls would exceed the host call
   budget and retire the runtime. The host reuses released slots, so the table
   stays bounded only if they come back. */
function releaseSlots(slots: Promise<number>[]): void {
  if (slots.length === 0) return
  void Promise.all(slots)
    .then((values) => call((host) => host.releaseCallbacks(values)))
    .catch((error: unknown) =>
      diagnostic('warn', [
        'released callback slots not returned to the host',
        error instanceof Error ? error : String(error),
      ])
    )
}

/* A render that never reached the host left its provisional slots bound to
   controls nothing points at. Committed keys belong to the visible tree and
   stay; everything allocated for the rejected render goes back. */
function rollbackHandlers(
  surface: string,
  pending: Map<string, UiEventHandler>
): void {
  const committed = surfaceSlots.get(surface)
  const released: Promise<number>[] = []
  for (const key of pending.keys()) {
    if (!committed || !committed.has(key)) {
      const slot = detachSlot(key)
      if (slot) released.push(slot)
    }
  }
  releaseSlots(released)
}

function commitHandlers(
  surface: string,
  pending: Map<string, UiEventHandler>
): void {
  const released: Promise<number>[] = []
  for (const key of [...(surfaceSlots.get(surface) ?? [])]) {
    if (!pending.has(key)) {
      const slot = detachSlot(key)
      if (slot) released.push(slot)
    }
  }
  for (const [key, fn] of pending) uiHandlers.set(key, fn)
  if (pending.size === 0) surfaceSlots.delete(surface)
  else surfaceSlots.set(surface, new Set(pending.keys()))
  releaseSlots(released)
}

// The host can queue edits while an earlier event publishes a new tree.
// Keep live fields addressable across updates, but never recycle a retired
// ID into a different control or a later mount.
type PaneActions = { actions: Map<number, UiEventHandler>; fields: Map<string, number> }
let nextPaneAction = 0

function validUiKey(value: unknown): value is string {
  if (typeof value !== 'string' || !value.length) return false
  if (bytes(value) > 128) return false
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i)
    if (code < 32 || code === 127) return false
  }
  return true
}

function checkUiKey(value: unknown, kind: string): void {
  if (value === undefined) return
  if (value !== null && typeof value === 'object' && stateRefs.has(value)) return
  if (!validUiKey(value)) {
    throw new PluginError(
      'Invalid_request',
      kind + '.key must be a nonempty string of at most 128 UTF-8 bytes without control characters'
    )
  }
}

function readUiValue(value: unknown, reads: Set<object>): unknown {
  if (!isStateRef(value)) return value
  const chain = new Set<object>()
  while (isStateRef(value)) {
    if (chain.has(value)) failure('Invalid_request')
    chain.add(value)
    reads.add(value)
    value = value.value
  }
  return value
}

const maxLayerShapes = 2048
const maxPathCommands = 256
const maxCanvasCoordinate = 1e6

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false
  const prototype = Object.getPrototypeOf(value)
  return prototype === Object.prototype || prototype === null
}

function unwrapStateRef(value: unknown, reads?: Set<object>): unknown {
  let current = value
  let steps = 0
  while (
    current !== null &&
    typeof current === 'object' &&
    stateRefs.has(current as object)
  ) {
    if (++steps > 16) failure('Resource_limit')
    reads?.add(current as object)
    current = (current as StateRef<unknown>).value
  }
  return current
}

function serializePathCommand(raw: unknown, reads?: Set<object>): Data {
  const value = unwrapStateRef(raw, reads)
  if (!isPlainRecord(value)) failure('Invalid_request')
  const kind = unwrapStateRef(value.type, reads)
  const coord = (key: string): number => {
    const n = unwrapStateRef(value[key], reads)
    if (typeof n !== 'number' || !Number.isFinite(n) || Math.abs(n) > maxCanvasCoordinate)
      failure('Invalid_request')
    return n
  }
  if (kind === 'move' || kind === 'line') {
    checkedKeys(value, ['type', 'x', 'y'])
    return Object.assign(Object.create(null), { type: kind, x: coord('x'), y: coord('y') })
  }
  if (kind === 'cubic') {
    checkedKeys(value, ['type', 'x1', 'y1', 'x2', 'y2', 'x', 'y'])
    return Object.assign(Object.create(null), {
      type: 'cubic',
      x1: coord('x1'),
      y1: coord('y1'),
      x2: coord('x2'),
      y2: coord('y2'),
      x: coord('x'),
      y: coord('y'),
    })
  }
  if (kind === 'close') {
    checkedKeys(value, ['type'])
    return Object.assign(Object.create(null), { type: 'close' })
  }
  failure('Invalid_request')
}

function serializePaintShape(raw: unknown, reads?: Set<object>): Data {
  const shape = unwrapStateRef(raw, reads)
  if (!isPlainRecord(shape)) failure('Invalid_request')
  const kind = unwrapStateRef(shape.type, reads)
  const coord = (key: string): number => {
    const n = unwrapStateRef(shape[key], reads)
    if (typeof n !== 'number' || !Number.isFinite(n) || Math.abs(n) > maxCanvasCoordinate)
      failure('Invalid_request')
    return n
  }
  const positive = (key: string): number => {
    const n = unwrapStateRef(shape[key], reads)
    if (typeof n !== 'number' || !Number.isFinite(n) || n <= 0 || n > maxCanvasCoordinate)
      failure('Invalid_request')
    return n
  }
  const optionalColor = (key: string): string | undefined => {
    const v = unwrapStateRef(shape[key], reads)
    if (v === undefined) return undefined
    if (typeof v !== 'string' || !isValidUiColor(v)) failure('Invalid_request')
    return v
  }
  const optionalStrokeWidth = (): number | undefined => {
    const v = unwrapStateRef(shape.strokeWidth, reads)
    if (v === undefined) return undefined
    if (typeof v !== 'number' || !Number.isFinite(v) || v <= 0 || v > 64)
      failure('Invalid_request')
    return v
  }
  const assignPaint = (out: { [key: string]: Data }, fill: string | undefined, stroke: string | undefined, strokeWidth: number | undefined): Data => {
    if (fill === undefined && stroke === undefined) failure('Invalid_request')
    if (fill !== undefined) out.fill = fill
    if (stroke !== undefined) out.stroke = stroke
    if (strokeWidth !== undefined) out.strokeWidth = strokeWidth
    return out
  }
  if (kind === 'circle') {
    checkedKeys(shape, ['type', 'cx', 'cy', 'r', 'fill', 'stroke', 'strokeWidth'])
    const out: { [key: string]: Data } = Object.assign(Object.create(null), {
      type: 'circle',
      cx: coord('cx'),
      cy: coord('cy'),
      r: positive('r'),
    })
    return assignPaint(out, optionalColor('fill'), optionalColor('stroke'), optionalStrokeWidth())
  }
  if (kind === 'rect') {
    checkedKeys(shape, ['type', 'x', 'y', 'width', 'height', 'radius', 'fill', 'stroke', 'strokeWidth'])
    const out: { [key: string]: Data } = Object.assign(Object.create(null), {
      type: 'rect',
      x: coord('x'),
      y: coord('y'),
      width: positive('width'),
      height: positive('height'),
    })
    const radius = unwrapStateRef(shape.radius, reads)
    if (radius !== undefined) {
      if (typeof radius !== 'number' || !Number.isFinite(radius) || radius < 0 || radius > maxCanvasCoordinate)
        failure('Invalid_request')
      out.radius = radius
    }
    return assignPaint(out, optionalColor('fill'), optionalColor('stroke'), optionalStrokeWidth())
  }
  if (kind === 'line') {
    checkedKeys(shape, ['type', 'x1', 'y1', 'x2', 'y2', 'stroke', 'strokeWidth'])
    const stroke = optionalColor('stroke')
    if (stroke === undefined) failure('Invalid_request')
    const out: { [key: string]: Data } = Object.assign(Object.create(null), {
      type: 'line',
      x1: coord('x1'),
      y1: coord('y1'),
      x2: coord('x2'),
      y2: coord('y2'),
      stroke,
    })
    const strokeWidth = optionalStrokeWidth()
    if (strokeWidth !== undefined) out.strokeWidth = strokeWidth
    return out
  }
  if (kind === 'path') {
    checkedKeys(shape, ['type', 'commands', 'fill', 'stroke', 'strokeWidth'])
    const commands = unwrapStateRef(shape.commands, reads)
    if (!Array.isArray(commands) || commands.length === 0) failure('Invalid_request')
    if (commands.length > maxPathCommands) failure('Resource_limit')
    const serialized: Data[] = new Array(commands.length)
    for (let i = 0; i < commands.length; i++) serialized[i] = serializePathCommand(commands[i], reads)
    if ((serialized[0] as { type?: string }).type !== 'move') failure('Invalid_request')
    const out: { [key: string]: Data } = Object.assign(Object.create(null), {
      type: 'path',
      commands: serialized,
    })
    return assignPaint(out, optionalColor('fill'), optionalColor('stroke'), optionalStrokeWidth())
  }
  failure('Invalid_request')
}

function serializePaintShapes(raw: unknown, reads?: Set<object>): Data[] {
  const shapes = unwrapStateRef(raw, reads)
  if (!Array.isArray(shapes)) failure('Invalid_request')
  if (shapes.length > maxLayerShapes) failure('Resource_limit')
  const out: Data[] = new Array(shapes.length)
  for (let i = 0; i < shapes.length; i++) out[i] = serializePaintShape(shapes[i], reads)
  return out
}

// Wire JSON depth cap for serialized UI trees. Plugin_ui allows up to 64
// nested UI nodes; container nodes add 2 JSON levels ({ children: [...] }) and
// canvas nodes add 3 ({ children: [{ child }] }), plus leaf props and callback
// slots. Keeping this at 254 aligns with Plugin_protocol.ui_max_depth (256)
// once the outer [key, tree] tuple and { slot } callback wrapper are included,
// so valid 64-level UI trees are never prematurely blocked before Plugin_ui.
const uiTreeMaxDepth = 254

async function serializeUiTree(
  node: unknown,
  depth: number,
  path: string[],
  pending: Map<string, UiEventHandler> | PaneActions,
  reads: Set<object>,
  ancestors: Set<object> = new Set()
): Promise<Data> {
  if (depth > uiTreeMaxDepth) failure('Resource_limit')
  node = readUiValue(node, reads)
  if (typeof node === 'function') {
    if ('actions' in pending) {
      if (pending.actions.size >= 1024)
        throw new RangeError('A pane can have at most 1024 actions. Render fewer rows at once.')
      const key = slotKey(path)
      if (pending.fields.has(key)) throw new RangeError('Duplicate button actionKey in one surface.')
      const slot = panelBindings.get(path[0])?.pane?.fields.get(key) ?? ++nextPaneAction
      pending.fields.set(key, slot)
      pending.actions.set(slot, node as UiEventHandler)
      return { slot }
    }
    return { slot: await slotFor(path, node as UiEventHandler, pending) }
  }
  if (node === null || typeof node === 'boolean') return node as Data
  if (typeof node === 'string') {
    if (bytes(node) > 65536) failure('Resource_limit')
    return node
  }
  if (typeof node === 'number') {
    if (!Number.isFinite(node)) failure('Invalid_request')
    return node
  }
  if (Array.isArray(node)) {
    if (node.length > 512) failure('Resource_limit')
    if (ancestors.has(node)) failure('Invalid_request')
    ancestors.add(node)
    try {
      const out: Data[] = []
      const seenKeys = new Set<string>()
      for (let index = 0; index < node.length; index++) {
        const item = readUiValue(node[index], reads)
        let segment = String(index)
        if (item !== null && typeof item === 'object' && !Array.isArray(item)) {
          const props = item as UiProps
          if (typeof props.type === 'string' && props.key !== undefined) {
            const rawKey = readUiValue(props.key, reads)
            if (rawKey !== undefined) {
              if (!validUiKey(rawKey)) failure('Invalid_request')
              if (seenKeys.has(rawKey)) {
                throw new PluginError('Invalid_request', 'Duplicate sibling UI key: ' + rawKey)
              }
              seenKeys.add(rawKey)
              segment = 'k:' + rawKey
            }
          }
        }
        out.push(await serializeUiTree(item, depth + 1, [...path, segment], pending, reads, ancestors))
      }
      return out
    } finally {
      ancestors.delete(node)
    }
  }
  if (typeof node === 'object') {
    const prototype = Object.getPrototypeOf(node)
    if (prototype !== Object.prototype && prototype !== null)
      failure('Invalid_request')
    if (ancestors.has(node as object)) failure('Invalid_request')
    ancestors.add(node as object)
    try {
      const out: { [key: string]: Data } = Object.create(null)
      const isLayer = (node as UiProps).type === 'layer'
      for (const key of Object.keys(node as object)) {
        if (bytes(key) > 128) failure('Resource_limit')
        /* Optional props authored as undefined are omitted, matching data(). */
        const value = (node as { [key: string]: unknown })[key]
        if (value === undefined) continue
        if (key === 'actionKey' && (node as UiProps).type === 'button') continue
        if (isLayer && key === 'shapes') {
          out[key] = serializePaintShapes(value, reads)
          continue
        }
        let child = [...path, key]
        // Only an explicit target can keep a press live across list edits.
        // Continuous input events retain their path.
        if (key === 'onPress') {
          const target = (node as UiProps).actionKey
          child = typeof target === 'string'
            ? [path[0], 'button', target]
            : [path[0], 'press', String(++nextPaneAction)]
        }
        const serialized = await serializeUiTree(
          value,
          depth + 1,
          child,
          pending,
          reads,
          ancestors
        )
        if (key === 'key' && typeof (node as UiProps).type === 'string' && !validUiKey(serialized)) {
          failure('Invalid_request')
        }
        out[key] = serialized
      }
      validateSerializedColors(out, path)
      return out
    } finally {
      ancestors.delete(node as object)
    }
  }
  failure('Invalid_request')
}

/* Reactive authoring layer: plugins declare state refs and bind panels
   to view functions once; any state write re-runs the affected views
   and pushes the serialized tree. The wire protocol is unchanged — the
   host still receives validated static trees. */
export interface StateRef<T> {
  value: T
}

type Binding = { build: () => unknown; reads: Set<object> | null; pane?: PaneActions }
const panelBindings = new Map<string, Binding>()
const dirtySurfaces = new Set<string>()
let currentReads: Set<object> | undefined
let revision = 0
const stateRefs = new WeakMap<object, number>()
let renderQueued = false

function scheduleRender(): void {
  // Writes outside a host invocation remain queued until the next turn.
  if (!activeHost || renderQueued || !dirtySurfaces.size) return
  renderQueued = true
  track(Promise.resolve().then(runRender))
}

/* Serialize and publish one surface tree. Bindings commit only after the host
   accepts the tree; a rejected render hands its provisional slots back, so
   initial, explicit and reactive updates share one cleanup path. */
async function publishTree(
  surface: string,
  build: () => unknown,
  reactive = false,
  dispatched = false
): Promise<void> {
  const pending = dispatched
    ? { actions: new Map<number, UiEventHandler>(), fields: new Map<string, number>() }
    : new Map<string, UiEventHandler>()
  const reads = new Set<object>()
  const started = revision
  try {
    let result: unknown
    currentReads = reads
    try {
      result = build()
    } finally {
      currentReads = undefined
    }
    // Reads after an await cannot be attributed to a single concurrent view.
    const asyncView = typeof (result as PromiseLike<unknown> | null)?.then === 'function'
    const tree = await serializeUiTree(await result, 0, [surface], pending, reads)
    await call((host) => host.setUiTree(surface, tree))
    if (!('actions' in pending)) commitHandlers(surface, pending)
    else if (!reactive) {
      const binding = panelBindings.get(surface)
      if (binding) binding.pane = pending
    }
    if (reactive) {
      const pane = 'actions' in pending ? pending : undefined
      panelBindings.set(surface, { build, reads: asyncView ? null : reads, pane })
      // A write can land before the first binding exists, or while the next
      // tree is switching to a previously unread state ref.
      if (revision !== started && (asyncView || [...reads].some(ref => stateRefs.get(ref)! > started))) {
        dirtySurfaces.add(surface)
        scheduleRender()
      }
    }
  } catch (error) {
    if (!('actions' in pending)) rollbackHandlers(surface, pending)
    // The native Resource_limit code retires the entire runtime. A rejected
    // view is recoverable and should leave its siblings running.
    if (error instanceof PluginError && error.code === 'Resource_limit')
      throw new RangeError('Surface tree exceeds the size or depth limit.')
    throw error
  }
}

/* One pass at a time, repeated until the tree stops changing. */
async function runRender(): Promise<void> {
  while (dirtySurfaces.size) {
    const key = dirtySurfaces.values().next().value!
    dirtySurfaces.delete(key)
    const binding = panelBindings.get(key)!
    try {
      await publishTree(key, binding.build, true, !!binding.pane)
    } catch (error) {
      // Keep the accepted tree. A later write can repair a failed branch.
      binding.reads = null
      diagnostic('error', [error instanceof Error ? error : String(error)])
    }
  }
  renderQueued = false
}


export function state<T>(initial: T): StateRef<T> {
  let current = initial
  const ref = {
    get value() {
      currentReads?.add(ref)
      return current
    },
    set value(next: T) {
      if (Object.is(next, current)) return
      current = next
      stateRefs.set(ref, ++revision)
      for (const [key, binding] of panelBindings) {
        if (!binding.reads || binding.reads.has(ref)) dirtySurfaces.add(key)
      }
      scheduleRender()
    },
  }
  stateRefs.set(ref, revision)
  return ref
}

function surfaceKey(value: string): string {
  if (typeof value !== 'string' || !/^[a-zA-Z0-9_.-]+$/.test(value))
    failure('Invalid_request')
  if (bytes(value) > 64) failure('Resource_limit')
  return value
}

/* Element constructors: typed factories for the declarative vocabulary.
   They fail fast on unknown props or wrong types at authoring time,
   instead of letting malformed trees travel to the host. Props accept
   StateRef values anywhere — the serializer unwraps them. */
type UiProps = Record<string, unknown>

function checkedKeys(props: UiProps, allowed: string[]): void {
  for (const key of Object.keys(props)) {
    if (!allowed.includes(key))
      throw new PluginError('Invalid_request', 'Unknown UI prop ' + key + '. Expected ' + allowed.join(', '))
  }
}

function frozenNode(kind: string, props: UiProps): UiTree {
  return Object.freeze({ type: kind, ...props }) as UiTree
}

const semanticColorSet: ReadonlySet<string> = new Set(SEMANTIC_COLORS)
const hexColorPattern = /^#([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/

function isValidUiColor(value: string): boolean {
  return value === 'transparent' || semanticColorSet.has(value) || hexColorPattern.test(value)
}

function checkUiColor(path: string, value: unknown, required = false): void {
  if (value === undefined) {
    if (required)
      throw new PluginError(
        'Invalid_request',
        path + ' must be a semantic color token, "transparent", or #RRGGBB/#RRGGBBAA hex color'
      )
    return
  }
  /* state refs unwrap at serialization time, so validate plain values here;
     resolved values are validated again during serialization and host-side */
  if (typeof value === 'object' && value !== null && stateRefs.has(value)) return
  if (typeof value !== 'string' || !isValidUiColor(value))
    throw new PluginError(
      'Invalid_request',
      path + ' must be a semantic color token, "transparent", or #RRGGBB/#RRGGBBAA hex color'
    )
}

function validateSerializedColors(out: { [key: string]: Data }, path: string[]): void {
  const kind = out.type
  if (kind === 'text') {
    if ('color' in out) checkUiColor('text.color', out.color)
  } else if (kind === 'column' || kind === 'row') {
    if ('background' in out) checkUiColor(kind + '.background', out.background)
    if ('borderColor' in out) checkUiColor(kind + '.borderColor', out.borderColor)
    for (const key of ['hoverBackground', 'hoverBorderColor', 'pressedBackground'])
      if (key in out) checkUiColor(kind + '.' + key, out[key])
  } else if (kind === 'canvas') {
    if ('background' in out) checkUiColor('canvas.background', out.background)
  } else if (kind === 'circle') {
    checkUiColor('circle.fill', out.fill, true)
    if ('stroke' in out) checkUiColor('circle.stroke', out.stroke)
  } else if (kind === 'path') {
    checkUiColor('path.stroke', out.stroke, true)
  } else if (kind === 'math') {
    if ('color' in out) checkUiColor('math.color', out.color)
  } else if (out.kind === 'text' && path.length >= 2 && path[path.length - 2] === 'runs') {
    if ('background' in out) checkUiColor('richText.runs.background', out.background)
  }
}

function isLeapYear(year: number): boolean {
  return (year % 4 === 0 && year % 100 !== 0) || year % 400 === 0
}

function daysInMonth(year: number, month: number): number {
  switch (month) {
    case 1:
    case 3:
    case 5:
    case 7:
    case 8:
    case 10:
    case 12:
      return 31
    case 4:
    case 6:
    case 9:
    case 11:
      return 30
    case 2:
      return isLeapYear(year) ? 29 : 28
    default:
      return 0
  }
}

function validDatePickerValue(value: string, includeTime: boolean): boolean {
  const match = includeTime
    ? /^(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2}))?$/.exec(value)
    : /^(\d{4})-(\d{2})-(\d{2})$/.exec(value)
  if (!match) return false
  const year = Number(match[1])
  const month = Number(match[2])
  const day = Number(match[3])
  if (year < 1000 || year > 9999 || month < 1 || month > 12) return false
  if (day < 1 || day > daysInMonth(year, month)) return false
  if (match[4] !== undefined) {
    const hour = Number(match[4])
    const minute = Number(match[5])
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return false
  }
  return true
}

function isStateRef(value: unknown): value is StateRef<unknown> {
  return typeof value === 'object' && value !== null && stateRefs.has(value)
}

const containerCursors = ['default', 'pointer', 'text'] as const
const crossAlignments = ['start', 'center', 'end', 'stretch'] as const
const textWhiteSpaces = ['normal', 'nowrap', 'pre-wrap'] as const

function validateOptionalInt(kind: string, key: string, value: unknown, min: number, max: number): void {
  if (value === undefined || isStateRef(value)) return
  if (typeof value !== 'number' || !Number.isInteger(value) || value < min || value > max)
    throw new TypeError(`${kind}.${key} must be an integer from ${min} to ${max}`)
}

function validateOptionalFloat(kind: string, key: string, value: unknown, min: number, max: number): void {
  if (value === undefined || isStateRef(value)) return
  if (typeof value !== 'number' || !Number.isFinite(value) || value < min || value > max)
    throw new TypeError(`${kind}.${key} must be a finite number from ${min} to ${max}`)
}

function validateOptionalCross(kind: string, value: unknown): void {
  if (value === undefined || isStateRef(value)) return
  if (typeof value !== 'string' || !crossAlignments.includes(value as CrossAlignment))
    throw new TypeError(`${kind}.cross must be one of ${crossAlignments.join(', ')}`)
}

const stackKeys = ['key', 'gap', 'padding', 'paddingHorizontal', 'paddingVertical', 'main', 'cross',
  'background', 'borderColor', 'borderWidth', 'cornerRadius', 'shadow',
  'hoverBackground', 'hoverBorderColor', 'hoverOpacity', 'pressedBackground', 'pressedOpacity', 'cursor',
  'width', 'minWidth', 'maxWidth', 'height', 'minHeight', 'maxHeight',
  'widthViewport', 'heightViewport', 'grow', 'shrink', 'flexBasis', 'onPress', 'onContextMenu', 'children']
const rowKeys = [...stackKeys, 'flexWrap']
const columnKeys = [...stackKeys, 'layout']

function isUiTree(value: unknown): value is UiTree {
  return (
    value !== null &&
    typeof value === 'object' &&
    !Array.isArray(value) &&
    typeof (value as { type?: unknown }).type === 'string'
  )
}

const popoverSides = ['above', 'below', 'left', 'right'] as const
const popoverAligns = ['start', 'center', 'end'] as const

function stack(kind: 'row' | 'column', props: ColumnProps | RowProps | UiTree[], children?: UiTree[]): UiTree {
  if (Array.isArray(props)) return frozenNode(kind, { children: props })
  checkedKeys(props, kind === 'row' ? rowKeys : columnKeys)
  checkUiColor(kind + '.background', props.background)
  checkUiColor(kind + '.borderColor', props.borderColor)
  const record = props as UiProps
  checkUiKey(record.key, kind)
  if (record.flexWrap !== undefined && typeof record.flexWrap !== 'boolean' && !isStateRef(record.flexWrap))
    throw new TypeError('row.flexWrap must be a boolean')
  if (props.onPress !== undefined && typeof props.onPress !== 'function')
    throw new TypeError(kind + '.onPress must be a function')
  if (props.onContextMenu !== undefined && typeof props.onContextMenu !== 'function')
    throw new TypeError(kind + '.onContextMenu must be a function')
  for (const key of ['hoverBackground', 'hoverBorderColor', 'pressedBackground'] as const) {
    const value = props[key]
    if (value === undefined || (typeof value === 'object' && value !== null && stateRefs.has(value))) continue
    if (typeof value !== 'string' || !isValidUiColor(value))
      throw new TypeError(kind + '.' + key + ' must be a semantic color token or #rrggbb/#rrggbbaa hex color')
  }
  for (const key of ['hoverOpacity', 'pressedOpacity'] as const) {
    const value = props[key]
    if (value === undefined || (typeof value === 'object' && value !== null && stateRefs.has(value))) continue
    if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 1)
      throw new TypeError(kind + '.' + key + ' must be a finite number from 0 to 1')
  }
  if (props.cursor !== undefined && !(typeof props.cursor === 'object' && props.cursor !== null && stateRefs.has(props.cursor))) {
    if (typeof props.cursor !== 'string' || !(containerCursors as readonly string[]).includes(props.cursor))
      throw new TypeError(kind + '.cursor must be one of ' + containerCursors.join(', '))
  }
  for (const key of ['width', 'maxWidth', 'height'] as const) {
    const value = record[key]
    if (value === undefined || isStateRef(value)) continue
    if (typeof value !== 'number' || !Number.isInteger(value) || value < 1 || value > 4096)
      throw new TypeError(kind + '.' + key + ' must be an integer from 1 to 4096. Omit it to fit the parent.')
  }
  for (const key of ['minWidth', 'minHeight', 'maxHeight', 'flexBasis'] as const) {
    validateOptionalInt(kind, key, record[key], 0, 4096)
  }
  validateOptionalFloat(kind, 'grow', record.grow, 0, 16)
  validateOptionalFloat(kind, 'shrink', record.shrink, 0, 16)
  validateOptionalCross(kind, record.cross)
  return frozenNode(kind, { ...record, children: children ?? record.children })
}

function navigation(kind: 'tab-list' | 'shortcut-dock', props: TabListProps): UiTree {
  const tabs = kind === 'tab-list'
  checkedKeys(props, tabs
    ? ['key', 'items', 'onSelect', 'selected', 'heading', 'headingActions', 'emptyLabel', 'onClose', 'onReorder']
    : ['key', 'items', 'onSelect'])
  checkUiKey(props.key, kind)
  if (!Array.isArray(props.items)) throw new TypeError(kind + '.items must be an array')
  if (props.items.length > 512) throw new PluginError('Resource_limit', kind + ' accepts at most 512 items')
  if (typeof props.onSelect !== 'function') throw new TypeError(kind + '.onSelect must be a function')
  for (const key of ['onClose', 'onReorder'] as const) {
    if (props[key] !== undefined && typeof props[key] !== 'function')
      throw new TypeError(kind + '.' + key + ' must be a function')
  }
  for (const key of ['selected', 'heading', 'emptyLabel'] as const) {
    if (props[key] !== undefined && typeof props[key] !== 'string')
      throw new TypeError(kind + '.' + key + ' must be a string')
  }
  if (props.headingActions !== undefined) {
    if (!props.heading || !Array.isArray(props.headingActions) || props.headingActions.length > 3)
      throw new TypeError('tab-list.headingActions requires a heading and at most three actions')
    for (const action of props.headingActions) {
      if (!action || typeof action.label !== 'string' || !action.label ||
          typeof action.icon !== 'string' || !/^[a-z0-9-]{1,64}$/.test(action.icon) ||
          typeof action.onPress !== 'function')
        throw new TypeError('A heading action requires a label, icon and onPress')
      checkedKeys(action, ['label', 'icon', 'onPress'])
    }
  }
  const ids = new Set<string>()
  const items = props.items.map((item, index) => {
    const path = kind + '.items[' + index + ']'
    if (!item || typeof item.id !== 'string' || !item.id || bytes(item.id) > 256 || ids.has(item.id))
      throw new TypeError(path + '.id must be a unique nonempty string of at most 256 bytes')
    const { id, label, icon } = item
    if (typeof label !== 'string' || !label) throw new TypeError(path + '.label must be a nonempty string')
    if (icon !== undefined && (typeof icon !== 'string' || !/^[a-z0-9-]{1,64}$/.test(icon)))
      throw new TypeError(path + '.icon must be a lowercase app icon name such as book-2')
    ids.add(id)
    return { id, label, icon }
  })
  const { onSelect, onClose, onReorder } = props
  return frozenNode(kind, {
    ...props, items,
    onSelect: ({ id }: { id: string }) => onSelect(id),
    onClose: onClose && (({ id }: { id: string }) => onClose(id)),
    onReorder: onReorder && (({ id, targetId }: { id: string; targetId: string }) => onReorder(id, targetId)),
  })
}

export const ui = surface({
  /** Use for a flashcard question and answer, or details of a selected result.
   * A single action is emphasized. Multiple actions share a two-column grid. */
  actionCard(props: ActionCardProps): UiTree {
    checkedKeys(props, ['key', 'title', 'body', 'actions'])
    checkUiKey(props.key, 'actionCard')
    const { key, title, body, actions = [] } = props
    if (typeof title !== 'string' || !title) throw new TypeError('actionCard.title must be a nonempty string')
    if (body !== undefined && typeof body !== 'string') throw new TypeError('actionCard.body must be a string')
    if (!Array.isArray(actions)) throw new TypeError('actionCard.actions must be an array')
    const children = [ui.text({ content: title, weight: 600 })]
    if (body) children.push(ui.text(body))
    if (actions.length) {
      const buttons = actions.map(({ label, variant, onPress }, i) => {
        if (typeof label !== 'string' || !label || typeof onPress !== 'function')
          throw new TypeError('actionCard.actions[' + i + '] requires a label and an onPress function')
        return ui.button({ label, onPress, variant: variant ?? (actions.length === 1 ? 'accent' : 'default') })
      })
      children.push(buttons.length === 1 ? buttons[0] : ui.grid({ columns: 2, gap: 6 }, buttons))
    }
    return ui.column(key !== undefined ? { key, gap: 12, padding: 8 } : { gap: 12, padding: 8 }, children)
  },
  shortcutDock(props: ShortcutDockProps): UiTree {
    return navigation('shortcut-dock', props)
  },
  /** Use for vertical tabs or selectable search results. Supply emptyLabel for no matches. */
  tabList(props: TabListProps): UiTree {
    return navigation('tab-list', props)
  },
  /** Root for registerSidebar views. Handles spacing and scrolling, including long results. */
  sidebar(props: { key?: ReactiveValue<string>; search?: UiTree; shortcuts?: UiTree; content: UiTree }): UiTree {
    checkedKeys(props, ['key', 'search', 'shortcuts', 'content'])
    checkUiKey(props.key, 'sidebar')
    if (!props.content) throw new TypeError('sidebar.content requires a UI node')
    const children = [props.search, props.shortcuts, props.content].filter(child => child !== undefined)
    const body = ui.column({ paddingHorizontal: 12, paddingVertical: 10, gap: 12 }, children)
    return props.key !== undefined ? ui.scroll(body, { key: props.key }) : ui.scroll(body)
  },
  text(props: string | TextProps): UiTree {
    if (typeof props === 'string') return frozenNode('text', { content: props })
    const record = props as UiProps
    checkedKeys(record, ['key', 'content', 'size', 'weight', 'lineHeight', 'color', 'mono', 'align',
      'strikethrough', 'maxLines', 'whiteSpace', 'ellipsis'])
    checkUiKey(record.key, 'text')
    if (record.strikethrough !== undefined && typeof record.strikethrough !== 'boolean' && !isStateRef(record.strikethrough))
      throw new TypeError('text.strikethrough must be a boolean')
    if (record.ellipsis !== undefined && typeof record.ellipsis !== 'boolean' && !isStateRef(record.ellipsis))
      throw new TypeError('text.ellipsis must be a boolean')
    validateOptionalInt('text', 'maxLines', record.maxLines, 1, 64)
    if (record.whiteSpace !== undefined && !isStateRef(record.whiteSpace) &&
        (typeof record.whiteSpace !== 'string' || !textWhiteSpaces.includes(record.whiteSpace as TextWhiteSpace)))
      throw new TypeError('text.whiteSpace must be one of ' + textWhiteSpaces.join(', '))
    checkUiColor('text.color', props.color)
    return frozenNode('text', record)
  },
  button(props: {
    key?: ReactiveValue<string>
    label: unknown
    onPress: UiEventHandler
    /** Focus this button when remounting after keyboard navigation in this pane. */
    navigationTarget?: boolean
    onNavigate?: (event: { key: string }) => unknown
    /** Unique within this surface. Combine the action name with its target ID. */
    actionKey?: string
    variant?: ButtonVariant | StateRef<ButtonVariant>
    icon?: unknown
    children?: unknown[]
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'label', 'onPress', 'onNavigate', 'navigationTarget', 'actionKey', 'variant', 'icon', 'children'])
    checkUiKey(props.key, 'button')
    if (props.navigationTarget !== undefined && typeof props.navigationTarget !== 'boolean') failure('Invalid_request')
    if (props.onNavigate !== undefined && typeof props.onNavigate !== 'function') failure('Invalid_request')
    if (props.actionKey !== undefined &&
        (typeof props.actionKey !== 'string' || !props.actionKey || bytes(props.actionKey) > 256))
      failure('Invalid_request')
    if (typeof props.onPress !== 'function') failure('Invalid_request')
    /* state refs unwrap at serialization time, so only validate plain
       strings here; resolved values are still validated host-side */
    if (
      typeof props.variant === 'string' &&
      !buttonVariants.includes(props.variant)
    )
      throw new PluginError('Invalid_request', 'button.variant must be one of ' + buttonVariants.join(', '))
    return frozenNode('button', props as UiProps)
  },
  searchField(props: {
    key?: ReactiveValue<string>
    value?: string | StateRef<string>
    placeholder?: string
    onChange: (event: { value: string }) => unknown
    onSubmit?: () => unknown
  }): UiTree {
    checkedKeys(props, ['key', 'value', 'placeholder', 'onChange', 'onSubmit'])
    checkUiKey(props.key, 'searchField')
    if (typeof props.onChange !== 'function') throw new TypeError('searchField.onChange must be a function')
    if (props.onSubmit !== undefined && typeof props.onSubmit !== 'function')
      throw new TypeError('searchField.onSubmit must be a function')
    return frozenNode('search-field', props)
  },
  input(props: {
    key?: ReactiveValue<string>
    value?: unknown
    placeholder?: unknown
    onChange: (event: { value: string }) => unknown
    onSubmit?: UiEventHandler
    /** Grow up to five lines. With onSubmit, Enter submits and Shift+Enter inserts a newline. */
    multiline?: boolean
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'value', 'placeholder', 'onChange', 'onSubmit', 'multiline'])
    checkUiKey(props.key, 'input')
    if (props.multiline !== undefined && typeof props.multiline !== 'boolean') failure('Invalid_request')
    if (typeof props.onChange !== 'function') failure('Invalid_request')
    return frozenNode('text-input', props as UiProps)
  },
  checkbox(props: {
    key?: ReactiveValue<string>
    checked?: unknown
    label: unknown
    onToggle: UiEventHandler
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'checked', 'label', 'onToggle'])
    checkUiKey(props.key, 'checkbox')
    if (typeof props.onToggle !== 'function') failure('Invalid_request')
    return frozenNode('checkbox', props as UiProps)
  },
  /** Host-native calendar and optional time picker. */
  datePicker(props: DatePickerProps): UiTree {
    if (!props || typeof props !== 'object' || Array.isArray(props))
      throw new PluginError('Invalid_request', 'datePicker requires a props object')
    checkedKeys(props as unknown as UiProps, ['value', 'includeTime', 'onPick', 'onClear'])
    if (typeof props.onPick !== 'function')
      throw new PluginError('Invalid_request', 'datePicker.onPick must be a function')
    if (props.onClear !== undefined && typeof props.onClear !== 'function')
      throw new PluginError('Invalid_request', 'datePicker.onClear must be a function')
    const includeTimeRef =
      typeof props.includeTime === 'object' &&
      props.includeTime !== null &&
      stateRefs.has(props.includeTime)
    if (
      props.includeTime !== undefined &&
      typeof props.includeTime !== 'boolean' &&
      !includeTimeRef
    )
      throw new PluginError('Invalid_request', 'datePicker.includeTime must be a boolean')
    const valueRef =
      typeof props.value === 'object' &&
      props.value !== null &&
      stateRefs.has(props.value)
    if (props.value !== undefined && props.value !== null && !valueRef) {
      if (typeof props.value !== 'string')
        throw new PluginError('Invalid_request', 'datePicker.value must be a string or null')
      const allowTime = includeTimeRef ? true : props.includeTime === true
      if (!validDatePickerValue(props.value, allowTime))
        throw new PluginError(
          'Invalid_request',
          allowTime
            ? 'datePicker.value must be a valid YYYY-MM-DD or YYYY-MM-DDTHH:mm'
            : 'datePicker.value must be a valid YYYY-MM-DD'
        )
    }
    return frozenNode('date-picker', props as unknown as UiProps)
  },
  /** Single-choice dropdown backed by the host select and anchored menu controls. */
  select(props: SelectProps): UiTree {
    checkedKeys(props as UiProps, ['value', 'placeholder', 'label', 'disabled', 'options', 'onChange'])
    if (typeof props.onChange !== 'function') failure('Invalid_request')
    if (
      props.value !== undefined &&
      props.value !== null &&
      typeof props.value !== 'string' &&
      !isStateRef(props.value)
    )
      failure('Invalid_request')
    if (
      props.placeholder !== undefined &&
      typeof props.placeholder !== 'string' &&
      !isStateRef(props.placeholder)
    )
      failure('Invalid_request')
    if (
      props.label !== undefined &&
      typeof props.label !== 'string' &&
      !isStateRef(props.label)
    )
      failure('Invalid_request')
    if (
      props.disabled !== undefined &&
      typeof props.disabled !== 'boolean' &&
      !isStateRef(props.disabled)
    )
      failure('Invalid_request')
    if (!Array.isArray(props.options)) failure('Invalid_request')
    if (props.options.length > 256)
      throw new PluginError('Resource_limit', 'select accepts at most 256 options')
    const seen = new Set<string>()
    const options = props.options.map((option, index) => {
      const path = 'select.options[' + index + ']'
      if (!option || typeof option !== 'object' || Array.isArray(option))
        failure('Invalid_request')
      checkedKeys(option as UiProps, ['value', 'label', 'icon', 'disabled'])
      const { value, label, icon, disabled } = option
      if (typeof value !== 'string' || !value || bytes(value) > 256 || seen.has(value))
        throw new PluginError('Invalid_request', path + '.value must be a unique nonempty string of at most 256 bytes')
      if (typeof label !== 'string' || !label)
        throw new PluginError('Invalid_request', path + '.label must be a nonempty string')
      if (icon !== undefined && (typeof icon !== 'string' || !/^[a-z0-9-]{1,64}$/.test(icon)))
        throw new PluginError('Invalid_request', path + '.icon must be a lowercase app icon name')
      if (disabled !== undefined && typeof disabled !== 'boolean')
        throw new PluginError('Invalid_request', path + '.disabled must be a boolean')
      seen.add(value)
      const normalized: Record<string, unknown> = { value, label }
      if (icon !== undefined) normalized.icon = icon
      if (disabled !== undefined) normalized.disabled = disabled
      return Object.freeze(normalized)
    })
    return frozenNode('select', { ...(props as UiProps), options })
  },
  /** Pane-local floating overlay anchored to its trigger without remounting the trigger on toggle. */
  popover(props: PopoverProps): UiTree {
    checkedKeys(props as UiProps, ['open', 'side', 'align', 'offset', 'trigger', 'content', 'onDismiss'])
    if (typeof props.open !== 'boolean' && !isStateRef(props.open))
      failure('Invalid_request')
    if (
      props.side !== undefined &&
      !isStateRef(props.side) &&
      (typeof props.side !== 'string' || !(popoverSides as readonly string[]).includes(props.side))
    )
      failure('Invalid_request')
    if (
      props.align !== undefined &&
      !isStateRef(props.align) &&
      (typeof props.align !== 'string' || !(popoverAligns as readonly string[]).includes(props.align))
    )
      failure('Invalid_request')
    if (
      props.offset !== undefined &&
      !isStateRef(props.offset) &&
      (typeof props.offset !== 'number' || !Number.isFinite(props.offset) || props.offset < 0 || props.offset > 64)
    )
      failure('Invalid_request')
    if (!isUiTree(props.trigger) || !isUiTree(props.content))
      failure('Invalid_request')
    if (typeof props.onDismiss !== 'function') failure('Invalid_request')
    return frozenNode('popover', props as UiProps)
  },
  /** Resizable two-pane split container sized by either fraction (0.05..0.95) or firstWidth (40..4096 px). */
  split(props: SplitProps): UiTree {
    checkedKeys(props as UiProps, ['fraction', 'firstWidth', 'gap', 'label', 'first', 'second', 'onResize'])
    const raw = props as UiProps
    if (raw.fraction !== undefined && raw.firstWidth !== undefined)
      throw new PluginError('Invalid_request', 'split.fraction and split.firstWidth are mutually exclusive')
    if (
      raw.fraction !== undefined &&
      !isStateRef(raw.fraction) &&
      (typeof raw.fraction !== 'number' || !Number.isFinite(raw.fraction) || raw.fraction < 0.05 || raw.fraction > 0.95)
    )
      failure('Invalid_request')
    if (
      raw.firstWidth !== undefined &&
      !isStateRef(raw.firstWidth) &&
      (typeof raw.firstWidth !== 'number' || !Number.isInteger(raw.firstWidth) || raw.firstWidth < 40 || raw.firstWidth > 4096)
    )
      failure('Invalid_request')
    if (
      raw.gap !== undefined &&
      !isStateRef(raw.gap) &&
      (typeof raw.gap !== 'number' || !Number.isInteger(raw.gap) || raw.gap < 0 || raw.gap > 64)
    )
      failure('Invalid_request')
    if (raw.label !== undefined && typeof raw.label !== 'string' && !isStateRef(raw.label))
      failure('Invalid_request')
    if (!isUiTree(raw.first) || !isUiTree(raw.second))
      failure('Invalid_request')
    if (raw.onResize !== undefined && typeof raw.onResize !== 'function')
      failure('Invalid_request')
    return frozenNode('split', raw)
  },
  link(props: { key?: ReactiveValue<string>; label: unknown; url: unknown }): UiTree {
    checkedKeys(props as UiProps, ['key', 'label', 'url'])
    checkUiKey(props.key, 'link')
    return frozenNode('link', props as UiProps)
  },
  column(props: ColumnProps | UiTree[], children?: UiTree[]): UiTree {
    return stack('column', props, children)
  },
  row(props: RowProps | UiTree[], children?: UiTree[]): UiTree {
    return stack('row', props, children)
  },
  grid(props: GridProps | UiTree[], children?: UiTree[]): UiTree {
    if (Array.isArray(props)) return frozenNode('grid', { columns: 1, children: props })
    const record = props as UiProps
    checkedKeys(record, ['key', 'columns', 'gap', 'padding', 'cross', 'minWidth', 'minHeight', 'grow', 'children'])
    checkUiKey(record.key, 'grid')
    const columns = record.columns
    if (typeof columns !== 'number' && !isStateRef(columns))
      failure('Invalid_request')
    validateOptionalInt('grid', 'columns', columns, 1, 24)
    validateOptionalCross('grid', record.cross)
    validateOptionalInt('grid', 'minWidth', record.minWidth, 0, 4096)
    validateOptionalInt('grid', 'minHeight', record.minHeight, 0, 4096)
    validateOptionalFloat('grid', 'grow', record.grow, 0, 16)
    return frozenNode('grid', { ...record, children: children ?? record.children })
  },
  /* host-painted vector circle primitive for compact swatches and
     affordances. Geometry is logical pixels before canvas scaling. */
  circle(props: {
    key?: ReactiveValue<string>
    diameter: unknown
    fill: ReactiveValue<UiColor>
    stroke?: ReactiveValue<UiColor>
    strokeWidth?: unknown
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'diameter', 'fill', 'stroke', 'strokeWidth'])
    checkUiKey(props.key, 'circle')
    checkUiColor('circle.fill', props.fill, true)
    checkUiColor('circle.stroke', props.stroke)
    return frozenNode('circle', props as UiProps)
  },
  /* normalized 0..1 scalar input; callers map it into their own units. */
  slider(props: {
    key?: ReactiveValue<string>
    value: unknown
    label: unknown
    onChange: UiEventHandler
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'value', 'label', 'onChange'])
    checkUiKey(props.key, 'slider')
    if (typeof props.onChange !== 'function') failure('Invalid_request')
    return frozenNode('slider', props as UiProps)
  },
  /* first child is the layout base; later children float over it. Wrap
     floating children in ui.align to choose an edge or corner. */
  overlay(props: { key?: ReactiveValue<string>; alignment?: unknown; children?: unknown[] } | unknown[], children?: unknown[]): UiTree {
    if (Array.isArray(props)) return frozenNode('overlay', { children: props })
    checkedKeys(props as UiProps, ['key', 'alignment', 'children'])
    checkUiKey((props as UiProps).key, 'overlay')
    return frozenNode('overlay', { ...(props as UiProps), children: children ?? (props as UiProps).children })
  },
  align(props: { key?: ReactiveValue<string>; alignment: unknown; child: unknown }): UiTree {
    checkedKeys(props as UiProps, ['key', 'alignment', 'child'])
    checkUiKey(props.key, 'align')
    return frozenNode('align', props as UiProps)
  },
  /* pointer-enter/leave wrapper for hover-reveal chrome. The callback
     receives {hovered:boolean}; opacity is ordinary reactive tree data. */
  hoverable(props: {
    key?: ReactiveValue<string>
    child: unknown
    opacity?: unknown
    onHover: UiEventHandler
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'child', 'opacity', 'onHover'])
    checkUiKey(props.key, 'hoverable')
    if (typeof props.onHover !== 'function') failure('Invalid_request')
    return frozenNode('hoverable', props as UiProps)
  },
  /** Keep sibling controls mounted as content changes. An end-anchored viewport
   * follows new output until scrolled away. Change resetToken to return to the anchor. */
  viewport(child: unknown, props: { key?: ReactiveValue<string>; anchor: 'start' | 'end'; resetToken: number }): UiTree {
    checkedKeys(props, ['key', 'anchor', 'resetToken'])
    checkUiKey(props.key, 'viewport')
    const { key, anchor, resetToken } = props
    if ((anchor !== 'start' && anchor !== 'end') ||
        !Number.isInteger(resetToken) || resetToken < 0 || resetToken > 0x7fffffff)
      failure('Invalid_request')
    return frozenNode('scroll', key !== undefined ? { key, child, anchor, resetToken } : { child, anchor, resetToken })
  },
  scroll(
    child: unknown,
    orientation?:
      | 'vertical'
      | 'horizontal'
      | StateRef<'vertical' | 'horizontal'>
      | { orientation?: ReactiveValue<'vertical' | 'horizontal'>; key?: ReactiveValue<string> }
  ): UiTree {
    if (orientation === undefined) return frozenNode('scroll', { child })
    if (
      orientation === 'vertical' ||
      orientation === 'horizontal' ||
      (orientation !== null && typeof orientation === 'object' && stateRefs.has(orientation as object))
    )
      return frozenNode('scroll', { child, orientation })
    if (orientation !== null && typeof orientation === 'object' && !Array.isArray(orientation)) {
      const props = orientation as UiProps
      checkedKeys(props, ['orientation', 'key'])
      checkUiKey(props.key, 'scroll')
      const dir = props.orientation
      if (
        dir !== undefined &&
        dir !== 'vertical' &&
        dir !== 'horizontal' &&
        !(dir !== null && typeof dir === 'object' && stateRefs.has(dir as object))
      )
        failure('Invalid_request')
      return frozenNode('scroll', { child, ...props })
    }
    failure('Invalid_request')
  },
  divider(props?: { key?: ReactiveValue<string> }): UiTree {
    if (props === undefined) return frozenNode('divider', {})
    if (props === null || typeof props !== 'object' || Array.isArray(props)) failure('Invalid_request')
    checkedKeys(props as UiProps, ['key'])
    checkUiKey(props.key, 'divider')
    return frozenNode('divider', props as UiProps)
  },
  spacer(size?: unknown, props?: { key?: ReactiveValue<string> }): UiTree {
    if (props !== undefined) {
      if (props === null || typeof props !== 'object' || Array.isArray(props)) failure('Invalid_request')
      checkedKeys(props as UiProps, ['key'])
      checkUiKey(props.key, 'spacer')
      return frozenNode('spacer', size === undefined ? { ...(props as UiProps) } : { size, ...(props as UiProps) })
    }
    return frozenNode('spacer', size === undefined ? {} : { size })
  },
  progress(value: unknown, props?: { key?: ReactiveValue<string> }): UiTree {
    if (props !== undefined) {
      if (props === null || typeof props !== 'object' || Array.isArray(props)) failure('Invalid_request')
      checkedKeys(props as UiProps, ['key'])
      checkUiKey(props.key, 'progress')
      return frozenNode('progress', { value, ...(props as UiProps) })
    }
    return frozenNode('progress', { value })
  },
  /* drawing surface for positioned declarative content, typed connector
     paths, and batched vector paint layers. Children come from
     ui.positioned/ui.path/ui.paintLayer so vector geometry stays inside
     the canvas coordinate space. */
  canvas(
    props: {
      key?: ReactiveValue<string>
      children?: unknown[]
      background?: ReactiveValue<UiColor>
      offsetX?: unknown
      offsetY?: unknown
      scale?: unknown
      panEnabled?: boolean
      zoomEnabled?: boolean
      cursor?: unknown
      onPointer?: UiEventHandler
      onWheel?: UiEventHandler
      onViewport?: UiEventHandler
      onMeasure?: UiMeasureHandler
    } | unknown[],
    children?: unknown[]
  ): UiTree {
    if (Array.isArray(props)) return frozenNode('canvas', { children: props })
    checkedKeys(props as UiProps, ['key', 'children', 'background', 'offsetX', 'offsetY', 'scale', 'panEnabled', 'zoomEnabled', 'cursor', 'onPointer', 'onWheel', 'onViewport', 'onMeasure'])
    checkUiKey((props as UiProps).key, 'canvas')
    checkUiColor('canvas.background', props.background)
    if (
      (props.onViewport !== undefined && typeof props.onViewport !== 'function') ||
      (props.onPointer !== undefined && typeof props.onPointer !== 'function') ||
      (props.onWheel !== undefined && typeof props.onWheel !== 'function') ||
      (props.onMeasure !== undefined && typeof props.onMeasure !== 'function') ||
      (props.panEnabled !== undefined && typeof props.panEnabled !== 'boolean') ||
      (props.zoomEnabled !== undefined && typeof props.zoomEnabled !== 'boolean') ||
      /* state refs unwrap at serialization time, so only validate plain
         strings here; resolved values are still validated host-side */
      (typeof props.cursor === 'string' && props.cursor !== 'pencil')
    )
      failure('Invalid_request')
    return frozenNode('canvas', {
      ...(props as UiProps),
      children: children ?? (props as UiProps).children,
    })
  },
  positioned(props: {
    key: unknown
    x: unknown
    y: unknown
    measure?: boolean
    child: unknown
  }): UiCanvasChild {
    checkedKeys(props as UiProps, ['key', 'x', 'y', 'measure', 'child'])
    if (props.measure !== undefined && typeof props.measure !== 'boolean')
      failure('Invalid_request')
    return Object.freeze({ type: 'node', ...(props as UiProps) }) as UiCanvasChild
  },
  path(props: {
    key: unknown
    x: unknown
    y: unknown
    commands: readonly UiPathCommand[]
    stroke: ReactiveValue<UiColor>
    strokeWidth: unknown
  }): UiCanvasChild {
    checkedKeys(
      props as UiProps,
      ['key', 'x', 'y', 'commands', 'stroke', 'strokeWidth'])
    checkUiColor('path.stroke', props.stroke, true)
    return Object.freeze({ type: 'path', ...(props as UiProps) }) as UiCanvasChild
  },
  /* batched vector paint layer rendered as a single host paint node.
     Updating shapes, panning, or zooming updates paint ops in place
     without remounting. */
  paintLayer(props: UiCanvasLayerProps): UiCanvasChild {
    checkedKeys(props as unknown as UiProps, ['key', 'shapes', 'x', 'y'])
    const isRef = (v: unknown) => v !== null && typeof v === 'object' && stateRefs.has(v as object)
    if (!isRef(props.key)) {
      if (typeof props.key !== 'string' || !props.key || bytes(props.key) > 128)
        failure('Invalid_request')
    }
    for (const axis of ['x', 'y'] as const) {
      const value = props[axis]
      if (value !== undefined && !isRef(value)) {
        if (typeof value !== 'number' || !Number.isFinite(value) || Math.abs(value) > maxCanvasCoordinate)
          failure('Invalid_request')
      }
    }
    if (!isRef(props.shapes)) serializePaintShapes(props.shapes)
    return Object.freeze({ type: 'layer', ...(props as unknown as UiProps) }) as UiCanvasChild
  },
  /* raster/vector image. url is http(s), or asset:<path> for a file in
     the open graph's asset store (for example asset:photo.png). Dimension
     props are logical pixels before canvas scaling; min/max constraints
     mirror CSS image sizing while preserving the host's aspect handling. */
  image(props: {
    key?: ReactiveValue<string>
    url: unknown
    alt?: unknown
    width?: unknown
    height?: unknown
    minWidth?: unknown
    minHeight?: unknown
    maxWidth?: unknown
    maxHeight?: unknown
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'url', 'alt', 'width', 'height', 'minWidth', 'minHeight', 'maxWidth', 'maxHeight'])
    checkUiKey(props.key, 'image')
    return frozenNode('image', props as UiProps)
  },
  /* embedded remote audio/video playback. The host owns the platform
     player, controls and codec fallback; plugins supply only the media
     kind, URL and logical dimensions. */
  media(props: {
    key?: ReactiveValue<string>
    kind: unknown
    url: unknown
    width?: unknown
    height?: unknown
  }): UiTree {
    checkedKeys(props as UiProps, ['key', 'kind', 'url', 'width', 'height'])
    checkUiKey(props.key, 'media')
    if (props.kind !== 'audio' && props.kind !== 'video') failure('Invalid_request')
    return frozenNode('media', props as UiProps)
  },
  /* host-typeset KaTeX math. display=true uses displayMode; the host
     owns platform rendering and may fall back to source text. */
  math(props: { key?: ReactiveValue<string>; tex: unknown; display?: unknown; color?: ReactiveValue<UiColor>; fontSize?: unknown }): UiTree {
    checkedKeys(props as UiProps, ['key', 'tex', 'display', 'color', 'fontSize'])
    checkUiKey(props.key, 'math')
    checkUiColor('math.color', props.color)
    return frozenNode('math', props as UiProps)
  },
  /* Inline rich-text flow: mixed emphasis, internal/external links and
     inline images wrap as one paragraph-like flow. This is generic content
     vocabulary, unlike adjacent text/link nodes which are discrete blocks. */
  richText(props: { key?: ReactiveValue<string>; runs: readonly UiInlineRun[] } | readonly UiInlineRun[]): UiTree {
    const record = props as UiProps
    const runs = Array.isArray(props)
      ? props
      : (checkedKeys(record, ['key', 'runs']),
        checkUiKey(record.key, 'richText'),
        record.runs as readonly UiInlineRun[])
    if (Array.isArray(runs)) {
      for (const [index, run] of runs.entries()) {
        if (run && typeof run === 'object' && (run as UiProps).kind === 'text') {
          checkUiColor('richText.runs[' + index + '].background', (run as UiProps).background)
          const strike = (run as UiProps).strikethrough
          if (strike !== undefined && typeof strike !== 'boolean' && !isStateRef(strike))
            throw new TypeError('richText text run strikethrough must be a boolean')
        }
      }
    }
    if (Array.isArray(props)) return frozenNode('rich-text', { runs: props })
    return frozenNode('rich-text', record)
  },
  /* Generic drag vocabulary. dropTarget only registers geometry/identity;
     dragSource owns pointer capture and emits lifecycle edges carrying the
     source key, pointer coordinates, and the innermost target identity.
     Plugins compose these primitives for kanban reorder, palettes, resize
     handles, or any other drag interaction — the host has no domain model. */
  dropTarget(props: { key: unknown; group: unknown; child: unknown }): UiTree {
    checkedKeys(props as UiProps, ['key', 'group', 'child'])
    return frozenNode('drop-target', props as UiProps)
  },
  dragSource(props: {
    key: unknown
    group: unknown
    activationDelayMs?: unknown
    activationTolerancePx?: unknown
    child: unknown
    onDragStart?: (event: UiDragEvent) => unknown
    onDragOver?: (event: UiDragEvent) => unknown
    onDrop?: (event: UiDragEvent) => unknown
    onDragCancel?: (event: UiDragEvent) => unknown
  }): UiTree {
    checkedKeys(
      props as UiProps,
      ['key', 'group', 'activationDelayMs', 'activationTolerancePx', 'child', 'onDragStart', 'onDragOver', 'onDrop', 'onDragCancel'])
    for (const callback of [props.onDragStart, props.onDragOver, props.onDrop, props.onDragCancel]) {
      if (callback !== undefined && typeof callback !== 'function') failure('Invalid_request')
    }
    return frozenNode('drag-source', props as UiProps)
  },
  /* host-rendered outliner block embed: the host renders and edits the
     block with the sidebar machinery — plugins never reimplement block
     rendering */
  block(props: { key?: ReactiveValue<string>; uuid: unknown; editable?: unknown }): UiTree {
    checkedKeys(props as UiProps, ['key', 'uuid', 'editable'])
    checkUiKey(props.key, 'block')
    return frozenNode('block', props as UiProps)
  },
})

function registerChromeContribution(
  kind: 'toolbar' | 'shortcut' | 'command-palette' | 'block-context-menu',
  descriptor: { key: string; label: string; icon?: string; text?: string; flip?: boolean; binding?: string },
  handler: () => unknown
): Promise<void> {
  if (!activating) return Promise.reject(new PluginError('Unsupported'))
  if (typeof handler !== 'function') failure('Invalid_request')
  const copy = data(descriptor) as Record<string, unknown> | null
  if (
    !copy ||
    typeof copy.key !== 'string' ||
    typeof copy.label !== 'string' ||
    !copy.key.length ||
    !copy.label.length ||
    copy.key.length > 64 ||
    bytes(copy.label) > 128 ||
    !/^[a-zA-Z0-9_.-]+$/.test(copy.key)
  )
    failure('Invalid_request')
  if (kind === 'shortcut' && typeof copy.binding !== 'string')
    failure('Invalid_request')
  const wire: Record<string, unknown> = {
    kind,
    key: copy.key,
    label: copy.label,
  }
  if (typeof copy.icon === 'string') wire.icon = copy.icon
  if (typeof copy.text === 'string' && copy.text.length > 0) {
    if (bytes(copy.text) > 8) failure('Invalid_request')
    wire.text = copy.text
  }
  if (copy.flip === true) wire.flip = true
  if (typeof copy.binding === 'string') wire.binding = copy.binding
  return call((host) =>
    host.registerChrome(data(wire) as Data, (current: QuickjsHost, event?: unknown) =>
      withHost(current, async () => {
        /* Invocations that carry a payload (the block-context menu's
           context block UUID) hand it to the handler as the second
           callback argument; payload-free kinds leave it undefined. */
        await (handler as (event?: unknown) => unknown)(event)
        return []
      })
    )
  )
}

/* Navigation targets are typed intents: the host resolves journal
   titles, page identity, and routing policy. The date format is
   validated strictly so plugins cannot smuggle arbitrary titles through
   the journal kind. */
function navigationTarget(target: unknown): Record<string, unknown> {
  const copy = data(target)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  const kind = (copy as Record<string, unknown>).kind
  const keys = Object.keys(copy as object)
  if (kind === 'page') {
    const title = (copy as Record<string, unknown>).title
    const uuid = (copy as Record<string, unknown>).uuid
    if (typeof title === 'string' && title.length > 0 && keys.length === 2)
      return { kind, title }
    if (typeof uuid === 'string' && keys.length === 2) return { kind, uuid }
    failure('Invalid_request')
  }
  if (kind === 'block') {
    const uuid = (copy as Record<string, unknown>).uuid
    if (typeof uuid === 'string' && keys.length === 2) return { kind, uuid }
    failure('Invalid_request')
  }
  if (kind === 'journal') {
    const date = (copy as Record<string, unknown>).date
    if (
      typeof date === 'string' &&
      keys.length === 2 &&
      /^\d{4}-\d{2}-\d{2}$/.test(date)
    )
      return { kind, date }
    failure('Invalid_request')
  }
  failure('Invalid_request')
}

/* Event subscriptions multiplex user handlers over one host
   registration per kind: the host dedupes per plugin+kind, so repeated
   onXxx calls must not re-subscribe. Events are advisory edges — the
   payload is intentionally thin and plugins re-read the world. */
type EventKind = 'query' | 'workspace' | 'db' | 'settings' | 'theme' | 'graph' | 'key' | 'network' | 'channel' | 'link-hover' | 'macro-render' | 'external-model'
type HostEventHandler = (payload: Record<string, unknown>) => unknown
const eventSubscriptions = new Map<EventKind, { ready: Promise<void>; handlers: HostEventHandler[] }>()

function onHostEvent(kind: EventKind, handler: HostEventHandler): Promise<void> {
  if (typeof handler !== 'function') failure('Invalid_request')
  const existing = eventSubscriptions.get(kind)
  if (existing) {
    existing.handlers.push(handler)
    return existing.ready
  }
  const handlers = [handler]
  const ready = call(host =>
    host.subscribeEvent(kind, (current: QuickjsHost, args: Data) =>
      withHost(current, async () => {
        const payload = data(args) as Record<string, unknown>
        for (const fn of handlers) await fn(payload)
        return []
      })
    )
  ).catch((error: unknown) => {
    eventSubscriptions.delete(kind)
    throw error
  })
  eventSubscriptions.set(kind, { ready, handlers })
  return ready
}

// These host callbacks already multiplex their own listeners.
function ensureDispatcher(
  kind: 'channel' | 'network' | 'query' | 'workspace',
  dispatch: HostEventHandler
): Promise<void> {
  return eventSubscriptions.get(kind)?.ready ?? onHostEvent(kind, dispatch)
}

export interface ProcessHandlers {
  onStdout?: (chunk: string) => void
  onStderr?: (chunk: string) => void
  onExit?: (code: number) => void
  onError?: (error: Error) => void
}
export interface SocketHandlers {
  onOpen?: () => void
  onMessage: (data: Uint8Array | string) => void
  onClose?: () => void
  onError?: (error: Error) => void
}

// QuickJS has no browser base64 codec. Only binary frames use this encoding.
const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
function encodeFrame(frame: Uint8Array): string {
  if (frame.length > 24576) failure('Resource_limit')
  let out = ''
  for (let i = 0; i < frame.length; i += 3) {
    const n = (frame[i] << 16) | (frame[i + 1] << 8) | frame[i + 2]
    out += alphabet[n >>> 18] + alphabet[(n >>> 12) & 63] +
      (i + 1 < frame.length ? alphabet[(n >>> 6) & 63] : '=') +
      (i + 2 < frame.length ? alphabet[n & 63] : '=')
  }
  return out
}

function decodeFrame(text: string): Uint8Array {
  if (text.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(text)) failure('Invalid_request')
  const padding = text.endsWith('==') ? 2 : text.endsWith('=') ? 1 : 0
  const output = new Uint8Array(text.length / 4 * 3 - padding)
  let bits = 0, count = 0, next = 0
  for (let i = 0; i < text.length - padding; i++) {
    bits = (bits << 6) | alphabet.indexOf(text[i])
    count += 6
    if (count >= 8) {
      count -= 8
      output[next++] = bits >>> count
    }
  }
  return output
}

type ChannelEvent = Record<string, unknown>
const channels = new Map<number, (event: ChannelEvent) => unknown>()
async function openChannel(open: (host: QuickjsHost) => Promise<Data>, receive: (event: ChannelEvent) => unknown) {
  await ensureDispatcher('channel', event => {
    if (typeof event.channelId !== 'number') failure('Invalid_request')
    const handler = channels.get(event.channelId)
    if (event.type === 'exit' || event.type === 'error') channels.delete(event.channelId)
    return handler?.(event)
  })
  const response = data(await call(open))
  if (!response || typeof response !== 'object' || Array.isArray(response)) failure('Invalid_request')
  const id = response.channelId
  if (typeof id !== 'number' || !Number.isSafeInteger(id) || id === 0 || channels.has(id)) failure('Invalid_request')
  channels.set(id, receive)
  return {
    async write(payload: string | Uint8Array) {
      if (!channels.has(id)) failure('Cancelled')
      const binary = typeof payload !== 'string'
      if (binary && !(payload instanceof Uint8Array)) failure('Invalid_request')
      const frame = binary ? encodeFrame(payload) : payload
      if (bytes(frame) > 32768) failure('Resource_limit')
      await call(host => host.channelWrite(id, binary, frame))
    },
    async close() {
      if (channels.delete(id)) await call(host => host.channelClose(id))
    },
  }
}

function processArgs(command: string, args: readonly string[]) {
  if (typeof command !== 'string' || !/^[a-zA-Z0-9_-]{1,64}$/.test(command) ||
      !Array.isArray(args) || args.length > 64 ||
      args.some(arg => typeof arg !== 'string' || arg.includes('\0'))) failure('Invalid_request')
  return [...args]
}

const networkMethods = ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD']
const forbiddenNetworkHeaders = new Set([
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
  'proxy-authorization',
])

function networkRequest(value: unknown): Data {
  const copy = data(value)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  const input = copy as Record<string, unknown>
  for (const key of Object.keys(input)) {
    if (!['url', 'method', 'headers', 'body'].includes(key))
      failure('Invalid_request')
  }
  const authority =
    typeof input.url === 'string'
      ? /^https?:\/\/([^/?#]*)/i.exec(input.url)?.[1]
      : undefined
  if (
    typeof input.url !== 'string' ||
    authority === undefined ||
    authority.length === 0 ||
    !/^[A-Za-z0-9._:[\]-]+$/.test(authority)
  )
    failure('Invalid_request')
  if (bytes(input.url) > 2048) failure('Resource_limit')
  const method =
    input.method === undefined ? 'GET' : String(input.method).toUpperCase()
  if (!networkMethods.includes(method)) failure('Invalid_request')
  const headers: Record<string, string> = Object.create(null)
  if (input.headers !== undefined) {
    if (
      !input.headers ||
      typeof input.headers !== 'object' ||
      Array.isArray(input.headers)
    )
      failure('Invalid_request')
    const entries = Object.entries(input.headers as Record<string, unknown>)
    if (entries.length > 32) failure('Resource_limit')
    const seen = new Set<string>()
    for (const [name, headerValue] of entries) {
      if (
        !/^[!#$%&'*+.^_`|~0-9a-zA-Z-]+$/.test(name) ||
        bytes(name) > 64 ||
        typeof headerValue !== 'string' ||
        /[\u0000-\u001f\u007f]/.test(headerValue)
      )
        failure('Invalid_request')
      if (bytes(headerValue) > 2048) failure('Resource_limit')
      const lower = name.toLowerCase()
      if (forbiddenNetworkHeaders.has(lower) || seen.has(lower))
        failure('Invalid_request')
      seen.add(lower)
      headers[name] = headerValue
    }
  }
  if (input.body !== undefined) {
    if (typeof input.body !== 'string') failure('Invalid_request')
    if (bytes(input.body) > 24 * 1024) failure('Resource_limit')
  }
  const wire: Record<string, unknown> = { url: input.url, method, headers }
  if (typeof input.body === 'string') wire.body = input.body
  return data(wire)
}

function networkResponse(value: unknown): NetworkResponse {
  const copy = data(value)
  if (!copy || typeof copy !== 'object' || Array.isArray(copy))
    failure('Invalid_request')
  const input = copy as Record<string, unknown>
  if (
    typeof input.status !== 'number' ||
    !Number.isInteger(input.status) ||
    !input.headers ||
    typeof input.headers !== 'object' ||
    Array.isArray(input.headers) ||
    typeof input.body !== 'string'
  )
    failure('Invalid_request')
  return surface({
    status: input.status,
    headers: headerSurface(input.headers as Record<string, string>),
    body: input.body,
  })
}

type NetworkStreamHandlerCopy = {
  onResponse?: NetworkStreamHandlers['onResponse']
  onChunk?: NetworkStreamHandlers['onChunk']
  onDone?: NetworkStreamHandlers['onDone']
  onError?: NetworkStreamHandlers['onError']
}
const networkStreams = new Map<number, NetworkStreamHandlerCopy>()

function networkStreamHandlers(value: unknown): NetworkStreamHandlerCopy {
  if (value === undefined) return {}
  if (!value || typeof value !== 'object' || Array.isArray(value))
    failure('Invalid_request')
  const input = value as Record<string, unknown>
  const copy: NetworkStreamHandlerCopy = {}
  for (const key of Object.keys(input)) {
    if (!['onResponse', 'onChunk', 'onDone', 'onError'].includes(key))
      failure('Invalid_request')
    const handler = input[key]
    if (typeof handler !== 'function') failure('Invalid_request')
    if (key === 'onResponse')
      copy.onResponse = handler as NetworkStreamHandlers['onResponse']
    else if (key === 'onChunk')
      copy.onChunk = handler as NetworkStreamHandlers['onChunk']
    else if (key === 'onDone')
      copy.onDone = handler as NetworkStreamHandlers['onDone']
    else copy.onError = handler as NetworkStreamHandlers['onError']
  }
  return copy
}

async function dispatchNetworkStreamEvent(
  payload: Record<string, unknown>
): Promise<void> {
  const streamId = payload.streamId
  if (typeof streamId !== 'number' || !Number.isInteger(streamId)) return
  const handlers = networkStreams.get(streamId)
  if (!handlers) return
  const type = payload.type
  if (type === 'response' && handlers.onResponse) {
    await handlers.onResponse({
      status: typeof payload.status === 'number' ? payload.status : 0,
      headers: headerSurface(
        (payload.headers || {}) as Record<string, string>
      ),
    })
  } else if (type === 'chunk' && handlers.onChunk) {
    await handlers.onChunk(typeof payload.chunk === 'string' ? payload.chunk : '')
  } else if (type === 'done') {
    networkStreams.delete(streamId)
    if (handlers.onDone) await handlers.onDone({ truncated: payload.truncated === true })
  } else if (type === 'error') {
    networkStreams.delete(streamId)
    if (handlers.onError) {
      await handlers.onError({
        error:
          typeof payload.error === 'string'
            ? payload.error
            : 'network request failed',
      })
    }
  }
}

type SurfaceKind = 'popup' | 'pane' | 'sidebar' | 'sidebar-widget' | 'review-widget'

function surfaceDescriptor(
  descriptor: UiSurfaceDescriptor, kind: SurfaceKind
): UiSurfaceDescriptor {
  const copy = data(descriptor)
  const allowedKeys = kind === 'popup' ? ['key', 'title', 'width', 'height', 'chrome']
    : kind === 'pane' ? ['key', 'title', 'agentOpen'] : ['key', 'title']
  if (
    !copy ||
    typeof copy !== 'object' ||
    Array.isArray(copy) ||
    Object.keys(copy).some((key) => !allowedKeys.includes(key)) ||
    typeof copy.key !== 'string' ||
    typeof copy.title !== 'string' ||
    (copy.agentOpen !== undefined && typeof copy.agentOpen !== 'boolean') ||
    !/^[a-zA-Z0-9_.-]+$/.test(copy.key) ||
    !copy.title.length ||
    (copy.width !== undefined &&
      (typeof copy.width !== 'number' || copy.width <= 0 || copy.width > 1)) ||
    (copy.height !== undefined &&
      (typeof copy.height !== 'number' || copy.height <= 0 || copy.height > 1)) ||
    (copy.chrome !== undefined && copy.chrome !== 'framed' && copy.chrome !== 'frameless')
  )
    failure('Invalid_request')
  if (bytes(copy.key) > 64 || bytes(copy.title) > 128)
    failure('Resource_limit')
  const surface = { key: copy.key, title: copy.title, kind } as {
    key: string
    title: string
    kind: string
    width?: number
    height?: number
    chrome?: string
  }
  if (typeof copy.agentOpen === 'boolean') Object.assign(surface, { agentOpen: copy.agentOpen })
  if (typeof copy.width === 'number') surface.width = copy.width
  if (typeof copy.height === 'number') surface.height = copy.height
  if (typeof copy.chrome === 'string') surface.chrome = copy.chrome
  return surface as unknown as UiSurfaceDescriptor
}

async function registerSurface(
  descriptor: UiSurfaceDescriptor,
  view: () => unknown,
  kind: SurfaceKind
): Promise<void> {
  if (typeof view !== 'function')
    failure('Invalid_request')
  const surface = surfaceDescriptor(descriptor, kind)
  const key = surface.key
  const dispatched = info?.workspace?.operations.includes('UI.surfaceActions') ?? false
  const actionSlot = dispatched ? await allocateUiCallback(async event => {
    if (!event || typeof event !== 'object' || Array.isArray(event) ||
        event.key !== key || typeof event.action !== 'number') failure('Invalid_request')
    await panelBindings.get(key)?.pane?.actions.get(event.action)?.(event.args)
  }) : undefined
  try {
    const registration = actionSlot === undefined ? surface : { ...surface, actionSlot }
    await call(host => host.registerSurface(registration))
  } catch (error) {
    if (actionSlot !== undefined) releaseSlots([Promise.resolve(actionSlot)])
    throw error
  }
  await publishTree(key, view, true, dispatched)
}

async function registerPaneFactory(
  descriptor: PaneDescriptor,
  create: (instance: PaneInstance) => UiView
): Promise<void> {
  const surface = surfaceDescriptor(descriptor, 'pane')
  if (typeof create !== 'function') failure('Invalid_request')
  const dispatched = info?.workspace?.operations.includes('UI.paneFactory.v2') ?? false
  // The factory closure outlives its visible tree, subscriptions and handlers.
  const frames = info?.workspace?.operations.includes('UI.paneFactory.v3') ?? false
  const instances = new Map<string, {
    build: UiView
    scope: EffectScope
    update: (visible: boolean, frame?: Data) => void
  }>()
  const instanceSlot = await allocateUiCallback(async event => {
    if (!event || typeof event !== 'object' || Array.isArray(event) ||
        typeof event.key !== 'string' || !/^:[0-9]+$/.test(event.key)) failure('Invalid_request')
    const id = event.key
    const instance = instances.get(id)
    if (dispatched && typeof event.action === 'number') {
      if (instance && panelBindings.has(id)) {
        if (frames && event.action === 0) instance.update(true, event.args)
        else await panelBindings.get(id)?.pane?.actions.get(event.action)?.(event.args)
      }
      return
    }
    if (typeof event.opened !== 'boolean') failure('Invalid_request')
    const unmount = () => {
      panelBindings.delete(id)
      dirtySurfaces.delete(id)
      if (!dispatched) commitHandlers(id, new Map())
    }
    if (!event.opened) {
      unmount()
      instances.delete(id)
      if (instance) await instance.scope.closePane()
      return
    }
    const resume = typeof event.visible === 'boolean'
    if (resume) {
      if (!instance) return
      if (!event.visible) {
        unmount()
        instance.update(false)
        return
      }
    } else if (instance && panelBindings.has(id)) failure('Invalid_request')
    const scope = instance?.scope ?? new EffectScope(activationScope)
    try {
      let opening = instance
      if (!opening) {
        const listeners = new Set<(view: PaneView) => void>()
        let current: PaneView = { visible: true, focused: false, size: null }
        const build = create({
          effect: setup => scope.effect(setup),
          id,
          paneId: typeof event.paneId === 'string' ? event.paneId : undefined,
          onClose: dispose => { scope.effect(() => dispose) },
          onViewChange(listener) {
            if (!frames) failure('Unsupported')
            listener(current)
            listeners.add(listener)
            return () => { listeners.delete(listener) }
          },
        })
        if (typeof build !== 'function') failure('Invalid_request')
        opening = { build, scope, update(visible, frame) {
          if (frame && typeof frame === 'object' && !Array.isArray(frame) &&
              typeof frame.focused === 'boolean' && typeof frame.width === 'number' &&
              typeof frame.height === 'number') {
            current = { visible, focused: frame.focused, size: { width: frame.width, height: frame.height } }
          } else {
            if (visible === current.visible) return
            current = { visible, focused: false, size: null }
          }
          for (const listener of listeners) {
            try { listener(current) } catch (error) { diagnostic('error', [error]) }
          }
        } }
      } else opening.update(true)
      await publishTree(id, opening.build, true, dispatched)
      instances.set(id, opening)
    } catch (error) {
      // Retry a failed reveal with the original state and disposers.
      if (!instance) await scope.closePane()
      throw error
    }
  })
  try {
    const registration = { ...surface, instanceSlot, ...(dispatched ? { instanceVersion: frames ? 3 : 2 } : {}) }
    await call(host => host.registerSurface(registration))
  } catch (error) {
    releaseSlots([Promise.resolve(instanceSlot)])
    throw error
  }
}

function graphSchema<T>(method: string, ...args: unknown[]): Promise<T> {
  const request = data([method, ...args]) as Data[]
  return call((host) => host.graphSchema(request)) as Promise<T>
}

// The legacy DB hooks return synchronous disposers. A single host slot
// fans out to active listeners, including registrations made in one turn.
const dbListeners = new Set<(event: DBChange) => unknown>()
function subscribeDB(handler: (event: DBChange) => unknown): () => void {
  if (typeof handler !== 'function') failure('Invalid_request')
  if (!info?.grantedCapabilities.includes('graph_read') ||
      !info.grantedCapabilities.includes('db_query')) failure('Permission_denied')
  if (!eventSubscriptions.has('db')) {
    void onHostEvent('db', async (payload) => {
      for (const listener of [...dbListeners]) {
        if (dbListeners.has(listener)) await listener(payload as unknown as DBChange)
      }
    })
  }
  const listener = (event: DBChange) => handler(event)
  dbListeners.add(listener)
  return () => { dbListeners.delete(listener) }
}

export type QueryKey = string | number
export type QueryRow = [QueryKey, ...Data[]]
export interface QueryUpdate<Row extends QueryRow = QueryRow> {
  readonly revision: number
  readonly reset: boolean
  readonly rows: readonly Row[]
  readonly removed: readonly Row[0][]
  readonly order: readonly Row[0][] | null
}

let nextQuery = 0
const queryObservers = new Set<(reset: boolean) => Promise<void>>()

async function watchQuery<Row extends QueryRow = QueryRow>(
  options: { query: string; inputs?: Data[]; limit?: number },
  onChange: (update: QueryUpdate<Row>) => unknown
): Promise<() => Promise<void>> {
  const { query, limit = 64 } = options
  const inputs = data(options.inputs ?? [])
  if (!query || typeof query !== 'string' || !Array.isArray(inputs) ||
      !Number.isInteger(limit) || limit < 1 || limit > 128 || typeof onChange !== 'function')
    failure('Invalid_request')
  await ensureDispatcher('query', async event => {
    for (const notify of [...queryObservers]) {
      if (!queryObservers.has(notify)) continue
      try { await notify(event.reset === true) }
      catch (error) { diagnostic('error', [error]) }
    }
  })
  const id = ++nextQuery
  let revision = 0
  let disposed = false
  const refresh = async (reset: boolean) => {
    const delta = await call(host => host.queryWindow([id, reset ? 0 : revision, limit, query, inputs]))
    if (disposed || delta === null) return
    const update = delta as unknown as QueryUpdate<Row>
    await onChange(update)
    revision = update.revision
  }
  const stop = async () => {
    if (disposed) return
    disposed = true
    queryObservers.delete(refresh)
    await call(host => host.queryWindow([id]))
  }
  try {
    await refresh(true)
    queryObservers.add(refresh)
    return stop
  } catch (error) {
    await stop()
    throw error
  }
}

export interface WorkspacePane {
  readonly id: string
  readonly title?: string
  readonly focused: boolean
  readonly minimized: boolean
}
export interface WorkspaceSnapshot {
  readonly tabs: readonly {
    readonly id: string
    readonly active: boolean
    readonly panes: readonly WorkspacePane[]
  }[]
}

async function workspaceCommand(op: string, id: string, before = ''): Promise<void> {
  if (typeof id !== 'string' || !id || typeof before !== 'string') failure('Invalid_request')
  await call(host => host.workspace(op, id, before))
}

async function workspaceSnapshot(): Promise<WorkspaceSnapshot> {
  const result = await call(host => host.workspace('snapshot', '', ''))
  return result as unknown as WorkspaceSnapshot
}

const workspaceObservers = new Set<(snapshot: WorkspaceSnapshot) => unknown>()
async function observeWorkspace(fn: (snapshot: WorkspaceSnapshot) => unknown): Promise<() => void> {
  if (typeof fn !== 'function') failure('Invalid_request')
  await ensureDispatcher('workspace', async () => {
    if (!workspaceObservers.size) return
    const snapshot = await workspaceSnapshot()
    for (const observer of workspaceObservers) {
      try { await observer(snapshot) } catch (error) { diagnostic('error', [error]) }
    }
  })
  let previous: string | undefined
  const notify = async (snapshot: WorkspaceSnapshot) => {
    const key = JSON.stringify(snapshot)
    if (key === previous) return
    await fn(snapshot)
    previous = key
  }
  await notify(await workspaceSnapshot())
  workspaceObservers.add(notify)
  return () => { workspaceObservers.delete(notify) }
}

type Effect = () => () => void
type ServiceData = Record<string, Data>
type ServiceMethod = (input: ServiceData) => ServiceData | Promise<ServiceData>

class EffectScope {
  private readonly disposers = new Set<() => void>()
  private closed = false
  private readonly detach?: () => void

  constructor(parent?: EffectScope) {
    this.detach = parent?.effect(() => () => this.close())
  }

  effect(setup: Effect) {
    if (this.closed) failure('Cancelled')
    const release = setup()
    if (typeof release !== 'function') failure('Invalid_request')
    const dispose = () => {
      if (this.disposers.delete(dispose)) return release()
    }
    this.disposers.add(dispose)
    if (this.closed) dispose()
    return dispose
  }

  // Pane callbacks can finish asynchronous cleanup while their host is live.
  async closePane() {
    this.closed = true
    for (const dispose of [...this.disposers].reverse()) {
      try { await dispose() } catch (error) { diagnostic('error', [error]) }
    }
    this.detach?.()
  }

  close() {
    this.closed = true
    for (const dispose of [...this.disposers].reverse()) {
      try { dispose() } catch (error) { diagnostic('error', [error]) }
    }
  }
}

const activationScope = new EffectScope()

export const logseq = surface({
  effect: (setup: Effect) => activationScope.effect(setup),
  ready,
  provideModel,
  get baseInfo(): Readonly<PortablePluginInfo> {
    if (!info) failure('Invalid_request')
    return info
  },
  services: surface({
    async provide(service: string, major: number, methods: Record<string, ServiceMethod>) {
      if (!activating || !info || !Number.isInteger(major) || major < 1 || major > 65535 ||
          !/^[A-Za-z0-9_-]{1,64}$/.test(service) || !Object.keys(methods).length)
        failure('Invalid_request')
      const handlers = new Map<string, ServiceMethod>()
      for (const [method, handle] of Object.entries(methods)) {
        if (!/^[A-Za-z0-9_-]{1,64}$/.test(method) || typeof handle !== 'function')
          failure('Invalid_request')
        handlers.set([info.id, service, major, method].join('/'), handle)
      }
      await call(host => host.provideService([...handlers.keys()],
        (current: QuickjsHost, [name, input]: [string, ServiceData]) =>
          withHost(current, async () => {
            const handle = handlers.get(name)
            if (!handle) failure('Invalid_request')
            // The host rejects this untracked promise when it retires the call.
            return data(await Promise.race([current.serviceCancelled(), handle(data(input) as ServiceData)]))
          })))
    },
    async resolve(provider: string, service: string, major: number) {
      const valid = (name: string) => typeof name === 'string' && /^[a-zA-Z0-9_-]{1,64}$/.test(name)
      if (typeof provider !== 'string' || !/^[a-zA-Z0-9_.-]{1,128}$/.test(provider) || !valid(service) || !Number.isInteger(major) || major < 1 || major > 65535)
        failure('Invalid_request')
      return Object.freeze({
        async call(method: string, input: Record<string, Data>) {
          if (!valid(method)) failure('Invalid_request')
          const key = [provider, service, major, method].join('/')
          return data(await call(host => host.serviceCall(key, input)))
        },
      })
    },
  }),
  Workspace: surface({
    snapshot: workspaceSnapshot,
    /** Delivers an initial snapshot. Dispose when the owning view closes. */
    onChanged: observeWorkspace,
    activateTab: (id: string) => workspaceCommand('activateTab', id),
    closeTab: (id: string) => workspaceCommand('closeTab', id),
    moveTab: (id: string, before?: string) => workspaceCommand('moveTab', id, before),
    newTab: (activeTabId: string) => workspaceCommand('newTab', activeTabId),
    focusPane: (id: string) => workspaceCommand('focusPane', id),
    closePane: (id: string) => workspaceCommand('closePane', id),
    /** Open or focus a workspace pane registered by this plugin via `UI.pane`
     * or `UI.paneFactory`. Check `workspace?.operations.includes('Workspace.openPane')`
     * for host support. */
    openPane: (key: string) => workspaceCommand('openPane', surfaceKey(key)),
    split: (focusedPaneId: string) => workspaceCommand('split', focusedPaneId),
    addSidebarWidget(key: string, view: UiView): Promise<void> {
      return track(registerSurface({ key, title: key }, view, 'sidebar-widget'))
    },
    /** Supply ordered built-in sections or replace the entire sidebar content
     * with a reactive view. The host keeps the window controls and resize handle. */
    registerSidebar(key: string, provider: SidebarProvider | UiView): Promise<void> {
      // Activation needs both the descriptor and the first tree. A view can
      // yield between host calls even when its registration is fire-and-forget.
      if (typeof provider === 'function')
        return track(registerSurface({ key, title: key }, provider, 'sidebar'))
      return call((host) => host.registerWorkspaceProvider('sidebar', surfaceKey(key), () => provider))
    },
    /** Add a short label to each visible tab. The host handles focus, drag and close. */
    registerTabBadge(key: string, badge: (tab: WorkspaceTab) => string | null): Promise<void> {
      if (typeof badge !== 'function') failure('Invalid_request')
      return call(host => host.registerWorkspaceProvider('workspace.tab', surfaceKey(key),
        ({ input }) => ({ badge: badge(input) })))
    },
    registerLayout(key: string, provider: LayoutProvider): Promise<void> {
      if (!provider || typeof provider.tabs !== 'function' ||
          typeof provider.arrange !== 'function' || typeof provider.canvas !== 'function')
        failure('Invalid_request')
      return call((host) => host.registerWorkspaceProvider('layout', surfaceKey(key), (request) => {
        switch (request.method) {
          case 'tabs': return provider.tabs(request.input)
          case 'arrange': return provider.arrange(request.input)
          case 'canvas': return provider.canvas(request.input)
        }
      }))
    },
  }),
  Flashcards: surface({
    addReviewWidget(key: string, view: UiView): Promise<void> {
      return track(registerSurface({ key, title: key }, view, 'review-widget'))
    },
    /** Reorder the native controls without access to the card or its schedule. */
    registerAnswerFooter(key: string, present: (footer: AnswerFooter) => FooterPresentation): Promise<void> {
      if (typeof present !== 'function') failure('Invalid_request')
      return call(host => host.registerWorkspaceProvider('flashcards.answer.footer', surfaceKey(key),
        ({ input }) => present(input)))
    },
  }),
  Editor: surface({
    getAllTags: () => graphSchema<PageEntity[]>('getAllTags'),
    getAllProperties: () => graphSchema<PageEntity[]>('getAllProperties'),
    getTagsByName: (name: string) => graphSchema<PageEntity[]>('getTagsByName', name),
    getTag: (tag: Identity) => graphSchema<PageEntity | null>('getTag', identity(tag)),
    getTagObjects: (tag: Identity) => graphSchema<BlockEntity[] | null>('getTagObjects', identity(tag)),
    getProperty: (key: string) => graphSchema<BlockEntity | null>('getProperty', key),
    async createTag(name: string, opts: {
      uuid?: string
      tagProperties?: Array<{ name: string; schema?: Partial<PropertySchema> }>
    } = {}) {
      const { tagProperties, ...options } = opts
      if (tagProperties === undefined) {
        return graphSchema<PageEntity>('createTag', name, options)
      }
      const specs = data(tagProperties)
      if (!Array.isArray(specs)) failure('Invalid_request')
      if (specs.length > 32) failure('Resource_limit')
      for (const prop of specs) {
        if (!prop || typeof prop !== 'object' || Array.isArray(prop))
          failure('Invalid_request')
        propertyKey(prop.name as string)
      }
      /* tagProperties definitions and links travel in the same host request:
         the old loop spent up to three round trips per property. */
      return graphSchema<PageEntity>('createTagWithProperties', name, options, specs)
    },
    upsertProperty(key: string, schema: Partial<PropertySchema> = {}, opts: { name?: string } = {}) {
      return graphSchema<PageEntity>('upsertProperty', key, schema, opts)
    },
    removeProperty: (key: string) => graphSchema<void>('removeProperty', key),
    addBlockTag(block: Identity, tag: Identity) {
      return graphSchema<void>('addBlockTag', identity(block), identity(tag))
    },
    removeBlockTag(block: Identity, tag: Identity) {
      return graphSchema<void>('removeBlockTag', identity(block), identity(tag))
    },
    addTagProperty(tag: Identity, property: Identity) {
      return graphSchema<void>('addTagProperty', identity(tag), identity(property))
    },
    removeTagProperty(tag: Identity, property: Identity) {
      return graphSchema<void>('removeTagProperty', identity(tag), identity(property))
    },
    addTagExtends(tag: Identity, parent: Identity) {
      return graphSchema<void>('addTagExtends', identity(tag), identity(parent))
    },
    removeTagExtends(tag: Identity, parent: Identity) {
      return graphSchema<void>('removeTagExtends', identity(tag), identity(parent))
    },
    setPropertyNodeTags(property: Identity, tags: number[]) {
      return graphSchema<void>('setPropertyNodeTags', identity(property), tags)
    },
    addPropertyValueChoices(property: Identity, choices: Identity[]) {
      return graphSchema<void>('addPropertyValueChoices', identity(property), choices.map(identity))
    },
    /* Inline macro renderer occurrence input. Payload: slot, name,
       arguments, blockUuid. The plugin responds by pushing a declarative
       tree to the supplied slot key. */
    onMacroRenderer(handler: (payload: Record<string, unknown>) => unknown): Promise<void> {
      return onHostEvent('macro-render', handler)
    },
    /* semantic editor decoration: bullet threading visuals are rendered
       by the host outliner; the plugin only supplies configuration.
       Width in px, color any CSS color — both optional, host theme
       defaults apply when omitted. */
    async setBulletThreading(config: { enabled?: boolean; width?: number; color?: string }): Promise<void> {
      if (config === null || typeof config !== 'object') failure('Invalid_request')
      const wire: Record<string, unknown> = { enabled: config.enabled !== false }
      if (typeof config.width === 'number') wire.width = config.width
      if (typeof config.color === 'string') wire.color = config.color
      await call((host) => host.setBulletThreading(wire as Data))
    },
    insertBatchBlock(
      value: Identity,
      batch: PortableBatchBlock | ReadonlyArray<PortableBatchBlock>,
      opts: BatchInsertOptions = {}
    ) {
      const target = identity(value),
        roots = batchBlocks(batch),
        flags = batchOptions(opts)
      return call((host) => host.insertBatchBlock(target, roots, flags))
    },
    prependBlockInPage(
      page: Identity,
      text: string,
      opts: PageInsertOptions = {}
    ) {
      const target = identity(page),
        body = content(text),
        values = pageInsertOptions(opts)
      return call((host) =>
        host.insertPageBlock(target, body, 'prepend', values)
      )
    },
    appendBlockInPage(
      page: Identity,
      text: string,
      opts: PageInsertOptions = {}
    ) {
      const target = identity(page),
        body = content(text),
        values = pageInsertOptions(opts)
      return call((host) =>
        host.insertPageBlock(target, body, 'append', values)
      )
    },
    patchBlockProperties(value: Identity, patch: PropertyPatch) {
      const target = identity(value),
        values = propertyValues(patch, true)
      return call((host) => host.patchBlockProperties(target, values)).then(
        () => undefined
      )
    },
    setBlockProperties(value: Identity, properties: PropertySet) {
      const target = identity(value),
        values = propertyValues(properties)
      return call((host) => host.patchBlockProperties(target, values)).then(
        () => undefined
      )
    },
    createBlock(value: Identity, text: string, opts: CreateBlockOptions = {}) {
      const target = identity(value),
        body = content(text),
        copy = data(opts)
      if (!copy || typeof copy !== 'object' || Array.isArray(copy))
        failure('Invalid_request')
      const { properties = {}, ...position } = copy
      const values = propertyValues(properties),
        flags = insertionOptions(position)
      return call((host) =>
        host.createBlockWithProperties(target, body, flags, values)
      )
    },
    getCurrentPageBlocksTree() {
      return call((host) => host.getCurrentPageBlocksTree())
    },
    getSelectedBlocks() {
      return call((host) => host.getSelectedBlocks())
    },
    getBlockProperty(value: Identity, key: string) {
      const target = identity(value)
      const name = propertyIdent(key)
      return call((host) => host.getBlockProperty(target, name))
    },
    getPageProperties(value: Identity) {
      const key = identity(value)
      return call((host) => host.getPageProperties(key))
    },
    getTodayPage() {
      return call((host) => host.getTodayPage())
    },
    getAllPages(...args: never[]) {
      if (args.length !== 0) failure('Unsupported')
      return call((host) => host.getAllPages())
    },
    getPageBlocksTree(value: Identity) {
      const key = identity(value)
      return call((host) => host.getPageBlocksTree(key))
    },
    getBlockChildren(value: Identity) {
      const key = identity(value)
      return call((host) => host.getBlockChildren(key))
    },
    removeBlock(value: Identity) {
      const key = identity(value)
      return call((host) => host.removeBlock(key))
    },
    moveBlock(source: Identity, target: Identity, opts: MoveBlockOptions = {}) {
      const from = identity(source),
        to = identity(target),
        flags = data(opts) as MoveBlockOptions
      if (
        !flags ||
        typeof flags !== 'object' ||
        Array.isArray(flags) ||
        Object.entries(flags).some(
          ([key, value]) =>
            !['before', 'children'].includes(key) || typeof value !== 'boolean'
        ) ||
        (flags.before && flags.children)
      )
        failure('Invalid_request')
      return call((host) => host.moveBlock(from, to, flags))
    },
    createPage(
      name: string,
      properties?: Record<string, Data>,
      opts: CreatePageOptions = {}
    ) {
      const title = content(name),
        flags = data(opts) as CreatePageOptions
      if (!title.trim()) failure('Invalid_request')
      if (properties !== undefined) {
        const values = data(properties)
        if (!values || typeof values !== 'object' || Array.isArray(values))
          failure('Invalid_request')
        if (Object.keys(values).length) failure('Unsupported')
      }
      if (!flags || typeof flags !== 'object' || Array.isArray(flags))
        failure('Invalid_request')
      for (const [key, value] of Object.entries(flags)) {
        if (key === 'customUUID') {
          if (typeof value !== 'string') failure('Invalid_request')
          insertionOptions({ customUUID: value })
        } else if (key === 'redirect') {
          if (value !== false) failure('Unsupported')
        } else if (['journal', 'class', 'schema'].includes(key))
          failure('Unsupported')
        else failure('Invalid_request')
      }
      return call((host) => host.createPage(title, flags))
    },
    renamePage(value: Identity, name: string) {
      const key = identity(value),
        title = content(name)
      if (!title.trim()) failure('Invalid_request')
      return call((host) => host.renamePage(key, title))
    },
    deletePage(value: Identity) {
      const key = identity(value)
      return call((host) => host.deletePage(key))
    },
    getPreviousSiblingBlock(value: Identity) {
      const key = identity(value)
      return call((host) => host.getSiblingBlock('previous', key))
    },
    getNextSiblingBlock(value: Identity) {
      const key = identity(value)
      return call((host) => host.getSiblingBlock('next', key))
    },
    async checkEditing(): Promise<string | false> {
      return (await call((host) => host.getEditingState()))?.blockUuid ?? false
    },
    async getEditingBlockContent(): Promise<string | null> {
      return (await call((host) => host.getEditingState()))?.text ?? null
    },
    getCurrentBlock: () => call((host) => host.getCurrentBlock()),
    getCurrentPage: () => call((host) => host.getCurrentPage()),
    getBlock(value: Identity, opts?: { includeChildren?: boolean }) {
      const children = options(opts)
      const key = identity(value)
      return call((host) =>
        children ? host.getBlockTree(key) : host.getBlock(key)
      )
    },
    getPage(value: Identity, opts?: { includeChildren?: boolean }) {
      if (options(opts)) failure('Unsupported')
      const key = identity(value)
      return call((host) => host.getPage(key))
    },
    getBlockProperties(value: Identity) {
      const key = identity(value)
      return call((host) => host.getBlockProperties(key))
    },
    insertBlock(value: Identity, text: string, opts?: InsertBlockOptions) {
      const key = identity(value),
        body = content(text),
        flags = insertionOptions(opts)
      return call((host) => host.insertBlock(key, body, flags))
    },
    updateBlock(value: Identity, text: string, opts: UpdateBlockOptions = {}) {
      const key = identity(value),
        body = content(text)
      const copy = data(opts)
      if (!copy || typeof copy !== 'object' || Array.isArray(copy))
        failure('Invalid_request')
      for (const name of Object.keys(copy)) {
        if (name === 'schema') failure('Unsupported')
        if (name !== 'properties') failure('Invalid_request')
      }
      const patch = 'properties' in copy ? copy.properties : {}
      if (!patch || typeof patch !== 'object' || Array.isArray(patch))
        failure('Invalid_request')
      if (Object.keys(patch).length > 32) failure('Resource_limit')
      for (const [name, value] of Object.entries(patch)) {
        propertyRef(name)
        if (
          value !== null &&
          !['string', 'number', 'boolean'].includes(typeof value)
        )
          failure('Unsupported')
      }
      return call((host) =>
        host.updateBlock(
          key,
          body,
          patch as Record<string, PropertyValue | null>
        )
      )
    },
    upsertBlockProperty(
      value: Identity,
      key: string,
      property: PropertyValue | readonly PropertyValue[],
      opts?: { reset?: boolean; entityId?: boolean }
    ) {
      const target = identity(value),
        name = propertyRef(key),
        copy = data(property)
      if (copy === null) failure('Invalid_request')
      if (Array.isArray(copy) || opts?.reset || opts?.entityId) {
        const options = data(opts ?? {}) as Record<string, Data>
        for (const [key, value] of Object.entries(options)) {
          if (!['reset', 'entityId'].includes(key) || typeof value !== 'boolean')
            failure('Invalid_request')
        }
        return graphSchema<void>('assignProperty', target, name,
          Array.isArray(copy) ? copy : [copy], options.reset ?? false, options.entityId ?? false)
      }
      if (
        typeof copy !== 'string' &&
        typeof copy !== 'number' &&
        typeof copy !== 'boolean'
      )
        failure('Unsupported')
      emptyOptions(opts, ['reset', 'entityId'], true)
      return call((host) => host.upsertBlockProperty(target, name, copy))
    },
    removeBlockProperty(value: Identity, key: string) {
      const target = identity(value),
        name = propertyRef(key)
      return call((host) => host.removeBlockProperty(target, name))
    },
    getPageLinkedReferences(value: Identity) {
      const key = identity(value)
      return call((host) => host.getPageLinkedReferences(key))
    },
    /* Activation-time block context-menu contribution. The host supplies
       the menu item label; invocation receives the context block UUID. */
    registerBlockContextMenuItem(
      descriptor: { key: string; label: string },
      handler: (event: { blockUuid: string; occurrenceId?: string }) => unknown
    ): Promise<void> {
      return registerChromeContribution('block-context-menu', descriptor, handler as () => unknown)
    },
  }),
  DB: surface({
    watchQuery,
    onChanged: subscribeDB,
    onBlockChanged(uuid: string, callback: (
      block: BlockEntity, txData: IDatom[], txMeta?: TransactionMeta
    ) => unknown): () => void {
      if (typeof uuid !== 'string' || !uuid || typeof callback !== 'function') failure('Invalid_request')
      return subscribeDB(({ blocks, txData, txMeta }) => {
        const block = blocks.find((value) => value.uuid === uuid)
        if (block) return callback(block, txData, txMeta)
      })
    },
    q: datascriptQuery,
    datascriptQuery,
    querySimple,
  }),
  state,
  ui,
  useSettingsSchema(entries: readonly SettingSchemaEntry[]): Promise<void> {
    if (!activating) return Promise.reject(new PluginError('Unsupported'))
    if (!Array.isArray(entries) || entries.length > 64) failure('Invalid_request')
    const schema = entries.map((entry) => {
      const copy = data(entry)
      if (
        !copy ||
        typeof copy !== 'object' ||
        Array.isArray(copy) ||
        typeof copy.key !== 'string' ||
        !/^[a-zA-Z0-9_.-]+$/.test(copy.key) ||
        !['boolean', 'number', 'string', 'enum'].includes(String(copy.type))
      )
        failure('Invalid_request')
      if (copy.type === 'enum' && !Array.isArray(copy.choices))
        failure('Invalid_request')
      return copy
    })
    return call((host) => host.useSettingsSchema(schema as Data[]))
  },
  Settings: surface({
    async all(): Promise<Record<string, Data>> {
      const value = await call((host) => host.getSettings())
      if (!value || typeof value !== 'object' || Array.isArray(value))
        failure('Invalid_request')
      return value as Record<string, Data>
    },
    async get(key: string): Promise<Data> {
      const value = await call((host) => host.getSettings())
      if (!value || typeof value !== 'object' || Array.isArray(value))
        failure('Invalid_request')
      const all = value as Record<string, Data>
      return Object.prototype.hasOwnProperty.call(all, key) ? all[key] : null
    },
    set(key: string, value: boolean | number | string): Promise<void> {
      if (typeof key !== 'string' || !/^[a-zA-Z0-9_.-]+$/.test(key))
        failure('Invalid_request')
      const copy = data(value)
      if (
        typeof copy !== 'boolean' &&
        typeof copy !== 'number' &&
        typeof copy !== 'string'
      )
        failure('Unsupported')
      return call((host) => host.updateSetting(key, copy))
    },
  }),
  Terminal: surface({
    async open(command: string, args: readonly string[]): Promise<void> {
      const argv = processArgs(command, args)
      await call(host => host.terminalOpen(command, argv))
    },
  }),
  Process: surface({
    async exec(command: string, args: readonly string[]) {
      const argv = processArgs(command, args)
      const reply = data(await call(host => host.processExec(command, argv)))
      if (!reply || typeof reply !== 'object' || Array.isArray(reply) ||
          typeof reply.stdout !== 'string' || typeof reply.stderr !== 'string' ||
          typeof reply.code !== 'number' || !Number.isInteger(reply.code)) failure('Invalid_request')
      return { stdout: reply.stdout, stderr: reply.stderr, code: reply.code }
    },
    async spawn(command: string, args: readonly string[], handlers: ProcessHandlers = {}) {
      const argv = processArgs(command, args)
      const { onStdout, onStderr, onExit, onError } = handlers
      const handle = await openChannel(host => host.processSpawn(command, argv), event => {
        if (event.type === 'stdout' && typeof event.data === 'string') return onStdout?.(event.data)
        else if (event.type === 'stderr' && typeof event.data === 'string') return onStderr?.(event.data)
        else if (event.type === 'exit' && typeof event.code === 'number') return onExit?.(event.code)
        else if (event.type === 'error') return onError?.(new PluginError('Runtime_failure'))
      })
      return surface({ write: (text: string) => handle.write(text), close: handle.close })
    },
  }),
  Network: surface({
    async connectWebSocket(url: string, handlers: SocketHandlers) {
      if (typeof url !== 'string' || typeof handlers?.onMessage !== 'function') failure('Invalid_request')
      const { onOpen, onMessage, onClose, onError } = handlers
      const handle = await openChannel(host => host.socketConnect(url), event => {
        if (event.type === 'open') return onOpen?.()
        else if (event.type === 'text' && typeof event.data === 'string') return onMessage(event.data)
        else if (event.type === 'binary' && typeof event.data === 'string') return onMessage(decodeFrame(event.data))
        else if (event.type === 'exit') return onClose?.()
        else if (event.type === 'error') return onError?.(new PluginError('Runtime_failure'))
      })
      return surface({ send: handle.write, close: handle.close })
    },
    /* Host-mediated non-streaming fetch. The request is performed inside the
       current invocation and is therefore intentionally short-timeout and
       small-response; use fetchStream for LLM-length or incremental output. */
    async fetch(request: NetworkRequest): Promise<NetworkResponse> {
      const wire = networkRequest(request)
      return networkResponse(await call((host) => host.networkFetch(wire)))
    },
    /* Start a host-owned streaming request. The returned promise resolves
       when the host accepts and registers the stream, not when the response
       finishes. Response/chunk/done/error notifications arrive as later
       network event invocations after the initiating invocation retires. */
    async fetchStream(
      request: NetworkRequest,
      handlers: NetworkStreamHandlers = {}
    ): Promise<NetworkStreamHandle> {
      const wire = networkRequest(request)
      const callbacks = networkStreamHandlers(handlers)
      await ensureDispatcher('network', dispatchNetworkStreamEvent)
      const reply = data(await call((host) => host.networkFetchStream(wire)))
      if (
        !reply ||
        typeof reply !== 'object' ||
        Array.isArray(reply) ||
        typeof (reply as Record<string, unknown>).streamId !== 'number' ||
        !Number.isInteger(
          (reply as Record<string, unknown>).streamId as number
        )
      )
        failure('Invalid_request')
      const streamId = (reply as Record<string, unknown>).streamId as number
      networkStreams.set(streamId, callbacks)
      return surface({
        streamId,
        async cancel() {
          networkStreams.delete(streamId)
          await call((host) => host.networkCancelStream(streamId))
        },
      })
    },
  }),
  UI: surface({
    /** Register before publishing a column with this key. Requires editor-command. */
    registerLayout(key: string, provider: ColumnLayout): Promise<void> {
      if (!provider || typeof provider.widths !== 'function' || typeof provider.layout !== 'function')
        failure('Invalid_request')
      return call(host => host.registerWorkspaceProvider('ui.layout', surfaceKey(key), request =>
        request.method === 'widths' ? provider.widths(request.input) : provider.layout(request.input)))
    },
    /* Write plain text to the host clipboard. The host owns clipboard
       permission/policy; the plugin only supplies text. */
    async writeClipboardText(text: string): Promise<void> {
      if (typeof text !== 'string') failure('Invalid_request')
      await call((host) => host.writeClipboardText(text))
    },
    /* Show a host notification and resolve with its notification key.
       Severity is closed host vocabulary rather than arbitrary styling. */
    async showMsg(
      message: string,
      status?: 'success' | 'warning' | 'error',
      _opts?: { key?: string; timeout?: number }
    ): Promise<string> {
      const severity = status === undefined ? 'success' : status
      if (
        typeof message !== 'string' ||
        !['success', 'warning', 'error'].includes(severity)
      )
        failure('Invalid_request')
      const value = await call((host) => host.showToast(message, severity))
      const copy = data(value) as Record<string, unknown>
      return typeof copy.key === 'string' ? copy.key : ''
    },
    /* Open a transient host-owned context menu at viewport coordinates (x, y).
       Resolves immediately once opened; selection and dismissal arrive as fresh
       event invocations and automatically release the single one-shot callback slot. */
    async showContextMenu(options: ShowContextMenuOptions): Promise<void> {
      if (!options || typeof options !== 'object' || Array.isArray(options))
        failure('Invalid_request')
      const proto = Object.getPrototypeOf(options)
      if (proto !== Object.prototype && proto !== null) failure('Invalid_request')
      const descriptors = Object.getOwnPropertyDescriptors(options)
      if (Reflect.ownKeys(descriptors).some((key) => typeof key !== 'string'))
        failure('Invalid_request')
      for (const key of Object.keys(descriptors)) {
        const descriptor = descriptors[key]
        if (!('value' in descriptor)) failure('Invalid_request')
        if (descriptor.value === undefined) continue
        if (!['x', 'y', 'items', 'onSelect', 'onDismiss'].includes(key))
          failure('Invalid_request')
      }
      const { x, y, items, onSelect, onDismiss } = options
      if (
        typeof x !== 'number' || !Number.isFinite(x) || x < 0 || x > 32768 ||
        typeof y !== 'number' || !Number.isFinite(y) || y < 0 || y > 32768 ||
        typeof onSelect !== 'function' ||
        (onDismiss !== undefined && typeof onDismiss !== 'function')
      )
        failure('Invalid_request')
      const rawItems = data(items)
      if (!Array.isArray(rawItems) || rawItems.length === 0) failure('Invalid_request')
      if (rawItems.length > 64) failure('Resource_limit')
      const seen = new Set<string>()
      let hasAction = false
      const wireItems: Data[] = []
      const controlChars = /[\u0000-\u001f\u007f]/
      for (const entry of rawItems) {
        if (!entry || typeof entry !== 'object' || Array.isArray(entry))
          failure('Invalid_request')
        const item = entry as Record<string, Data>
        const keys = Object.keys(item)
        if ('type' in item) {
          if (item.type !== 'separator' || keys.length !== 1) failure('Invalid_request')
          wireItems.push({ type: 'separator' })
          continue
        }
        for (const key of keys) {
          if (!['id', 'label', 'icon', 'shortcut', 'tone', 'disabled'].includes(key))
            failure('Invalid_request')
        }
        if (
          typeof item.id !== 'string' || !item.id || bytes(item.id) > 256 ||
          controlChars.test(item.id) || seen.has(item.id) ||
          typeof item.label !== 'string' || !item.label || bytes(item.label) > 256 ||
          controlChars.test(item.label)
        )
          failure('Invalid_request')
        const wire: Record<string, Data> = { id: item.id, label: item.label }
        if ('icon' in item) {
          if (typeof item.icon !== 'string' || !/^[a-z0-9-]{1,48}$/.test(item.icon))
            failure('Invalid_request')
          wire.icon = item.icon
        }
        if ('shortcut' in item) {
          if (
            typeof item.shortcut !== 'string' || !item.shortcut ||
            bytes(item.shortcut) > 32 || controlChars.test(item.shortcut)
          )
            failure('Invalid_request')
          wire.shortcut = item.shortcut
        }
        if ('tone' in item) {
          if (item.tone !== 'default' && item.tone !== 'destructive')
            failure('Invalid_request')
          wire.tone = item.tone
        }
        if ('disabled' in item) {
          if (typeof item.disabled !== 'boolean') failure('Invalid_request')
          wire.disabled = item.disabled
        }
        seen.add(item.id)
        hasAction = true
        wireItems.push(wire)
      }
      if (!hasAction) failure('Invalid_request')

      let settled = false
      let slotRef: number | null = null
      const release = async (): Promise<void> => {
        if (slotRef !== null) {
          const slot = slotRef
          slotRef = null
          try {
            await call((host) => host.releaseCallbacks([slot]))
          } catch (error) {
            diagnostic('warn', [
              'released context menu callback slot not returned to the host',
              error instanceof Error ? error : String(error),
            ])
          }
        }
      }
      const slot = await allocateUiCallback(async (event) => {
        if (settled) return
        settled = true
        await release()
        if (
          event &&
          typeof event === 'object' &&
          !Array.isArray(event) &&
          typeof (event as Record<string, unknown>).id === 'string'
        ) {
          await onSelect((event as Record<string, unknown>).id as string)
        } else {
          await onDismiss?.()
        }
      })
      slotRef = slot
      try {
        await call((host) =>
          host.showContextMenu({
            x,
            y,
            items: wireItems,
            onSelect: slot,
            onDismiss: slot,
          })
        )
      } catch (error) {
        settled = true
        await release()
        throw error
      }
    },
    async setTree(key: string, tree: UiTree): Promise<void> {
      const surface = surfaceKey(key)
      const binding = panelBindings.get(surface)
      await publishTree(surface, () => tree, false, !!binding?.pane)
    },
    /** Register a transient anchored popover or modal overlay. Use `UI.pane`
     * or `UI.paneFactory` paired with `Workspace.openPane` for full-canvas or
     * full-page workspace views (mindmaps, boards, graphs). Viewport-fraction
     * popups (`width`/`height` in `(0, 1]`) center within the host window's
     * usable viewport below the titlebar safe area. When a plugin registers a
     * single popup, pressing its primary toolbar item auto-toggles it. */
    popup(
      descriptor: UiSurfaceDescriptor,
      view: () => unknown
    ): Promise<void> {
      return track(registerSurface(descriptor, view, 'popup'))
    },
    /** Add a searchable, restorable destination to the workspace. All
     * openings of this surface share its reactive state. */
    pane(
      descriptor: PaneDescriptor,
      view: UiView
    ): Promise<void> {
      return track(registerSurface(descriptor, view, 'pane'))
    },
    /** Create state once per opening. Switching tabs does not close the pane. */
    paneFactory(
      descriptor: PaneDescriptor,
      create: (instance: PaneInstance) => UiView
    ): Promise<void> {
      return track(registerPaneFactory(descriptor, create))
    },
    /* plugin-controlled popup visibility: close after selection, open
       from a command, etc. Toolbar toggling stays host-driven. */
    async setPopupVisible(key: string, visible: boolean): Promise<void> {
      if (typeof key !== 'string' || typeof visible !== 'boolean') failure('Invalid_request')
      await call((host) => host.setSurfaceVisible(key, visible))
    },
    /* Anchor a popup surface to a viewport rect. Passing null clears the
       explicit anchor and restores the surface's normal toolbar/cover
       placement. The rect is input geometry, not a layout channel. */
    async setPopupAnchor(
      key: string,
      anchor: { x: number; y: number; width: number; height: number } | null
    ): Promise<void> {
      if (typeof key !== 'string') failure('Invalid_request')
      if (anchor !== null) {
        if (!anchor || typeof anchor !== 'object' || Array.isArray(anchor)) failure('Invalid_request')
        for (const field of ['x', 'y', 'width', 'height'] as const) {
          if (typeof anchor[field] !== 'number' || !Number.isFinite(anchor[field])) failure('Invalid_request')
        }
        if (anchor.width < 0 || anchor.height < 0) failure('Invalid_request')
      }
      await call((host) => host.setSurfaceAnchor(key, anchor as unknown as Data))
    },
    /* Ask the host to rasterize the live canvas inside one of this
       plugin's declarative surfaces and offer the PNG through the host's
       normal save-file flow. The plugin supplies only a display filename;
       pixels and destination selection stay host-owned. */
    async exportSurfacePng(key: string, filename: string): Promise<void> {
      const surface = surfaceKey(key)
      if (
        typeof filename !== 'string' ||
        filename.length === 0 ||
        bytes(filename) > 120 ||
        filename.indexOf('/') !== -1 ||
        filename.indexOf('\\') !== -1
      )
        failure('Invalid_request')
      await call((host) => host.exportSurfacePng(surface, filename))
    },
    /* Vector-export the same canvas viewport. The request resolves once
       the host accepts it; rasterization/serialization and the save dialog
       are host-side asynchronous work outside the invocation budget. */
    async exportSurfaceSvg(key: string, filename: string): Promise<void> {
      const surface = surfaceKey(key)
      if (
        typeof filename !== 'string' ||
        filename.length === 0 ||
        bytes(filename) > 120 ||
        filename.indexOf('/') !== -1 ||
        filename.indexOf('\\') !== -1
      )
        failure('Invalid_request')
      await call((host) => host.exportSurfaceSvg(surface, filename))
    },
    /* Popup keyboard input. The host delivers keydown while this plugin's
       popup surface is open and suppresses host shortcuts for that stroke.
       Delivery is asynchronous through the QuickJS event bridge, so Escape
       also performs its host default (popup dismissal) in v1. */
    onKey(handler: (event: UiKeyEvent) => unknown): Promise<void> {
      return onHostEvent('key', handler as unknown as (payload: Record<string, unknown>) => unknown)
    },
  }),
  App: surface({
    async onInterval(ms: number, tick: () => void) {
      if (!Number.isInteger(ms) || ms < 500 || ms > 60000 || typeof tick !== 'function') failure('Invalid_request')
      const handle = await openChannel(host => host.channelTimer(ms), event => {
        if (event.type === 'tick') return tick()
      })
      return handle.close
    },
    navigate(target: unknown): Promise<void> {
      return call((host) => host.navigate(navigationTarget(target) as Data))
    },
    /* Browser-style navigation history. These are the portable equivalent
       of Logseq's go/backward and go/forward command invocations. */
    navigateBack(): Promise<void> {
      return call((host) => host.navigateBack())
    },
    navigateForward(): Promise<void> {
      return call((host) => host.navigateForward())
    },
    /* Chrome contributions are activation-time registrations, same
       lifecycle as editor commands: the callback slot is stashed by the
       host and fired when the toolbar item is clicked or the shortcut
       is pressed. Icons are semantic names from the host icon set, not
       arbitrary assets; `text` substitutes a short text glyph for the
       vector icon (mutually exclusive with `icon`), and `flip` mirrors
       the icon horizontally for contributions whose original asset was
       CSS-flipped. Shortcut bindings follow the modifiers+key
       grammar and lose to host-reserved bindings. */
    registerToolbarItem(
      descriptor: { key: string; label: string; icon?: string; text?: string; flip?: boolean },
      handler: () => unknown
    ): Promise<void> {
      return registerChromeContribution('toolbar', descriptor, handler)
    },
    registerShortcut(
      descriptor: { key: string; label: string; binding: string },
      handler: (context?: CommandContext) => unknown
    ): Promise<void> {
      return registerChromeContribution('shortcut', descriptor, handler)
    },
    /* Register a command-palette entry. Palette invocation uses the same
       activation-time callback lifecycle as toolbar and shortcut chrome;
       host-reserved keybindings are a separate shortcut contribution. */
    registerCommandPalette(
      descriptor: { key: string; label: string },
      handler: (context?: CommandContext) => unknown
    ): Promise<void> {
      return registerChromeContribution('command-palette', descriptor, handler)
    },
    /* Change notifications: the callback fires when the plugin's own
       settings are written, when the effective theme mode flips, or
       (rate-limited) when graph data changes. The payload is advisory;
       plugins re-read state rather than diffing it. */
    onSettingsChanged(handler: (payload: Record<string, unknown>) => unknown): Promise<void> {
      return onHostEvent('settings', handler)
    },
    onThemeModeChanged(handler: (payload: Record<string, unknown>) => unknown): Promise<void> {
      return onHostEvent('theme', handler)
    },
    onGraphChanged(handler: (payload: Record<string, unknown>) => unknown): Promise<void> {
      return onHostEvent('graph', handler)
    },
    /* Debounced external-link hover input. Payload: phase, url, text,
       and viewport rect. Host timing is part of the input primitive. */
    onLinkHover(handler: (payload: Record<string, unknown>) => unknown): Promise<void> {
      return onHostEvent('link-hover', handler)
    },
    /* Host projection: graph identity and user preferences the host
       chooses to expose. `preferences.themeMode` is 'light' or 'dark'
       when the host exposes app-theme state; use onThemeModeChanged to
       follow subsequent switches. Shape is host-owned; unknown or
       missing keys must be tolerated by plugins. */
    async getHostInfo(): Promise<Record<string, unknown>> {
      const value = data(await call((host) => host.getHostInfo()))
      if (!value || typeof value !== 'object' || Array.isArray(value))
        failure('Invalid_request')
      return value as Record<string, unknown>
    },
  }),
  Commands: surface({
    registerEditorCommand(
      descriptor: EditorCommandDescriptor,
      handler: () => EditorCommandProgram | Promise<EditorCommandProgram>
    ): Promise<void> {
      if (!activating) return Promise.reject(new PluginError('Unsupported'))
      if (typeof handler !== 'function') failure('Invalid_request')
      const copy = data(descriptor)
      if (
        !copy ||
        typeof copy !== 'object' ||
        Array.isArray(copy) ||
        Object.keys(copy).length !== 2 ||
        typeof copy.key !== 'string' ||
        typeof copy.label !== 'string' ||
        !/^[a-zA-Z0-9_.-]+$/.test(copy.key) ||
        !copy.label.length ||
        Array.from(copy.label).some((char) => {
          const code = char.codePointAt(0)!
          return code < 32 || (code >= 127 && code <= 159)
        })
      )
        failure('Invalid_request')
      if (bytes(copy.key) > 64 || bytes(copy.label) > 128)
        failure('Resource_limit')
      const command = { key: copy.key, label: copy.label }
      return call((host) =>
        host.registerEditorCommand(command, (current) =>
          withHost(current, async () => {
            const result = await handler()
            data(result)
            return result
          })
        )
      )
    },
  }),
})

Object.defineProperty(globalThis, 'logseq', { value: logseq })
Object.defineProperty(globalThis, 'console', {
  value: surface({
    log: (...values: unknown[]) => diagnostic('info', values),
    info: (...values: unknown[]) => diagnostic('info', values),
    warn: (...values: unknown[]) => diagnostic('warn', values),
    error: (...values: unknown[]) => diagnostic('error', values),
    debug: (...values: unknown[]) => diagnostic('debug', values),
  }),
})

async function drainHostContinuations(): Promise<void> {
  for (;;) {
    /* Pending tracks the lifetime of host round-trips, never their
       fulfillment value: a plugin may deliberately catch a typed host
       rejection (for example a network stream concurrency limit) and
       continue. Awaiting the raw promises here would rethrow that already
       handled rejection in the invocation itself and needlessly close the
       runtime as Resource_limit. */
    while (pending.size) await Promise.allSettled([...pending])
    /* A fire-and-forget async handler can cross already-resolved or plain
       JavaScript promises before its next host call (fetchStream does this
       once its network subscription already exists). Those intermediate
       microtasks are invisible to `pending`. Yield a bounded number of
       microtask turns after the host set drains so such a continuation can
       reopen the invocation; the cap keeps a host-free endless chain from
       pinning the activation. */
    let reopened = false
    for (let turn = 0; turn < 8; turn++) {
      await Promise.resolve()
      if (pending.size) {
        reopened = true
        break
      }
    }
    if (!reopened) return
  }
}


async function withHost<T>(
  host: QuickjsHost,
  action: () => Promise<T>
): Promise<T> {
  if (activeHost) failure('Invalid_request')
  activeHost = host
  try {
    const result = await action()
    scheduleRender()
    await drainHostContinuations()
    return result
  } finally {
    try {
      while (diagnostics.length) {
        const entry = diagnostics.shift()!
        await call((current) => current.log(entry.level, entry.text))
      }
      if (diagnosticDropped) {
        const dropped = diagnosticDropped
        diagnosticDropped = 0
        await call((current) =>
          current.log('warn', `${dropped} diagnostic messages dropped`)
        )
      }
    } catch {
      /* Diagnostics are best effort: a rejected host log must not replace the
         invocation's own result or error. */
    } finally {
      diagnostics.length = 0
      diagnosticBytes = 0
      diagnosticDropped = 0
      activeHost = null
    }
  }
}

export async function activate(host: QuickjsHost): Promise<[]> {
  if (activating) failure('Invalid_request')
  if (initialized) return []
  activating = true
  try {
    return await withHost(host, async () => {
      info = pluginInfo(await call((current) => current.getPluginInfo()))
      if (host.onDispose) await host.onDispose(() => {
        activationScope.close()
        return null
      })
      initialized = true
      const initializers: Promise<unknown>[] = []
      for (const registration of registrations.splice(0)) {
        initializers.push(
          Promise.resolve()
            .then(() => {
              const completion = registration.callback?.(info!)
              registration.resolve()
              return completion
            })
            .then(
              () => registration.resolve(),
              (error: unknown) => {
                registration.reject(error)
                throw error
              }
            )
        )
      }
      await Promise.all(initializers)
      if (models.size) await subscribeModels()
      await drainHostContinuations()
      return []
    })
  } catch (error) {
    for (const registration of registrations.splice(0))
      registration.reject(error)
    throw error
  } finally {
    activating = false
  }
}
