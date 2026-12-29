/** Synchronous, pure contributions. The shell retains editor roots, graph
 * access and persistence. Installed layouts run in their own QuickJS sandbox. */
export interface TabViewport {
  count: number
  active: number
  width: number | null
  previous: number
}
export interface TabWindow {
  first: number
  count: number
  limit: number
  showMore: boolean
  showNew: boolean
}
export interface SidebarProvider {
  header: readonly ('graph' | 'navigation')[]
  body: readonly ('favorites' | 'recents')[]
}
export interface LayoutProvider {
  tabs(input: TabViewport): TabWindow
  // Rectangles correspond to the supplied shares, in display order.
  arrange(input: { width: number; shares: readonly number[] }): readonly [number, number][]
  canvas(input: { tiled: boolean; tool: boolean }): 'single' | 'panes' | 'tool'
}
export type GraphValue = string | boolean | number | { $keyword: string } |
  { readonly [field: string]: GraphValue }
export type Properties = Readonly<Record<string, GraphValue>>
export interface PaneAction {
  id: string
  label: string
  shortcut: string
  tone: 'accent' | 'danger' | 'warning' | 'info' | 'success'
}
export interface PaneProvider<Model extends object, View extends object> {
  slots: readonly string[]
  properties: readonly string[]
  actions: readonly PaneAction[]
  view(input: Model): View
  preview(input: { now: number; properties: Properties }): readonly string[]
  // The host binds the block and graph. All returned fields commit together.
  apply(input: { now: number; properties: Properties; action: string }): Properties
}

const sidebars = new Map<string, SidebarProvider>()
const layouts = new Map<string, LayoutProvider>()
const panes = new Map<string, PaneProvider<object, object>>()
function register<T>(registry: Map<string, T>, key: string, provider: T) {
  if (!key || registry.has(key)) throw new Error('Duplicate or missing workspace key')
  registry.set(key, provider)
}
export const Workspace = Object.freeze({
  registerSidebar(key: string, provider: SidebarProvider) {
    register(sidebars, key, provider)
  },
  registerLayout(key: string, provider: LayoutProvider) {
    register(layouts, key, provider)
  },
  registerPane<Model extends object, View extends object>(
    key: string, provider: PaneProvider<Model, View>
  ) {
    register(panes, key, provider)
  },
})

function lookup<T>(providers: Map<string, T>, key: string) {
  const provider = providers.get(key)
  if (!provider) throw new Error('Missing provider ' + key)
  return provider
}

// Entry point for the build-time linked workspace bundle only.
export function dispatch(request: string): string {
  const { key, method, input } = JSON.parse(request)
  switch (method) {
    case 'sections': return JSON.stringify(lookup(sidebars, key))
    case 'tabs': return JSON.stringify(lookup(layouts, key).tabs(input))
    case 'arrange': return JSON.stringify(lookup(layouts, key).arrange(input))
    case 'canvas': return JSON.stringify(lookup(layouts, key).canvas(input))
    case 'describe': {
      const { slots, properties, actions } = lookup(panes, key)
      return JSON.stringify({ slots, properties, actions })
    }
    case 'view': return JSON.stringify(lookup(panes, key).view(input))
    case 'preview': return JSON.stringify(lookup(panes, key).preview(input))
    case 'apply': {
      const provider = lookup(panes, key)
      if (!provider.actions.some(item => item.id === input.action))
        throw new Error('Unknown pane action')
      const patch = provider.apply(input)
      for (const field of Object.keys(patch)) {
        if (!provider.properties.includes(field)) throw new Error('Undeclared property')
      }
      return JSON.stringify(patch)
    }
    default: throw new Error('Unknown workspace method')
  }
}
