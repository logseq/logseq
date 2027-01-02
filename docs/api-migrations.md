# Plugin API Migrations

## Desktop asset file management commands

The desktop host's internal asset-file command channel now accepts two additive
management operations in addition to the existing backup command. A request
`[repo, ["list"]]` returns entries encoded as `[relative-path, ctime-ms]` pairs
for files below the graph asset directory. A request `[repo, path, "delete"]`
deletes that relative file path and returns `nil`. Both operations are internal
host commands rather than plugin APIs; older hosts simply do not expose them,
and callers that support browser assets must keep the existing OPFS
implementation as the browser path.

## Right sidebar removal

The right sidebar no longer exists. Pages and blocks open beside each other
in split panes instead. These APIs are removed without a replacement layer:

- `logseq.App.setRightSidebarVisible`, `logseq.App.clearRightSidebarBlocks` and
  `logseq.Editor.openInRightSidebar`.
- `logseq.Experiments.registerSidebarRenderer`.
- `logseq.App.openInSidebar`, `logseq.UI.panel` and `logseq.UI.registerPanel` in
  QuickJS plugins. Host operation 42 is retired. Surface descriptors must have
  `kind: "popup"`.
- The external commands `logseq.sidebar/clear`, `logseq.sidebar/open-today-page`,
  `logseq.ui/toggle-contents` and `logseq.ui/toggle-right-sidebar`.
- The `:sidebar` field of `:default-home` in `config.edn`.

`logseq.App.onSidebarVisibleChanged` now reports only the left sidebar. A plugin
that rendered a panel can register a popup:

```js
await logseq.UI.popup({ key: 'main', title: 'Outline' }, view)
```

## Selection placement identity in editor history cursors

Selection-only entries in `editor-cursors` can now include an optional
`selected-hosts` list. Each entry contains `block/uuid`, `host/uuid`, and
`scope`, preserving whether a displayed UUID denoted the ordinary block or a
particular embedded occurrence. The field is additive: older producers may
omit it, and consumers that do not implement editor selection history can
ignore it. Host integrations that snapshot and replay editor cursors must
preserve the field so undo/redo does not retarget structural operations from
an embed host to the displayed source block.

## Grouped route navigation in undo results

Worker undo/redo results for user data transactions can now include the
existing `ui-state-str` field when pure route navigation followed that
transaction. The route snapshot is applied together with the data inverse in
one undo/redo step instead of consuming a separate keypress. `ui-state-str`
payload encoding is unchanged, and standalone UI-state history entries still
use the same result shape. Downstream host integrations that implement their
own history UI must treat `editor-cursors` as the marker for a data-history
result; a result containing both `editor-cursors` and `ui-state-str` requires
both data restoration and route restoration.

## Portable surface layout and pen cursor primitives

Declarative plugin `row` and `column` nodes accept optional directional
padding (`paddingHorizontal`, `paddingVertical`), main-axis alignment
(`main: "start" | "center" | "end" | "space-between"`), and viewport-relative
dimensions (`widthViewport`, `heightViewport`, fractions greater than 0 and at
most 1). Rows additionally accept `flexWrap: true`. Canvas nodes accept
`cursor: "pencil"` for host-owned drawing affordances. All properties are
additive and optional; existing plugin trees need no migration. For example,
a drawing toolbar can use
`ui.row({ widthViewport: 1, main: "center", flexWrap: true }, children)` and a
drawing surface can use `ui.canvas({ cursor: "pencil", children })`.

## Graph view removal

The unimplemented graph-view surface has been removed from the LUI application:
the `go/graph-view` command and its `g g` default binding are no longer
registered, and the db-worker no longer exposes the `thread-api/build-graph`
endpoint. Consumers must stop calling `thread-api/build-graph`; there is no
replacement endpoint because graph visualization is not part of the current LUI
surface. Existing graph data remains unchanged.

## Plugin hover and rendered-image capabilities

`linkHover` subscriptions no longer require any capability beyond the event
subscription itself. Hover payloads carry only the gesture phase, the anchor
URL and rendered label text, and viewport geometry — no graph data beyond what
the reader already sees on screen, the same exposure class as macro-render
occurrences. Plugins do not need to declare `graph_read` for hover UI.

Remote images emitted by plugin render trees are fetched with the same domain
and private-network policy validated by the host. A private-address image is
loaded only when the matching manifest network grant includes private-network
access. Plugin image redirects are not followed, because a redirect target was
not validated against the manifest; treat 3xx image responses as unavailable
or use a final allowlisted URL.

Stream chunk batching is time-bounded as well as size-bounded. Low-volume or
SSE-style streams can observe small chunks while the response remains open,
and complete UTF-8 bytes buffered before a timeout or transport error are
delivered before the terminal error event.

## Chrome contribution invocation payloads

Chrome contribution handlers registered through
`Editor.registerBlockContextMenuItem` (and the other chrome kinds) now receive
the invocation event payload the host passes to the registered callback.
Block-context-menu invocations carry `{blockUuid}` for the context block;
payload-free kinds (toolbar, shortcut, command palette) pass `undefined`.
Previously the portable QuickJS SDK dropped the second callback argument, so
handlers always observed `undefined`. No plugin changes are required: handlers
that ignored the argument are unaffected, and handlers that expected the
documented event now receive it.

## Portable plugin network capability

Portable QuickJS plugins can declare the `network` capability together with a
`network.domains` manifest allowlist. Such plugins can use
`logseq.Network.fetch(request)` for a bounded buffered HTTP(S) response and
`logseq.Network.fetchStream(request, handlers)` for stream lifecycle events.
Requests are host-mediated; plugins do not receive raw sockets or ambient fetch
access. Redirects are returned as 3xx responses rather than followed across the
domain allowlist.

The wire protocol adds host operations 56 and 57 and a `network` event kind.
Stream registration resolves with `streamId`; response, chunk, done, and error
notifications arrive as later event invocations. Older hosts do not implement
the operations, and older plugins are unaffected because the capability and SDK
calls are additive and opt-in.

Stream handles now expose `cancel()`. The wire protocol adds host operation
59 (`networkCancelStream`); cancellation is additive and optional for older
plugins. Hosts batch socket reads into protocol-sized chunk events after the
first progressive bytes, so plugins must not treat socket segmentation as a
semantic chunk boundary. Renderer-shaped macros (`{{renderer :name,...}}`)
may mount before plugin activation and resolve when the owning plugin finishes
activating rather than permanently falling back to raw macro text.

## Demo graph removal

The All Graphs menu updates its Delete local graph action for Demo as the
local graph list changes. Adding another local graph enables the action, and
removing the last other local graph disables it, even while the menu is open.

## Graph Markdown export indentation

Graph Markdown export honors the effective `:export/bullet-indentation`
setting. Nested bullets use tabs by default. For example, set
`:export/bullet-indentation :four-spaces` to use four spaces per level.

## Graph Markdown export archive layout

Whole-graph Markdown exports write journal files using the file-graph journal
convention `journals/yyyy_MM_dd.md` instead of naming them after the visible
journal title. Ordinary pages are written below `pages/` (for example,
`pages/foo.md` instead of the former archive-root `foo.md`). This keeps an
ordinary date-named page distinct from a same-titled journal in the archive,
and the Notes-folder importer treats the explicit non-journal file as the
owner of that file's blocks.

Ordinary-page filename stems percent-encode only the structural characters
`.`, `/`, `\`, and `%` as uppercase `%2E`, `%2F`, `%5C`, and `%25`; all other
bytes, including UTF-8 bytes and spaces, remain literal. For example, a page
titled `contents.planning` is exported as `pages/contents%2Eplanning.md`, and
`100% sure` is exported as `pages/100%25 sure.md`. The encoding is injective
because literal percent signs are themselves escaped. The Notes-folder
importer percent-decodes these stems after applying its legacy extension and
dot handling, so encoded dots remain title text rather than namespace syntax.
Encoded slashes keep the entry in one archive path component; because `/` is
Logseq namespace syntax, the decoded title still imports as that namespace.
Downstream consumers that enumerate Markdown export entries must not treat an
ordinary-page filename stem as the literal page title without reversing this
encoding.

The canonical journal stem does not encode the graph's journal title format.
When that format differs from the default `MMM do, yyyy`, the export also
contains `logseq/config.edn` with `:journal/page-title-format` so the
Notes-folder importer canonicalizes journal files and journal links with the
same visible title. Downstream consumers that enumerate Markdown export
entries must not assume that every entry is a flat title-based Markdown file.

Ordinary-page filenames are bounded in UTF-8 bytes so extraction never
exceeds the 255-byte filesystem component limit: if the complete encoded
filename including `.md` would be longer than 255 bytes, the stem instead
becomes the longest raw-title prefix (truncated at a UTF-8 character
boundary) whose escaped form fits the budget, followed by `%2D` and a
16-digit hexadecimal FNV+DJB digest of the full original title. Ordinary
stems leave hyphens intact and escape literal percent signs, so they cannot
produce the reserved `%2D` separator. Distinct titles share a
truncated stem only through this digest, so two long titles with the same
visible prefix still export as distinct files. Such files carry the full
original title in a file-head `title::` Markdown property, which the
Notes-folder importer already prefers over the filename and absorbs as page
metadata without creating a visible property or block. Titles within the
byte budget keep the plain reversible encoding and gain no `title::` line.
Downstream consumers must read the `title::` property as the page title when
present and must not treat the bounded digest stem as a reversible encoding.

## Graph name conflicts

Creating or importing a graph checks name conflicts against local graphs,
in-progress imports, and known cloud graphs for the signed-in account. The
comparison uses Unicode lowercase semantics in the browser and native host.
For example, a shared cloud graph named `Équipe` reserves the name `équipe`
even before a local copy is downloaded.

## Existing graph name suggestions

Add Existing Graph suggests the selected folder's name for a folder or
SQLite backup. It uses the SQLite filename stem when the picker does not
provide a folder name and the archive filename stem for ZIP backups.
Encoded storage names and the leading `logseq_db_` prefix are decoded for
display. For example, `~C3~89quipe/db.sqlite` and `logseq_db_Équipe.zip` both
suggest `Équipe`. A filename like `Notes~2FArchive.zip` keeps its literal
`~2F` because a slash would make the suggested graph name invalid.

## Unicode filenames in graph ZIP exports

Graph ZIP backups and Markdown exports mark non-ASCII UTF-8 entry names in
both ZIP headers. Standard extractors preserve filenames such as
`assets/附件.png` and `笔记.md`. On the web, Markdown ZIP payloads are also
encoded as UTF-8, and restoring a backup decodes UTF-8 archive names before
writing local assets.

Restoring a backup with an invalid UTF-8 filename marked as UTF-8 fails
before importing the database or writing attachments.

## Collaborator list refresh

The Collaborators dialog and settings pane keep loaded members visible while
refreshing after an invitation or removal. If the refresh fails, Refresh
retries the list request without repeating the invitation or removal.

## Collaborator avatar email privacy

The collaborator avatar's accessible email label now honors the graph's
`:ui/mask-email?` setting. The label is masked by default and updates when the
setting changes. For example, `:ui/mask-email? false` exposes the full address.

## Collaborator member email privacy

The Collaborators dialog and settings pane mask member email addresses by
default. Each member with an email address has a Show or Hide email address
button. For example, changing `:ui/mask-email?` to `false` shows full addresses
and removes the buttons. Turning masking back on clears temporary reveals.

## Collaborator button availability

The header shows the Collaborators button as soon as the worker reports a Sync
graph ID for the current graph. For example, a signed-in user can open the
members dialog while the Sync connection is still starting. Uploading the open
graph also makes the button available as soon as the worker returns its new
Sync graph ID.

Changing the Sync server also updates toolbar eligibility. For example, the
button disappears when a user who has Sync access only through a custom server
resets that server.

## Collaborator panel graph and account context

The Collaborators dialog and settings pane reload the member list when the
active graph or signed-in account changes. For example, switching to another
graph while a member lookup is pending shows only the new graph's members.
Signing out clears the open list.

## Native cloud download attachments

Native desktop cloud downloads fetch missing graph attachments after importing
the snapshot and before opening the graph. An individual attachment failure
still allows the graph to open.

## Native cloud download authentication

The native desktop download daemon renews the Logseq Sync login when needed before
requesting a graph snapshot. If renewal fails, the download releases the
target so it can be retried after the user signs in again.

## Cloud graph download schema version

Both graph download entry points pass the selected cloud graph's schema
version to the worker. The snapshot request proceeds only when the major
version matches the worker's schema. For example, a 65.36 worker can
download a graph listed as 65.38, while a graph listed as 66.0 or without a
version shows a download error.

`ui/download-remote-graph` takes the schema version string or `nil` after
the sync configuration. The UI transports forward it as the fifth argument
to `thread-api/db-sync-download-graph-by-id`, following the existing
`fresh?` argument. Existing worker calls with three or four arguments use
the original download behavior.

## Graph access token authentication

Listing, creating, and revoking graph access tokens in Settings now renews
the Logseq Sync login when needed, including when no local graph is open.

## Collaborator removal confirmation

Remove Access and Leave confirm success only when the Sync server acknowledges
the member deletion with `{"ok":true}`. For example, an HTTP 200 response with
an empty object displays the action's existing error message.

## Cloud graph deletion acknowledgement

All Graphs confirms a cloud deletion when the Sync server returns the selected
`graph-id` with `"deleted": true`. For example, a response with `"deleted": false`
displays the existing deletion error and leaves sync running.

## All Graphs cloud refresh availability

The cloud Refresh button stays disabled while the current account's cloud
list is loading. For example, opening All Graphs with cached cloud rows
keeps Refresh disabled until the automatic request finishes, including
when the request fails.

Confirming a cloud deletion or leaving a shared graph uses the same loading
state. For example, Refresh stays disabled while the server processes the
removal and becomes available again after the removal and any follow-up list
request settle.

The graph switcher uses the same loading state for the current account.
Opening it while a cloud list request is pending shows its loading indicator
and skips the redundant request. Refresh becomes available again when the
pending request finishes, including after a failure.

Native desktop starts loading the cloud list when saved sign-in is restored at
launch. Local graph startup can finish while that request is pending. For
example, opening All Graphs during startup uses the pending request for the
current account.

## All Graphs cloud dates

Owned and shared cloud graphs in All Graphs display and sort by the local
last-opened date, local creation date, or the Sync server's creation date, in
that order of precedence. When multiple cloud graphs share a name, only the
row matching the local graph's remembered ID inherits its local date. For
example, an undownloaded shared graph with the same name as a downloaded
owned graph displays its own cloud creation date.

## All Graphs upload action availability

All Graphs updates the local upload action when the login session or current
graph changes. For example, an eligible account can sign in with All Graphs
open and find the upload action in the current local graph's menu.

## All Graphs cloud refresh on account change

An open All Graphs view fetches the cloud list when the app announces a new
signed-in session. For example, completing sign-in from All Graphs shows
the account's cloud graphs without reopening the page.

## All Graphs row activation during a cloud download

Activating a graph name in All Graphs leaves the current view in place while
a cloud graph download is active. For example, to switch to a local graph
or a cloud graph with a local copy, activate its row after the download ends.

## Cloud graph list worker request

`thread-api/db-sync-list-remote-graphs` accepts `[app-state, sync-config]`
when the caller supplies the current authentication state and sync server
configuration. The worker applies the snapshot and checks token freshness
before fetching the list. For example, All Graphs uses this form to refresh
after Leave when the native desktop has no graph daemon. Calls with
`[]` continue to use the worker's existing state and configuration.

## Cloud graph encryption metadata

The graph list treats a missing `graph-e2ee?` field as enabled, matching
master. For example, a listed graph without this field shows a lock and
uses the encrypted download flow. Sync servers can send `graph-e2ee?: false`
to identify an unencrypted graph.

## macOS contextual menu on block links

Rendered links inside native blocks and hover previews outside modal dialogs
expose the AppKit `AXShowMenu` action.
For example, VoiceOver's Control+Option+Shift+M opens the same block menu as
right-clicking a rendered page reference.

## Linux and Windows modal accessibility

While a native SDL modal is open on Windows, the UI Automation tree exposes
the active dialog and its owned popovers. Background controls return after
dismissal. If no control has keyboard focus on entry, UI Automation reports
focus on the dialog. In Settings, the first Tab still moves focus to General.

While a native SDL modal is open, the Linux AT-SPI tree exposes the active
dialog and its owned popovers. Background controls return after dismissal.
For example, the main Logseq toolbar leaves the AT-SPI tree while Settings
is open, and its controls are available again when Settings closes.
If a modal opens without a focused control, AT-SPI first reports the
dialog as focused. In Settings, the first Tab then moves focus to General
in the usual keyboard order.
The Sync Server URL and Publish Server URL dialogs expose their translated
headings as accessible names through the shared dialog label property.
When Settings is opened from the More menu, closing Settings restores
keyboard and AT-SPI focus to the More button while it is available.

## Linux context menu accessibility

AT-SPI exposes a `show-menu` action with the localized label **Show block
menu** on block links and on block text and headings that expose `press`
for editing, outside modal content. For example, invoking `show-menu` on a
heading opens the same block menu as right-clicking the heading. The
existing `press` and standalone **Edit block** actions retain their order.
Clients can discover the stable name through `GetName` and invoke the
corresponding index with `DoAction`.

Page titles expose the same stable `show-menu` action with the localized
label **Show page menu**. For example, invoking the action on an earlier
journal title in the feed opens that journal’s menu.

A rendered formula in editable block content exposes `edit-block` (**Edit
block**) and, outside modal content, `show-menu` (**Show block menu**). For
example, `edit-block` on a block displaying `$x^2$` focuses the block editor,
where `GetText` returns the source including its dollar delimiters.
The formula's pointer context menu still provides **Copy to clipboard**.

Cloze toggles within block content also expose **Show block menu** outside
modal content. For example, invoking `show-menu` on a revealed formula
cloze opens the same block menu as right-clicking its opening bracket.
The toggle's `press` action still reveals or hides the answer.

## Linux and Windows page title editor accessibility

While a native SDL page title is being edited, its focused text node exposes
the AT-SPI `Text` and `EditableText` interfaces. For example, an assistive
client can read the current draft with `GetText`, move the caret with
`SetCaretOffset`, and insert text with `InsertText`. The title still commits
through the editor's usual Enter or blur behavior.

On Windows, the focused title editor exposes UI Automation `ValuePattern`
and `TextPattern`. A client can read or replace the live draft with
`ValuePattern` and read its text and selection with `TextPattern`. The draft
commits through the same title editor.

## Linux code block editor accessibility

A focused native code block exposes its live code and selection through
AT-SPI `Text` and supports `EditableText` when writable. For example, an
assistive client can use `SetCaretOffset` to move within a fenced block's
code body and `InsertText` to edit it. Accessibility edits use CodeMirror's
undo history and the block's existing autosave path.
Clients can also use `GetCharacterExtents`, `GetRangeExtents`, and
`GetOffsetAtPoint` over the visible code. Offsets still refer to the full
source, including text hidden by a fold.
The focused editor also exposes `fold-code` (**Fold code**) and
`unfold-code` (**Unfold code**) through AT-SPI `Action`. Place the
caret on a foldable line with `SetCaretOffset`, find the action by
`GetName`, and invoke it with `DoAction`. These actions use the same
selection-based commands as CodeMirror's keyboard shortcuts.

The editor also exposes the `show-menu` action (**Show block menu**) for
editable blocks in the outliner. It opens the block's commands, including
**Copy block ref**.

## Linux block disclosure accessibility

The native outliner exposes the chevron for a block with children as a
list item named **Block children**. AT-SPI clients can read its expandable
and expanded or collapsed states with `GetState`. The `press` action still
toggles the block. Clients can also discover the current `expand` or
`contract` action with `GetName` and invoke it with `DoAction`. For
example, invoking `contract` on an expanded chevron removes that block’s
children from the accessibility tree.

## macOS modal accessibility

While a native SDL modal is open, the AppKit tree exposes the active dialog
and its owned popovers. Background content returns to the tree after dismissal.
For example, VoiceOver navigation in Settings stays in the Settings controls.
If a confirmation opens over Settings, it owns the accessibility tree and
keyboard focus until dismissed, then returns focus to the initiating control.
AppKit publication and actions use the same frontmost modal as native input.
When a modal opens without focusing a control, AppKit reports the modal
itself as focused until keyboard focus enters it. For example, Command+Comma
exposes Settings as the initial accessibility focus, and Tab enters the
Settings controls.

## macOS native Settings shortcut

On the macOS SDL host, Command+Comma opens Settings through the application
menu. When SDL also delivers the same keystroke to Logseq's keymap, the
Settings shortcut processes it once. For example, Command+Comma leaves
Settings open whether it was closed or already on screen.

## Linux native system appearance

On the Linux SDL host, System mode follows the desktop color scheme on
startup and as it changes. If SDL reports no preference, System uses Light.
Explicit Light and Dark selections override the desktop preference.
For example, switching the desktop from Light to Dark with System selected
applies the dark palette to the open window.

## Wayland native clipboard

On native Wayland, the SDL host reads and writes text and block clipboard
formats through its focused Wayland connection. For example, copying text
from a Wayland text editor and pasting it into a Logseq block now inserts it
at the caret. Logseq block copies still offer plain text, HTML, and
`application/logseq`. Copies retain Logseq's in-app block clipboard if
the compositor falls back to plain text. Native block cuts send
`"require-rich": true` in the `clipboard-write` request alongside
`text`, `html`, and `logseq`. On Wayland this fails the write if the
compositor cancels the rich selection during publication, leaving the source
blocks in place. Omit `require-rich` for ordinary copies. The response format
is unchanged.

## Linux native media controls

The Linux SDL host exposes Mute and Unmute for the audio and video
transports it draws. The control applies to the current player without
pausing or seeking. For example, muting an HTTP audio asset before pressing
Play starts it muted. Media rendered in a WebView uses its embedded controls.

Local videos played by the Linux SDL host expose **Enter fullscreen** after
Mute in the tab order and through AT-SPI. Press **Exit fullscreen** or Escape
to return to the inline video. Both views use the same player, so playback
position and mute state carry across. If the player fails to open or reports
a fatal stream error, the native media controls become unavailable.

## Native PDF viewer

The SDL viewer prompts for a password before displaying protected PDFs.
Submitting an incorrect password opens a fresh prompt. Dismissing the
prompt cancels the open request. A reopened or detached viewer may prompt
again because the password is not saved with the asset or sent to other
processes.

The native PDF extension scrolls through adjacent pages and reports the current
page through `pdf-scroll-page` with `page` (one-based) and `pageRequest` (the
current navigation revision). Persist the page from this event and echo it in
`page` without increasing `page_request`. For an explicit jump, for example
from the pager or a bookmark, publish the target `page` and increment
`page_request` so the host moves the viewport.
During scrolling, the pager and saved page follow the page with the greatest
percentage of its area visible, including horizontal clipping. Wheel input
that leaves the viewport at a scroll boundary preserves the current page.
A fully visible current page remains current. Other ties in whole percentages
go to the earlier page. For example, a page with 60% of its height and 40% of
its width visible ranks below a page with 30% of its height and all its width
visible.

The native PDF viewer respects the saved Next Page and Previous Page shortcuts,
including disabled bindings. The defaults are Alt+N and Alt+P (Option+N and
Option+P on macOS). Shortcuts use the same page navigation as the Next and
Previous buttons, starting from the page shown in the pager. For example,
Alt+N on page 2 of 3 requests page 3. At the first or last page, the shortcut
preserves the current page if there is no adjacent page in that direction.
Close PDF also follows the saved binding. Alt+X (Option+X on macOS) defaults
to the same action as the Close button and publishes the existing
`pdf-close` event. For example, `{:pdf/close []}` disables the shortcut.
PDF Find follows the saved `pdf/find` binding and toggles the finder through
the existing `pdf-panel` event. Alt+F (Option+F on macOS) is the default.
For example, `{:pdf/find ["alt+j"]}` rebinds it and `{:pdf/find []}` disables it.
Editable fields and active modal dialogs keep keyboard input.
A PDF shortcut prefix can also begin a global shortcut. With Next Page
bound to `g PageDown`, `g h` can still navigate Home. A completed PDF
shortcut takes precedence over the All Pages scroll default. For example,
a PDF Next Page binding of PageDown turns the page with an All Pages cell
focused. Holding the key repeats the PDF action and keeps keyboard input
with the PDF at the document boundary. Unbound PageDown can scroll the table.
Native PDF shortcut chords allow less than 1.5 seconds between strokes,
matching the hosted viewer. A repeated keydown can complete a chord such as
`n n` within that window.

Ctrl-wheel or Command-wheel over the PDF zooms around the pointer,
clamped by the scroll boundaries. The host reports the resulting numeric
scale through the existing `pdf-scale` event. Ordinary wheel input scrolls.

The SDL host publishes `pdf-pager-layout` with `top` and `right` offsets in
logical pixels from the viewer's edges and a `pageCount`. When the pager has
no visible slot, the event omits those fields. Submit a positive page number
through the existing explicit navigation path, clamped to `pageCount`.
Clicking the drawn PDF surface releases text-field focus so PDF keyboard
shortcuts are available again. Focusing the search or page input routes
text editing shortcuts back to that field.
After clicking the PDF surface, Home and End scroll to the top or bottom of
the document. The existing `pdf-scroll-page` event reports any change in the
visible reading page.
Space and Shift+Space scroll the PDF down or up by the same amount as
PageDown or PageUp. A control that gains focus after the PDF click keeps Space.

On macOS, a space in a PDF search query can match a line break within a page.
For example, searching for `total due` highlights both words when one line
ends with `total` and the next starts with `due`. This reports one match
through the existing `pdf-find-result` event.

PDF search also joins words split by a hyphen at the end of a line when
PDFKit or PDFium identifies the wrap.
Searching for `international` finds `inter-` followed by `national` on the
next line as one match and highlights both fragments. Hyphens within a line
remain searchable as written.

PDF outline navigation applies an explicit positive zoom from an `/XYZ`
bookmark using the viewer's existing scale setting. A null or zero zoom
keeps the current scale. Outline entries in `pdf-panel` still report
`destination` as `[page, x, y]` and may include a sibling `zoom` multiplier.
For example, `"zoom": 2` requests 200%. `Host_pdf.destination` exposes the
same optional multiplier as its fourth tuple element.
Large pages can render at reduced raster resolution while retaining their
displayed zoom and scroll coordinates.

Navigating to a native PDF annotation from a linked reference or the
Highlights panel briefly fades in the destination highlight. Other
highlights on the page keep their usual appearance.

Hold Command or Shift when starting a drag on a PDF that supports
annotations to capture an image area. The shortcut uses the same color
menu as the Area highlight toolbar mode.

Native PDF text selection reads the range between drag endpoints in document
order, including when the drag is reversed. Copy text and Command+C on macOS
or Ctrl+C on Linux and Windows copy the same selection while the menu is
open. With Auto-open context menu disabled, the selection remains painted and
Command+C or Ctrl+C copies it. Hold Alt (Option on macOS) when releasing the
drag, or right-click selected text, to open its menu manually. Escape, a new
left click, an outside click, and explicit page navigation clear the selection.
A drag between two visible pages offers Copy text. Annotation
positions continue to be stored per page. The native `Host_pdf.selection_across_pages`
helper accepts ascending one-based pages with normalized top-left endpoint
coordinates and returns text fragments in document order. For example, pass
`(1, (0.5, 0.8))` and `(2, (0.4, 0.2))` for a range from page 1 to page 2.
`Host_pdf.selection_across_pages_json` accepts the same endpoints and returns
one JSON selection per page, including empty pages, in ascending page order.
Each entry contains `text`, `bounding`, and normalized top-left `rects`, using
the same schema as `Host_pdf.selection_json`.

Settings opens the shared metadata dialog through `pdf-metadata`. The `rows`
array contains the PDF format version, catalog language, and available Info
values from the native PDF backend (PDFKit or PDFium). The native dialog and
Copy all use the same fixed display order, with Info fields ordered Title,
Author, Subject, Keywords, Creator, Producer, CreationDate, and ModDate.
Consumers should look up rows by key. The PDF's Info dictionary order and
pdf.js clipboard order are independent of this display order.

The native host checks linearization in the file header and reads the
encryption filter and structural flags from bounded cross-reference and
dictionary reads. When the reader verifies that an entry is missing or
null, the encryption filter is null and the applicable flags are false.
`EncryptFilterName`, `IsAcroFormPresent`, `IsXFAPresent`,
`IsCollectionPresent`, and `IsSignaturesPresent` can be omitted when their
trailer, dictionary, or value cannot be resolved, for example when a
required object is in an unsupported object stream. `Trapped` and `Custom`
from pdf.js Info are omitted from the native dialog.

Native Popout uses independent processes. A detached viewer starts on the
embedded viewer's page and navigates independently. Dock closes the detached
viewer. Web moves the viewing session between its parent and child windows.

## LUI route publication

`App.onRouteChanged` for page, journal and All Pages navigation runs after
the destination and its initial view data are published. When a route opens
by name or UUID, use the callback to read the committed destination. For
example, call `logseq.Editor.getCurrentPage()` inside the callback when
handling page navigation. The callback payload is unchanged.

## All Pages table snapshots

Send `:all-pages-table? true` in the context for a flat `:view-data`
resource with feature type `:all-pages` to receive `:table-rows` in sort
order. Each row is an array containing the UUID string, entity ID, page
name, title, backlink count, tags, creation time, and update time, in
that order. An unavailable cell value is `nil`.
Pass `:initial-row-count` (1–1,000) and optionally `:row-offset` to
request a window of cells. The response's `:count` is the total.

For example, request `[:view-data view-uuid {:feature-type :all-pages
:all-pages-table? true :initial-row-count 64 :row-offset 100}]` for up to
64 rows starting at index 100. Size the scroll range from `:count`.
The option applies to ungrouped views only.

The virtualized All Pages table on Web and the SDL desktop host keeps the
current viewport visible during a window request and moves to the requested
offset when its rows arrive. Wheel, Home, End, and scrollbar dragging all
request windows by position. On both hosts, the thumb shows the requested
position during a drag.

## Closed property choice labels

The properties UI displays an untitled closed choice using its typed
`:logseq.property/value`, matching Master's closed-value content rule. Numeric
choices such as `{:db/id 80 :logseq.property/value 19}` display as `19` in
Available choices and the property value picker. For recognized built-in idents,
the existing localized built-in display title takes precedence. Otherwise,
`:block/title` takes precedence over the typed value, then `:block/name`.
Choice entity identities, saved values and worker wire maps are unchanged;
no downstream migration is required.

## Query-builder property value choices

`thread-api/get-property-values` now preserves the content type of referenced
property values and defaults in `:label`, matching Master. A numeric value block
with `:logseq.property/value 19` produces `{:label 19 :value {:db/id ...}}`
instead of a nil label. String titles and the `:value` identity map are unchanged.
Consumers must retain typed labels when constructing query arguments rather than
coercing them to display strings.

The query builder prefers closed values, using `:block/title` or
`:logseq.property/value` as string choices, and otherwise uses the typed labels
of used values. Its unrestricted choice uses the existing `:view.table/select-all`
translation; selecting it still emits a property clause without a value argument.
No downstream call-site migration is required.

## Experimental native interaction corrections

The experimental SDL host on macOS exposes the retained LUI tree through
AppKit accessibility. For example, an accessibility client can perform
`AXPress` on the Search button, then query the application's
`AXFocusedUIElement` for the search field. These actions use the existing
LUI control events and require no downstream call-site changes.

The experimental macOS host disables automatic titlebar movement before input
delivery. A stationary header press leaves the window in place; dragging a blank
header region starts native window dragging after four points of movement.
Controls keep their normal press behavior. No application migration is required.

Selection-toolbar Set tags, Set property and Unset property now use compact
popups below their measured trigger rectangles instead of centered dialogs.
Measurements complete before the toolbar unmounts, and stale measurements cannot
open a picker after the selection changes. Batch checkbox property selection now
opens explicit True/False choices instead of immediately assigning `false`.

Internal property callers may pass a measured placement when opening a known
property; omitted placement preserves the centered command fallback:

```ocaml
Properties_dialog.open_for_block_with_property ~scope
  ~placement:(Properties_dialog.Anchor_rect (x, y, width, height))
  ~uuids first_uuid ~ident:"block/tags"
```

Page-title disclosure eligibility reacts to loaded property data as well as page
metadata. Tooltip layer guards use the runtime generation counter without local
shadowing. Native form labels now use the same wrapping width for measurement and
painting; buttons retain single-line captions.
The pinned native renderer also skips completely transparent popup frames, so
opening cmdk or Settings no longer paints an opaque blank shell before fading in.

## QuickJS property patches and plain-block creation

The DOM-free `Editor` adds `setBlockProperties`, `patchBlockProperties`,
`createBlock`, `insertBatchBlock`, `prependBlockInPage` and `appendBlockInPage`.
Every method requires `graph_write` in an active captured command invocation;
internal target/schema lookups do not require or grant `graph_read`.

`setBlockProperties` merges scalar assignments, preserving omitted keys. Patch
uses `null` to remove an assignment; initial properties reject `null`. Empty
maps are validated no-ops. Keys remain case-sensitive ASCII leaf names in the
trusted session's `plugin.property.<plugin-id>/<key>` namespace. Values are finite
numbers, strings and booleans; schemas remain cardinality-one
default/number/checkbox. No schema migration or reference-valued write is added.

Creation returns only `{ uuid }`, never a hydrated entity. Batch returns one
receipt per node in preorder, preserving root/child order. A node's multiline
content stays one block. UUIDs are host-generated except `createBlock`'s validated
optional `customUUID`; batch `keepUUID: true`, node UUIDs and custom UUIDs are
unsupported. Batch defaults to the target's last child, `sibling: true` means
after it, and `before: true` takes precedence and means before it. A page cannot
be a before/after target. Empty batch input still validates authority and placement.

Page-edge methods require an explicit existing page name, UUID, `{ uuid }` or
positive ID, and insert one first/last direct child. They never create a missing
target page, navigate, or infer today's page. Plain-block creation does not author
property-value/default-value/closed-value structures. Content references and tags
still use the normal parser and outliner path. One mutation shares newly minted
reference definitions across its new nodes: repeated missing bare and bracketed
hashtags reuse one case-sensitive tag-class identity. Existing references retain
normal UUID/exact-title lookup semantics. Staging never spans mutations or repositories.

```ts
const created = await logseq.Editor.createBlock(parentUuid, 'Task', {
  properties: { priority: 2, done: false },
})
await logseq.Editor.patchBlockProperties(created.uuid, { priority: null })
const receipts = await logseq.Editor.insertBatchBlock(parentUuid, {
  content: 'Parent', children: [{ content: 'Child' }],
}) // [parent receipt, child receipt], not legacy entities
await logseq.Editor.appendBlockInPage('Project', 'Last block')
```

Each creation call preflights the entire schema set and submits one bounded
semantic outliner operation list. A batch allows at most 32 new nodes and 32
aggregate property assignments, with at most 32 keys per map; existing string,
message, depth and invocation limits also apply to the expanded plan. Requests
are rejected rather than truncated or split. Missing schemas are prepared once
per key, and incompatible types across nodes fail before submission. An accepted
write is not rolled back if a later cancellation/freshness check rejects delivery.

Wire IDs are append-only: 25 is property patch (arity 2), 26 is create with
properties (arity 4), 33 is batch insert (arity 3), and 34 is shared page-edge
insert (arity 4). Set reuses 25; prepend/append share 34. Existing IDs, including
the separately allocated captured-read range 27–32, are not renumbered. No batch-6
alias, new worker endpoint, raw transaction channel or platform host is added.

## QuickJS captured tree, selection, property and page reads

Rebundle against the matching QuickJS host to use these portable extensions:

```ts
const tree = await logseq.Editor.getCurrentPageBlocksTree()
const selected = await logseq.Editor.getSelectedBlocks()
const score = await logseq.Editor.getBlockProperty(blockUuid, 'plugin.property.example/score')
const properties = await logseq.Editor.getPageProperties('Example')
const today = await logseq.Editor.getTodayPage()
const pages = await logseq.Editor.getAllPages()
```

The first two need both `editor_read` and `graph_read`; the remaining four need
only `graph_read`. They reuse the invocation's captured application services,
check freshness before and after asynchronous reads, and cannot select another
graph. No write, command or DB-query grant is implied or required.

Empty trees/selections and absent-graph catalogs return `[]`. Missing entities,
properties and today pages return `null`; an existing property-free page returns
`{}`. Today lookup never creates a journal. Selections use their owning
projection's order. The page catalog excludes hidden pages, projects metadata
only and sorts by UTF-8 title then entity ID; it has no repository argument.
Its return type is `PortablePageMetadata[]`: ID, UUID, name and title, with
optional creation/update timestamps, not legacy file-page fields such as
`format`, `type` or `journal?`.

Property names must be canonical qualified identifiers, optionally prefixed by
`:`. Property-map keys retain that prefix; values retain structured references
and arrays, with explicit properties overriding inherited defaults. Reads do
not flatten values to titles or IDs. Unsupported arguments reject rather than
silently approximating legacy behavior. The existing permission, stale-context,
cancellation and resource error codes still apply, including complete-result
limits instead of silent truncation.

The existing `thread-api/get-block-class-default-properties` worker read now
uses `logseq.property/scalar-default-value` for checkbox schemas, matching
property lookup semantics. Reference and many-valued defaults continue to use
`logseq.property/default-value`.

Shared OCaml callers use the corresponding `Plugin_broker.get_*` functions
and `Plugin_protocol.property_ident`. Wire methods 27–32 are additive; 25–26
implement the separately approved property-write design above. This read slice
adds no property mutation, worker endpoint or mobile host and does not depend
on the independently reviewed explicit tree/query or graph-write surfaces.
See the [QuickJS inventory](../libs/README.quickjs.md) for exact limits and
tree-field boundaries. Native headless evidence is not Web/WASM or mobile
runtime validation.
## QuickJS editor API v1

The DOM-free editor surface now includes `getBlockProperties`, `insertBlock`,
`updateBlock`, `upsertBlockProperty` and `removeBlockProperty`, alongside the
existing current-page/current-block/block reads. These are typed broker calls,
not legacy positional worker RPC. See the [SDK contract](../libs/README.quickjs.md#editor-graph-writes)
for supported insertion options, scalar property values and error codes.

The second batch adds `getPageBlocksTree`, `getBlockChildren`, `removeBlock`,
`moveBlock`, `createPage`, `renamePage` and `deletePage`. Existing insertion
supports before/after a sibling UUID through its target identity and placement
flags. Update now accepts a bounded `properties` patch: scalar values set
plugin-owned keys, `null` removes them, and omitted keys remain unchanged.
Tree reads require `graph_read`; every mutation retains `graph_write` and the
same captured command invocation. All mutations use existing worker outliner
operations; no worker endpoint or arbitrary transaction channel was added.

Move defaults to after the target, with `before: true` for immediately before or
`children: true` for first-child placement. Cycles are rejected. Create accepts
an optional `customUUID`, omitted/empty properties and `redirect: false`; omitted
redirect also means no navigation in this portable graph-only subset. Nonempty
initial properties, navigation and journal/class/schema creation are unsupported.
Rename rejects an existing destination page. Delete recycles rather than erases
permanently, so worker reads may still access recycled data. Active editing
blocks/ancestors and the active route page are protected from structural writes.
Create returns only an `{ id, uuid, name }` receipt, even when reusing a page;
full entity reads still require `graph_read` through `getPage`.
Journal, class and property page deletion is `Unsupported`; their worker paths
may permanently retract content instead of recycling it.

Reads keep their existing grants. Mutations need the new independent
`graph_write` grant and an active command invocation with captured application
write services; registration writes are `Unsupported`. A read-only loader cannot
load write-granted plugins. `graph_write` is reported in the immutable session
metadata only when actually granted, and does not grant reads.

This is not full legacy write compatibility. Block API page-name targets,
currently edited block replacement, inline properties, schema/entity-valued
property writes and unlisted options are not implemented. Property keys are
restricted to the calling plugin's namespace rather than arbitrary keywords.
Missing mutation targets reject; missing property reads return `null`.

Freshness and cancellation are checked before sending worker mutations. A
mutation already dispatched can still commit after cancellation or a context
change; there is no rollback or multi-call atomicity guarantee. UI reloads remain
deferred during the existing command invocation window. DB evaluator budgets
and true query cancellation remain deferred. Native/headless graph verification
does not establish GUI, Web/WASM, iOS or Android support; no DOM/WebView fallback
was added.

## QuickJS bound queries, block children, and linked references

The DOM-free target now exposes `DB.q(query, ...inputs)` as the exact read-only
Datalog alias of `DB.datascriptQuery`. Unlike the legacy iframe SDK's `DB.q(dsl)`,
it does not translate simple-query DSL strings. Keep values in `:in` bindings and
pass plain-data inputs separately; do not interpolate values into query text.
Both methods require `graph_read` and `db_query`. No transaction endpoint,
evaluator CPU budget, or true query cancellation is added.

`Editor.getBlock(uuid, { includeChildren: true })` preserves the root entity's
properties and adds recursive ordered children, including collapsed descendants,
through the existing worker tree read. Numeric IDs and `{ uuid }` also work.
The default/false option keeps the existing single-entity read. `getPage` retains
its existing identity/property semantics and rejects child expansion.

`Editor.getPageLinkedReferences(identity)` returns
`[PageEntity, BlockEntity[]][] | null`. Page names, UUIDs, `{ uuid }`, and numeric
IDs are accepted, including references to a block UUID. A missing target or
absent graph returns `null`; an existing target with no references returns `[]`.
References are grouped by source page, preserving worker result order within
groups. These reads need only `graph_read` and use the existing typed broker,
worker endpoints, captured context, value limits, and error categories.
`getCurrentPage` and `getEditingBlockContent` retain their existing captured
page/live unsaved-buffer semantics and grants. Late results reject as
`Stale_context`; retired invocations reject as `Cancelled`.

Property mutations are not part of this read-only slice. They will reuse the
independent graph-write/property-patch implementation after it reaches the base
branch, rather than copying its implementation here.

## QuickJS sibling navigation reads

`Editor.getPreviousSiblingBlock(identity)` and `Editor.getNextSiblingBlock(identity)`
now use the shared typed broker and existing worker sibling query. Both require
`Graph_read`, not editing, command, or DB-query authority. Entity IDs, UUIDs,
and `{ uuid }` are accepted; page names are not. Results are immediate siblings
under the same parent, not flattened tree neighbors. Boundaries, missing blocks,
and absent graphs return `null`; malformed input, denied permissions, stale
context and resource failures reject using the existing `PluginError` codes.
Application OCaml callers use `Plugin_broker.get_sibling_block` with a closed
`Previous_sibling`/`Next_sibling` direction and the same session/invocation.

## QuickJS session capability metadata

`logseq.baseInfo.grantedCapabilities` and the `ready` callback metadata now
contain an immutable snapshot of the host-created session's actual grants.
The broker remains the authority; the list does not grant access or establish
API/platform availability. New SDK bundles require this metadata from a matching
host and fail with `Unsupported` if it is absent. See the
[QuickJS API/permission inventory](../libs/README.quickjs.md) for names and limits.

## QuickJS registered editor commands

The DOM-free QuickJS target now supports explicitly registered editor commands.
Rebuild a plugin with `@logseq/libs/quickjs` and register during `logseq.ready`:

```ts
import logseq from '@logseq/libs/quickjs'

logseq.ready(async () => {
  await logseq.Commands.registerEditorCommand(
    { key: 'greet', label: 'Insert greeting' },
    async () => {
      const block = await logseq.Editor.getCurrentBlock()
      return [{ kind: 'insertText', text: block ? 'Hello' : 'No current block' }]
    }
  )
})
```

The application must load the bundle through `Plugin_host.load_command_plugin`
with the `Editor_command` grant. `Editor_read`, `Graph_read` and `Db_query`
remain separate grants; the example also requires the first two read grants.
Commands appear in the editor slash popup only after activation succeeds.
Keys are unique per plugin, use ASCII letters/digits/`-_.`, and are limited to
64 bytes. Labels are nonempty, control-free UTF-8, limited to 128 bytes.
Registration/callback storage is bounded by the existing 32-call budget;
initialization and reads consume that budget too. Registration after activation
is unsupported. Typed invocation failures (`Invalid_request`, `Unsupported`,
`Permission_denied`, `Stale_context` and ordinary `Runtime_failure` rejections)
retire only that invocation: the command remains registered and later
invocations receive a fresh editing snapshot. Unload, explicit cancellation and
`Resource_limit` remain terminal because the host cannot prove pending
microtasks or interrupted execution are quiescent; those paths retire the
runtime and withdraw its commands.

Each handler must return an explicit array (`[]` is valid; `undefined` is not).
Actions are `insertText`, `replaceBlock`, `showDatePicker` and `exitEditing`;
the latter two must be last. `insertText` uses the configured editor input
rules; `replaceBlock` replaces the whole editing block and is the coherent way
to rewrite that active buffer. While a slash command is reserved, the typed
slash trigger remains physically in the editor for coherence and validation,
but `Editor.getEditingBlockContent()` exposes the logical document with that
menu input removed. Results use the existing configured editor executor,
replacing the captured slash trigger only after validation. A one-use
application ticket protects the original editor/popup context, including
delayed configured UI.
The initial slice requires a noncomposing, collapsed editor selection.
Programs are not atomic DB transactions; cancellation cannot undo dispatched
saves. Existing read/query APIs remain available inside each invocation.

This is a new return-program API, not compatibility for imperative legacy
`Editor.insertBlock`, `Editor.updateBlock`, slash registration or arbitrary graph
writes. There is no DOM, CSS, WebView or executable UI-source fallback.
Native QuickJS is the implemented host; Web/WASM and mobile hosts remain future
work, as do automatic installation/discovery and DB evaluator cancellation.

## Asset upload placement

Uploads into nonempty blocks now insert siblings, not children. The worker's
`bottom?` option is used only for page/owner insertion (`sibling? = false`),
because bottom placement overrides sibling placement. Empty-block uploads still
replace their target; for example, dropping an image onto a text block inserts
the image after that block, while uploading without a block target appends it
to the page. The wire shape is unchanged.

## Linux animated GIF playback

Local and HTTP(S) GIFs animate in native Linux image blocks when the system
GdkPixbuf GIF loader is installed. A GIF with one frame or an animation above
the native decoder limits displays its first frame.

## Keyboard-layout shortcut names

Shortcut dispatch preserves valid letter/digit names from `KeyboardEvent.key`
instead of overriding them with the physical `code`. For example, QWERTZ
`key="z", code="KeyY", ctrlKey=true` dispatches `ctrl+z` (Undo), not Redo.
Modifier-corrupted glyphs still use the code fallback, including Ctrl+[ arriving
as Escape and Option+A arriving as å. Modifier-only events remain ignored.
Layout-key classification now precedes shifted-symbol normalization: Spanish
`key="&", code="Digit6", shiftKey=true` dispatches `shift+6`, not `shift+7`.
Without a physical code, shifted symbols retain the legacy normalization.

## Clearing custom stylesheets

Saving an empty or whitespace-only `logseq/custom.css` now removes the active
custom stylesheet immediately. Previously its old rules remained active until
reload. Saving unrelated files does not change the stylesheet.

## Graph-open custom stylesheet ownership

Custom CSS reset waits for the graph-open model publication before reading
`custom-css-url`. Switching from graph A with a URL to graph B without one reads
B's `logseq/custom.css`, rather than reusing A's URL. Delayed file reads from an
old graph or configuration are discarded. Missing CSS clears the stylesheet;
read failures still reject instead of silently substituting another graph's CSS.

## Rename route synchronization

Renaming the active title-routed page now resolves its quietly replaced UUID
hash immediately, so the router model and subsequent reloads use the UUID too.
For example, renaming `/page/Old%20title` keeps later reloads on the renamed page
instead of querying the removed title. A rename that finishes after navigation
does not redirect the newer route. Empty titles and failed writes do not navigate.

## Slash Query conversion after selection replacement

Simple Query takes its initial search text from the live editing buffer with the
slash trigger removed, preserving unsaved edits. Slash input over a selection
captures the full editing source before insertion instead.
For example, replacing `G5RegressionToken` with `/Query` and choosing Query
creates `Search: G5RegressionToken`, not `Search: /`. Advanced Query continues
to retain the slash-cleared live host title and create an empty code query.
Autosave while the menu is open does not replace this captured search text.
The slash-cleared title and captured search text are trimmed at conversion,
matching Master's command removal and save boundary. Appending ` /Query` to
`G5RegressionToken` therefore persists `G5RegressionToken`, without trailing space.
Conversion keeps the editor and its original buffer until every conversion write
succeeds, then clears editing without a competing save-exit write. A failed
initial or final write retains the buffer and re-arms autosave so unsaved text
can still be edited or retried.

Advanced Query removes the trigger from the live editor before starting its
asynchronous writes, as Master's command steps do. Clicking another block while
conversion is pending saves the cleaned host title, never `/Advanced Query`.
If conversion fails while that editor is still owned, its original buffer and
caret are restored for retry; completion never replaces a newer editor.

Slash input autopairs around selected text, as Master does. Selecting `chosen`
in `before chosen after`, typing `/Query`, and choosing Query seeds
`before chosen after` from the captured source, not the intermediate paired text.
The host cleanup also removes the paired closing slash after a typed command;
an existing literal slash after an unselected caret is preserved.

Conversion is not a single graph transaction, matching Master. A rejected final
write leaves the earlier cleaned host save and empty Query property committed;
Advanced Query also retains its earlier Query tag. The final query text, host
clearing, and code metadata are not committed on rejection. No rollback is
attempted: retry keeps the earlier property rather than deleting graph data that
may already be referenced. The retained editor buffer remains available to retry.

## Editing undo after a pending indent

An Undo shortcut during an in-flight structural edit waits for that edit to
finish before capturing its refresh owner. For example, Tab followed immediately
by Cmd+Z while editing restores the block's previous parent and recorded caret,
instead of discarding Undo when the indent publishes its refreshed page.
When no earlier navigation position is recorded, indent/outdent captures the
current caret before writing history. A clean `Indent child` block at offset 2
therefore returns to offset 2 after Tab then Cmd+Z. Existing Home/End start
positions remain authoritative.
Plain Arrow keys refresh the pending history cursor after moving, so Home then
Right twice before Tab and Undo restores offset 2 rather than the pre-Home caret.

## Structured paste undo caret

Paste snapshots the live caret before its transaction and consumes that snapshot,
not an older Home/End navigation cursor. Pasting at offset 4 in
`Nonempty destination` restores offset 4 on undo; redo still edits the last
inserted block at its end for copied subtrees and Markdown paste. A structured
single-block paste records offset 0 for Redo only when replacing an empty
destination. Into a nonempty destination it records the inserted block's end,
for both copy and cut, while Undo still restores the original caret.

Plain text pasted into one existing block records its live post-insertion caret
for Redo. Pasting OS text `Gamma single` into an empty block initially places the
caret at 12; Undo then Redo restores its text at caret 12. Copying the same text
as a structured Logseq block into an empty destination restores caret 0 on Redo;
into a nonempty destination it restores caret 12. These separate history paths
match Master; initial paste focus remains at the end.

## Zoom breadcrumb ancestor loading

Route loads and refreshes share the ancestor loader and explicitly request depth
1000, as Master's complete breadcrumb resource does. The worker's default depth
3 is not a page boundary: a fourth-level leaf must include its containing page
before its block ancestors. Empty ancestry stays empty; load failures propagate.

Zoom breadcrumb links now admit shrinking with a zero minimum width. Each link
is a block formatting context for its single-line, clipped ellipsis label;
long labels therefore remain inside their own link at narrow window widths
(for example, 560 px) instead of painting over the following breadcrumb.

## YouTube timestamp without a video

Choosing the slash YouTube timestamp command without a video clears and saves
the host block, matching Master's nil-macro insertion. An available player still
inserts its timestamp; a loading player retains the host prefix and warns.

## Quick Add submit accessibility

Quick Add's composed submit button supplies the localized "Add to today"
accessibility label. The web retained store requires a nonempty text or label
even when a button contains labeled children; without it the entire dialog batch
is rejected. Keyboard and command-palette entry points remain unchanged.

## Windows SDL editor IME composition

The Windows SDL host defaults to `SDL_IME_IMPLEMENTED_UI=composition`.
SDL sends preedit events for Logseq to draw inline. Windows displays the
candidate list. Launchers that explicitly set the SDL hint keep their
configured value.

## Native encrypted cloud graph creation

In the native desktop host, selecting encrypted Logseq Sync prepares the
account's encryption keys before enabling Submit. Enter obeys the same check.
For example, a first-time user can set an encryption password from New Graph
before opening any local graph. The form keeps the typed name while the
password dialog is open. If preparation fails, toggle encryption or Sync
off and back on to retry.

## Local graph upload loading state

While a local graph uploads to Logseq Sync, the main pane displays “Creating
remote graph…” in place of the current page. When the upload succeeds or fails,
the main pane shows the current route again. For example, starting an upload
from All Graphs returns to All Graphs when the request settles.

## Native toolbar graph upload

The native toolbar offers “Use Logseq Sync” for the current local graph
once its unsynced status is confirmed and the signed-in account is eligible.
For example, opening a local graph allows you to start upload from its
toolbar. The button opens the same confirmation as All Graphs. A same-name
graph in the cloud list hides the toolbar button.
If the current account has no cached cloud list, the toolbar waits for a
successful list response before offering upload. If the initial request fails,
refreshing from All Graphs can restore the button. A successful empty response
is cached for the account just like a nonempty list.

## Compressed graph ZIP restores

The native desktop host can restore DEFLATE-compressed ZIPs containing
`db.sqlite` and attachments such as `assets/photo.png`. The file service's
`inflate_raw` function now takes `~expected_size` before the compressed
bytes. Callers restoring ZIP entries pass the uncompressed byte count from the
central directory. For example, use
`Ui_services.files_inflate_raw ~expected_size:entry.e_size raw`. The desktop
and web services reject entries whose decoded size differs from that value.
The desktop service limits each compressed entry to 200 MiB after
decompression. An oversized database entry fails the restore. An oversized
attachment is reported as skipped.

Graph restores verify each entry's CRC-32 before writing its contents. A
checksum mismatch in `db.sqlite` fails the restore. A mismatch in an
attachment is reported as skipped. Verification yields between chunks so
the app can process input while checking large entries.

## Plugin navigation history requests

QuickJS plugins can call `logseq.App.navigateBack()` and
`logseq.App.navigateForward()`. These requests invoke the host's existing
navigation-history operations, equivalent to the `go/backward` and
`go/forward` commands. They resolve with no value after the host accepts
the request; they do not report whether history existed for either
direction. Older hosts reject the calls as `Unsupported`, so plugins that
target those hosts must treat history navigation as unavailable rather
than emulating it themselves.

## Plugin vector, overlay and input nodes

Portable QuickJS surfaces now include five closed-vocabulary nodes:
`ui.circle({diameter, fill, stroke?, strokeWidth?})` paints a small vector
circle in logical pixels; `ui.slider({value, label, onChange})` edits a
normalized scalar in the inclusive range 0 through 1 and reports
`{value}`; `ui.overlay(children)` uses its first child as layout content
and layers later children above it; `ui.align({alignment, child})` chooses
where a later overlay child sits; and
`ui.hoverable({child, opacity?, onHover})` reports pointer enter and leave
as `{hovered}`. Overlay alignment values are kebab-case positions such as
`top-leading`, `center`, and `bottom-trailing`. Existing plugins do not
need migration. Older hosts reject these node types as unknown nodes.

Text nodes accept optional `lineHeight` in logical pixels in addition to
`size` and `weight`. For example,
`ui.text({content, size: 16, weight: 300, lineHeight: 20})`. Hosts that
do not implement the field reject it as an unknown key.

## Frameless plugin popup surfaces

`logseq.UI.popup` surface descriptors accept optional
`chrome: "framed" | "frameless"`. The default remains `"framed"`, with
host padding, border, title header, and shadow. `"frameless"` suppresses
that visual chrome while retaining the title as surface metadata; it is
intended for viewport-fraction overlays whose plugin content owns all
controls. For example:
`logseq.UI.popup({key: "main", title: "Map", width: 1, height: 1, chrome: "frameless"}, view)`.
Older hosts reject descriptors containing `chrome` as unknown fields.

## Plugin surface SVG export and asynchronous raster export

QuickJS plugins can call `logseq.UI.exportSurfaceSvg(surfaceKey, filename)`
to save the first typed canvas in a plugin-owned surface as SVG. The method
uses wire operation 55 and requires the same `editor-command` capability as
`exportSurfacePng`. It resolves after the host accepts the export request;
serialization and the platform save dialog are host-side asynchronous work,
so a successful resolution does not mean the user has already chosen a
destination. Older hosts reject the call as `Unsupported`.

`exportSurfacePng` keeps its existing operation 54 signature but now uses the
same acceptance semantics: the host validates ownership and filename shape
inside the invocation, then starts rasterization only after that invocation
is retired. Plugins should therefore treat both methods as fire-and-forget
export requests rather than completion notifications. A plugin that must know
whether export is available should still catch `Unsupported` or
`Invalid_request`; there is no user-cancellation or write-completion event.

## Incremental plugin stream chunks and input event coalescing

On hosts with the progressive libcurl transport, `logseq.Network.fetchStream`
now emits `chunk` events as response bytes arrive instead of waiting for the
complete body. The event names, ordering, chunk-size limit, total stream
budget, cancellation semantics, and fallback behavior on hosts without the
progressive transport are unchanged. Plugins that already handle `response`,
`chunk`, `done`, and `error` independently need no migration; plugins must not
assume that the first `chunk` implies the transport has reached the end of the
response.

Plugin text-input change events now synchronize the newest input value rather
than guaranteeing one invocation for every intermediate keystroke. Undelivered
queued changes for the same input callback may be superseded by a newer value,
while discrete events remain ordered. This matches controlled-input state
semantics: `onChange` handlers must treat `{value}` as authoritative state, not
as a key-level delta stream. No plugin migration is required for handlers that
already store the whole value.

## Plugin private-network manifest opt-in

Portable plugin manifests now accept optional `"privateNetwork": true` inside
the top-level `network` object. The default is false: loopback, LAN/private,
link-local, unspecified, and obviously local destinations are denied even when
the domain allowlist matches (including `"*"`). For example:

```json
{
  "capabilities": ["network"],
  "network": {"domains": ["*"], "privateNetwork": true}
}
```

Plugins that only call public HTTPS API hosts need no migration. Plugins that
intentionally test against or integrate with loopback/LAN services must add the
explicit boolean; there is no inferred compatibility grant. The domain
allowlist remains mandatory and is still enforced independently. Both
`logseq.Network.fetch` and `logseq.Network.fetchStream` reject disallowed
private destinations with `Permission_denied`.

In the OCaml contract, `Plugin_protocol.Network` now carries a
`network_capability` record (`network_domains`, `network_private`) rather than
only a domain string list. Host-side constructors such as `Network domains`
must migrate to `Network {network_domains = domains; network_private = false}`
unless the manifest explicitly granted private-network access.

## Plugin link hover, inline renderer slots, popup anchors, and container dimensions

Portable manifests may declare up to 16 renderer tokens in a top-level
`renderers` array. A bare token owns an exact macro name; a colon-prefixed
token such as `:linkpreview` owns `{{renderer :linkpreview,...}}` invocations
whose first renderer argument starts with that token. The host emits the new
`macro-render` event with `{slot,name,arguments,blockUuid}` when an owned
macro occurrence mounts. The plugin replies asynchronously by pushing a
declarative tree to the supplied `macro-*` slot key with `logseq.UI.setTree`.
Trees in macro slots use the same callback and validation rules as surface
trees.

The host emits debounced `link-hover` events for external HTTP(S) links:
`{phase,url,text,rect}`, where `rect` is viewport geometry. QuickJS plugins
subscribe with `logseq.App.onLinkHover`. The 200 ms dwell/cancel behavior is
part of the host input primitive because QuickJS has no timer facility.

`logseq.UI.setPopupAnchor(key, rectOrNull)` uses wire operation 58 to associate
a popup surface with viewport anchor geometry. When visible, an anchored popup
prefers placement above that rect with an 8 px offset; passing `null` restores
normal toolbar/cover placement. The operation requires `editor-command` and a
registered surface. Older hosts reject it as `Unsupported`.

`ui.column` and `ui.row` accept optional integer `width` and `height` in the
range 1 through 4096 logical pixels. Remote `ui.image` URLs are additionally
checked against the plugin's manifest network domains before a tree is stored;
`asset:` images remain governed by asset confinement rather than network
domains. Older hosts reject the dimension keys as unknown fields.

## Bounded plugin response headers

`logseq.Network.fetch` and `logseq.Network.fetchStream` now omit individual
response headers that cannot fit the plugin wire contract instead of failing
the entire response, and they bound the forwarded header list deterministically
to the existing count and byte budgets. This is required for real-world HTML
pages whose multi-kilobyte policy headers (for example a Content-Security-Policy)
exceed the per-header budget while `content-type` remains small and usable.
Plugins must already treat response headers as optional metadata; no migration
is required. The status line, body streaming order, truncation behavior, and
error handling for malformed bodies or missing response metadata are unchanged.

## Native ordinary paste has a single structured event path

The native host synthesizes a clipboard `paste` event for the ordinary
platform paste chord. The editor keydown handler does not perform a second
asynchronous one-block paste for that same chord; the native Paste menu uses
the same structured paste pipeline as the event path. Block-shaped markdown
and internal Logseq clipboard payloads paste as outliner structure once,
while plain text still splices at the caret. Shift+platform-modifier+V
remains the explicit one-block text paste command. Downstream keymap code
must not reintroduce a keydown paste fallback for the ordinary chord on the
native host; doing so races the synthesized paste event and can overwrite or
duplicate structured inserts.

## Plugin popup fallback placement and Escape evacuation

Plugin popup surfaces no longer fall back to the fullscreen `Cover` placement
when neither an explicit rect anchor nor a toolbar anchor target exists. A
surface whose anchor target cannot resolve remains absent (the retained
anchor has empty geometry) until that target mounts; it is never replaced by
an invisible fullscreen layer. This prevents a missing anchor from stretching
plugin UI across the window or intercepting input outside the surface.

Escape is now host-owned dismissal for plugin popups: the host closes the
popup before delivering the same key event to the plugin. Plugins must not
rely on being able to veto Escape, and they already could not synchronously
return a consume flag through the serialized QuickJS event path. Visibility
alone no longer captures other key strokes. Capture requires a live plugin
instance with an explicit portable key-event subscription; focused popup
inputs continue to receive ordinary focused input without that subscription.
Plugins that only render inputs need no migration. Plugins that implement
global popup shortcuts must subscribe to the portable key event.

## Coalesced plugin stream chunks

Progressive `logseq.Network.fetchStream` chunk events remain limited to
8 KiB. When network delivery outruns the serialized plugin runtime, the
host may concatenate adjacent undelivered `chunk` events for the same
stream callback before invocation, but only while the concatenated event
stays within that same 8 KiB event budget. Event ordering and the
concatenated byte sequence are unchanged; only transport segmentation
changes. Network chunks have never guaranteed socket-read boundaries, so
consumers must already append `chunk` strings in order and must not treat
an individual event as a semantic frame. `response` still precedes all
chunks, `done` or `error` still terminates the stream, and cancellation
and total stream budgets are unchanged. Older hosts simply deliver smaller
or more numerous chunks; no plugin migration is required.

## Terminal plugin network stream cancellation

Cancelling a `logseq.Network.fetchStream` stream is now terminal for both
sides of the stream boundary: the host aborts the underlying transfer instead
of merely suppressing future callback dispatch, and undelivered queued chunk
notifications for that stream are discarded. A cancelled stream does not
guarantee a trailing `done` or `error` event. Plugins must therefore treat
`cancel()` as fire-and-forget cleanup and must not wait for a terminal event
after calling it. Event ordering and byte concatenation for chunks delivered
before cancellation are unchanged. Consumers that cancel only after they have
already produced a result need no migration; consumers that need an explicit
end of data must wait for `done` or `error` without cancelling.

## Generic plugin rich text, drag elements, and layout control

Portable plugin UI trees now include three generic primitives. `rich-text`
expresses inline text/link/image runs without parsed markup or outliner chrome;
plugins supply structured runs and the host owns wrapping, navigation and image
policy. `drag-source` and `drop-target` wrap arbitrary declarative elements in a
same-group pointer drag lifecycle. Their callbacks carry only element keys,
group identity, pointer coordinates and hit-target geometry; plugins implement
their own domain-specific reorder or reparent semantics. `ui.scroll` accepts
`orientation: "horizontal"`, and `ui.row`/`ui.column` accept numeric `shrink`
from 0 through 16 so fixed-width content can participate correctly in flex and
horizontal scrolling layout. These keys are additive: older hosts reject trees
using them as unknown fields, and trees that do not use them are unchanged.

The portable host never names or interprets kanban concepts. The earlier WIP
`kanban-standard-board`, `kanban-dnd-board` and `kanban-rich-text` wire types
were removed before release and must not be reintroduced by downstream plugins;
compose boards from containers plus the generic rich-text and drag primitives
instead.

Portable plugins can contribute block context menu items through operation 57
chrome registration kind `block-context-menu`; invocation supplies the context
block UUID. `DB.querySimple` uses operation 60 as a capability-gated bridge to
the legacy simple-query DSL because that DSL is host graph semantics rather
than raw DataScript. It accepts only `text`: the legacy `sourceBlockUuid`,
`cursor` and `limit` arguments describe host graph state this boundary does not
carry, and are rejected as `Unsupported` rather than silently ignored. Both
APIs follow the existing invocation, validation and
capability rules; older hosts report `Unsupported`.

## Portable plugin UI actions: clipboard text and toast notifications

The portable QuickJS host protocol now includes generic UI action operations:
`writeClipboardText` (operation 61) and `showToast` (operation 62). They are
host-owned shell services rather than plugin-domain semantics: clipboard policy
and notification presentation remain with the platform shell. Both require the
`editor-command` capability. `showToast` accepts the closed severity vocabulary
`success`, `warning`, or `error` and resolves with a host notification key.
These operations are intended for interaction completions such as copy/export
feedback; they are not a general imperative DOM channel.

## Native paste targets the semantic editor during focus publication

On native desktop, a paste chord that arrives in the same input frame that opens
a block editor now targets that editing block even if native focus publication
has not caught up yet. This affects only event routing; clipboard formats,
structured paste semantics, and non-editing paste behavior are unchanged.
Downstream clients must continue to treat paste as an editing operation rather
than relying on the transient focus/frame ordering of the native host.

## Tab-indented outline text paste

Plain-text paste now recognizes the outline serialization shape produced when
indentation is represented only by leading tabs: an unindented first line with
one or more tab-indented continuation lines. The host restores markdown bullet
markers before worker extraction, so the paste creates the encoded block
hierarchy instead of one block containing literal newline and tab characters.
This recognition applies only to that outline shape; ordinary multiline text
without leading-tab structure still splices into the current block, markdown
lists and blank-line paragraph paste are unchanged, and clipboard payload
formats are unchanged.

## Portable macro context-menu occurrence identity

Block context-menu invocation events for portable renderer macros now include
`occurrenceId` (the stable inline macro occurrence key) and `occurrenceType`
(the first renderer macro argument) when the invocation originates inside a
macro-rendered surface. Older hosts omit both fields; plugins must keep the
block-uuid fallback. Hosts that render portable macros should expose the same
occurrence identity for any interaction whose behavior depends on which of
several renderer macros in one block was invoked.

## Row and column maximum width

The portable declarative UI wire contract for `row` and `column` nodes now
accepts optional integer `maxWidth` alongside `width`, `height`, and `shrink`.
`width` remains an exact horizontal size; `maxWidth` only caps the layout
width and does not force expansion. Older hosts reject nodes containing
`maxWidth`, so plugins that must support them should omit the field or provide
a fallback tree.

## Portable plugin media playback and highlighted inline text

The portable declarative UI wire contract now accepts a `media` node with
`kind: "audio" | "video"`, an http(s) `url`, and optional integer `width` and
`height`. The node uses the same network-capability authorization as remote
images. The host owns the platform media element, playback controls, codec
support and failure presentation; plugins cannot supply markup, scripts, or
imperative player controls. Older hosts reject `media` as an unknown node type,
so plugins that must support them need a click-through fallback tree.

Inline `rich-text` text runs also accept optional `background` using the same
color validation as container backgrounds. It represents host-rendered inline
highlighting (for example a matched search term) rather than a general HTML
style channel. Older hosts reject runs containing `background`; omit the field
when targeting them.

## Native test RTC control reports asynchronous completion

The Linux/macOS native test-control `rtc` operation now waits for the underlying
`db-sync-start` or `db-sync-stop` invocation instead of returning after only
queueing it. A successful start still resolves with the normal empty control
result once the worker accepts the request. Missing authentication, a closed
graph, an unavailable graph state, worker error transits, and asynchronous
exceptions are reported as control errors rather than indistinguishable success.
The operation is still test-only and does not change end-user RTC behavior;
automation that relied on fire-and-forget `rtc` replies should expect the call
to remain pending briefly while sync starts, and should treat `rtc_failed` or
`rtc_unavailable` as actionable synchronization setup failures.

## Linux native selection menus no longer block the host event loop

The Linux native text-selection menu now runs as host-polled GTK state instead
of a synchronous nested GTK event loop. Menu appearance and actions are
unchanged, but the SDL host continues to paint, process sync callbacks, and
serve native test-control clients while the menu is open. Input delivered to the SDL scene dismisses the menu before it
mutates the underlying selection or editor. Automation must no longer assume
that opening a selection menu suspends the host; it should either activate a
menu item through real desktop input or send the next SDL-scene action and
treat that action as the dismissal path.
