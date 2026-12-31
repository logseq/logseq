open Fest.Promise

let test name body =
  Fest.Promise.test name (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = body env in
      Fixtures.validate_graph env))

let uuid page = Option.get (Api.get_string page "uuid")
let get_page env name = Api.ls_api_call env "editor.getPage" [| Api.str name |]
let create env name = Api.ls_api_call env "editor.createPage" [| Api.str name |]
let append env page title =
  Api.ls_api_call env "editor.appendBlockInPage" [| Api.str (uuid page); Api.str title |]

let visit env page =
  let* () = Pw.eval_js_arg env "uuid => { location.hash = '#/page/' + uuid }" (uuid page) in
  Playwright.expect_to_have_text
    (Playwright.expect (Pw.q env "#left-container [data-testid='page title'] .block-title-wrap"))
    (Option.get (Api.get_string page "title")) [%mel.obj {timeout = 5000.}]

let library env =
  let* () = Panes.close_all env in
  let* page = get_page env "Library" in
  let* () = visit env page in
  Pw.wait_for env "#library-add-pages"

let main = "#left-container .page-blocks-inner "
let title name = ".block-title-wrap:text-is('" ^ name ^ "')"
let row env name = Pw.wait_for env (main ^ title name)
let type_title env name =
  Playwright.press_sequentially (Pw.q env "[data-testid='block editor']:focus") name

let paste env text =
  Pw.eval_js_arg env {js|text => {
    const clipboardData = new DataTransfer()
    clipboardData.setData('text/plain', text)
    document.activeElement.dispatchEvent(new ClipboardEvent('paste',
      { clipboardData, bubbles: true, cancelable: true }))
  }|js} text

let add env name =
  let* () = Pw.click env "#library-new-page" in
  let* () = type_title env name in
  let* () = Pw.press_all env ["Escape"; "Escape"] in
  row env name

let nest env parent child =
  let* () = add env parent in
  let* () = Pw.click env (main ^ title parent) in
  let* () = Pw.press_all env ["End"; "Enter"] in
  let* () = type_title env child in
  let* () = Pw.press_all env ["Tab"; "Escape"; "Escape"] in
  row env child

let parent_id env page =
  let* block = Api.ls_api_call env "editor.getBlock" [| Api.str (uuid page) |] in
  Js.Promise.resolve (Api.get_int (Api.get_raw block "parent") "id")

let () =
  test "library-actions-share-the-same-height-and-touch-minimum" (fun env ->
    let* () = library env in
    let* () = E2e_assert.have_count env "#left-container button[aria-label='Undo']" 0 in
    let* (matching : bool) = Pw.eval_js env {js|
      (() => {
        const buttons = ["#library-new-page", "#library-add-pages"]
          .map(selector => document.querySelector(selector))
        const first = buttons[0]
        return buttons.every(button =>
          button.offsetHeight === first.offsetHeight &&
          getComputedStyle(button).minHeight === getComputedStyle(first).minHeight)
      })()
    |js} in
    Fest.equal matching true Fest.expect;
    Js.Promise.resolve ());

  test "library-hides-normal-blocks-and-collapses-child-pages" (fun env ->
    let* () = library env in
    let* () = nest env (Const.name "Outline Parent") (Const.name "Outline Child") in
    let* child = get_page env (Const.name "Outline Child") in
    let* _ = append env child (Const.name "hello") in
    let* _ = append env child (Const.name "world") in
    let* () = row env (Const.name "Outline Parent") in
    let* () = row env (Const.name "Outline Child") in
    let* () = E2e_assert.have_count env (main ^ ".block-title-wrap") 2 in
    let* () = Pw.click env (main ^ "#dot-" ^ (uuid child)) in
    let* () = row env (Const.name "hello") in
    let* () = row env (Const.name "world") in
    let* parent = get_page env (Const.name "Outline Parent") in
    let* () = visit env parent in
    let* () = row env (Const.name "Outline Child") in
    let* () = E2e_assert.have_count env (main ^ ".block-title-wrap") 1 in
    E2e_assert.have_count env (main ^ ".ls-new-property") 0);

  test "library-enter-on-page-creates-sibling" (fun env ->
    let* () = library env in
    let* () = nest env (Const.name "Enter Parent") (Const.name "Enter Nested") in
    let* () = Pw.click env (main ^ title (Const.name "Enter Parent")) in
    let* () = Pw.press_all env ["End"; "Enter"] in
    let* () = type_title env (Const.name "Enter Sibling") in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = row env (Const.name "Enter Sibling") in
    let* root = get_page env "Library" in
    let* parent = get_page env (Const.name "Enter Parent") in
    let* nested = get_page env (Const.name "Enter Nested") in
    let* sibling = get_page env (Const.name "Enter Sibling") in
    let* nested_parent = parent_id env nested in
    let* sibling_parent = parent_id env sibling in
    Fest.equal nested_parent (Api.get_int parent "id") Fest.expect;
    Fest.equal sibling_parent (Api.get_int root "id") Fest.expect;
    let* titles = Pw.all_text env (main ^ ".block-title-wrap") in
    Fest.deep_equal (Array.to_list titles) [(Const.name "Enter Parent"); (Const.name "Enter Nested"); (Const.name "Enter Sibling")] Fest.expect;
    let* (indented : bool) = Pw.eval_js env {js|(() => {
      const [parent, child, sibling] = Array.from(
        document.querySelectorAll('#left-container .page-blocks-inner .block-title-wrap'),
        el => el.getBoundingClientRect().left)
      return child > parent && sibling === parent
    })()|js} in
    Fest.equal indented true Fest.expect;
    Js.Promise.resolve ());

  test "library-empty-entries-disappear-on-exit" (fun env ->
    let* () = library env in
    let discard container key =
      let* () = Pw.wait_for env (container ^ "[data-testid='block editor']:focus") in
      let* editing = Util.editing_uuid env in
      let id = Option.get editing in
      let* () = Pw.press env key in
      let* () = E2e_assert.have_count ~timeout:5000. env
          (container ^ "[blockid='" ^ id ^ "']") 0 in
      let* block = Api.ls_api_call env "editor.getBlock" [| Api.str id |] in
      Fest.equal (Js.Json.test block Js.Json.Null) true Fest.expect;
      Js.Promise.resolve () in
    let* () = Pw.click env "#left-container .block-add-button" in
    let* () = discard main "Enter" in
    let* () = Pw.click env "#library-new-page" in
    let* () = discard main "Escape" in
    let* () = add env (Const.name "Anchor") in
    let* anchor = get_page env (Const.name "Anchor") in
    let* notes = create env "Notes" in
    let* () = visit env notes in
    let* root = get_page env "Library" in
    let* { Panes.side; main = _ } = Panes.open_beside env (uuid root) in
    let pane_draft key =
      let* () = Pw.click env (side ^ title (Const.name "Anchor")) in
      let* () = Pw.press_all env ["End"; "Enter"] in
      let* () = Pw.wait_for env (side ^ "[data-testid='block editor']:focus:not(#edit-block-" ^ uuid anchor ^ ")") in
      discard side key in
    let* () = pane_draft "Enter" in
    pane_draft "Escape");

  test "library-backspace-removes-only-the-new-blank-page" (fun env ->
    let* () = library env in
    let* () = add env (Const.name "Anchor") in
    let* anchor = get_page env (Const.name "Anchor") in
    let* root = get_page env "Library" in
    let discard_blank container =
      let editor = "#edit-block-" ^ uuid anchor in
      let* () = Pw.click env (container ^ title (Const.name "Anchor")) in
      let* () = Pw.press_all env ["End"; "Enter"] in
      let* () = Pw.wait_for env (container ^ "[data-testid='block editor']:focus:not(" ^ editor ^ ")") in
      let* () = Pw.press env "Backspace" in
      let* () = Pw.wait_for env ~timeout:5000. (container ^ editor ^ ":focus") in
      let* () = Pw.press_all env ["Escape"; "Escape"] in
      let* () = Pw.wait_for env (container ^ title (Const.name "Anchor")) in
      let* tree = Api.ls_api_call env "editor.getPageBlocksTree" [|Api.str "Library"|] in
      let pages = Option.get (Js.Json.decodeArray tree) in
      Fest.deep_equal (List.map uuid (Array.to_list pages)) [uuid anchor] Fest.expect;
      Js.Promise.resolve () in
    let* () = discard_blank "#left-container " in
    let* notes = create env "Notes" in
    let* () = visit env notes in
    let* { Panes.side; main = _ } = Panes.open_beside env (uuid root) in
    let* () = discard_blank side in
    let* () = library env in
    let* () = row env (Const.name "Anchor") in
    E2e_assert.have_count env (main ^ ".ls-block[id^=ls-block-]") 1);

  test "library-backspace-and-delete-remove-blanks-on-either-side-of-a-bracketed-title" (fun env ->
    let* () = library env in
    let name = "Plan [draft]" in
    let* () = add env name in
    let* page = get_page env name in
    let editor = "#edit-block-" ^ uuid page in
    let insert_blank key =
      let* () = Pw.click env (main ^ title name) in
      let* () = Pw.press_all env [key; "Enter"] in
      Pw.wait_for env (main ^ "[data-testid='block editor']:focus:not(" ^ editor ^ ")") in
    let remove_blank key =
      let* editing = Util.editing_uuid env in
      let* () = Pw.press env key in
      let* () = E2e_assert.have_count env (main ^ ".ls-block[id^=ls-block-]") 1 in
      let* () = Pw.wait_for env (editor ^ ":focus") in
      let* block = Api.ls_api_call env "editor.getBlock" [|Api.str (Option.get editing)|] in
      Fest.equal (Js.Json.test block Js.Json.Null) true Fest.expect;
      let* () = Pw.press_all env ["Escape"; "Escape"] in
      row env name in
    let* () = insert_blank "End" in
    let* () = remove_blank "Backspace" in
    let* () = insert_blank "Home" in
    let* () = remove_blank "Delete" in
    let* () = Pw.refresh env in
    let* () = row env name in
    let* tree = Api.ls_api_call env "editor.getPageBlocksTree" [|Api.str "Library"|] in
    Fest.deep_equal (List.map uuid (Array.to_list (Option.get (Js.Json.decodeArray tree))))
      [uuid page] Fest.expect;
    Js.Promise.resolve ());

  test "library-boundaries-preserve-page-identity-and-children" (fun env ->
    let* () = library env in
    let* () = add env (Const.name "First page") in
    let* () = add env (Const.name "Next page") in
    let* first = get_page env (Const.name "First page") in
    let* next = get_page env (Const.name "Next page") in
    let* content = append env next (Const.name "Body of next page") in
    let* () = Pw.click env (main ^ title (Const.name "First page")) in
    let* () = Pw.press_all env ["End"; "Delete"] in
    (* Forward Delete commits on the next task. Escape before then cancels it. *)
    let* () = Pw.eval_js env "new Promise(resolve => setTimeout(resolve, 0))" in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = row env (Const.name "Next page") in
    let* () = Pw.click env (main ^ title (Const.name "Next page")) in
    let* () = Pw.press_all env ["Home"; "Backspace"; "Escape"; "Escape"] in
    let* () = row env (Const.name "First page") in
    let* () = row env (Const.name "Next page") in
    let* current = get_page env (Const.name "First page") in
    let* second = get_page env (Const.name "Next page") in
    let* owner = parent_id env content in
    Fest.equal (uuid current) (uuid first) Fest.expect;
    Fest.equal (uuid second) (uuid next) Fest.expect;
    Fest.equal owner (Api.get_int next "id") Fest.expect;
    let* () = E2e_assert.have_count env (main ^ title (Const.name "Body of next page")) 0 in
    let* () = Pw.refresh env in
    let* () = row env (Const.name "First page") in
    let* () = row env (Const.name "Next page") in
    E2e_assert.have_count env (main ^ title (Const.name "Body of next page")) 0);

  test "library-page-picker-keeps-parent-until-applied" (fun env ->
    let* parent = create env "Original parent" in
    let* child = create env "Picker candidate" in
    let* _ = Api.ls_api_call env "editor.moveBlock"
        [| Api.str (uuid child); Api.str (uuid parent); Api.obj ["children", Api.bool true] |] in
    let* () = library env in
    let input = "input[placeholder='Search pages']" in
    let select () =
      let* () = Pw.fill env input "Picker candidate" in
      let* () = Pw.wait_for env ".ls-property-select-compact :text-is('Picker candidate')" in
      Pw.press env "Enter" in
    let* () = Pw.click env "#library-add-pages" in
    let* () = Pw.wait_for env "#library-page-search:focus" in
    let* () = E2e_assert.have_count env ":text-is('Selected (0)')" 0 in
    let* () = Pw.fill env input "unmatched library picker title" in
    let* () = E2e_assert.is_visible_l (Pw.get_by_text env ~exact:true "No matched result") in
    let* () = select () in
    let deselect = "button[aria-label$='Original parent / Picker candidate']" in
    let* () = Pw.wait_for env "button:has-text('Move 1 page to Library')" in
    let* () = E2e_assert.have_count env ":text-is('Selected (1)')" 0 in
    let* () = E2e_assert.have_count env deselect 0 in
    let* () = Pw.fill env input "" in
    let* () = Pw.click env deselect in
    let* () = Pw.wait_for env "#library-page-search:focus" in
    let* () = E2e_assert.have_count env deselect 0 in
    let* () = select () in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.is_hidden env input in
    let* before = parent_id env child in
    Fest.equal before (Api.get_int parent "id") Fest.expect;
    let* () = Pw.click env "#library-add-pages" in
    let* () = select () in
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Move 1 page to Library" "button") in
    let* _ = E2e_assert.is_hidden env input in
    let* root = get_page env "Library" in
    let* after = parent_id env child in
    Fest.equal after (Api.get_int root "id") Fest.expect;
    let* () = Block.undo env in
    let* () = Pw.wait_for env (main ^ "[data-level='1'] " ^ title "Picker candidate") in
    let* restored = parent_id env child in
    Fest.equal restored before Fest.expect;
    Js.Promise.resolve ());

  test "library-picker-resolves-references-in-paths-and-retained-choices" (fun env ->
    let* target = create env "Field Notes" in
    let* parent = create env ("Notes [[" ^ uuid target ^ "]]") in
    let* child = create env "Nested entry" in
    let* _ = Api.ls_api_call env "editor.moveBlock"
        [| Api.str (uuid child); Api.str (uuid parent); Api.obj ["children", Api.bool true] |] in
    let* () = library env in
    let* () = Pw.click env "#library-add-pages" in
    let* () = Pw.fill env "#library-page-search" "Nested entry" in
    let* () = Pw.wait_for env "[role=option]:has-text('Notes [[Field Notes]]')" in
    let* () = Pw.press env "Enter" in
    let* () = Pw.fill env "#library-page-search" "" in
    Pw.wait_for env "button[aria-label$='Notes [[Field Notes]] / Nested entry']");

  test "library-picker-moves-a-parent-and-child-together" (fun env ->
    let* hub = create env (Const.name "Main hub") in
    let* parent = create env (Const.name "Project Atlas") in
    let* child = create env (Const.name "Project Brief") in
    let move page into =
      Api.ls_api_call env "editor.moveBlock"
        [| Api.str (uuid page); Api.str (uuid into); Api.obj ["children", Api.bool true] |] in
    let* _ = move child parent in
    let* _ = move parent hub in
    let* () = library env in
    let* () = Pw.click env "#library-add-pages" in
    let* () = Pw.fill env "#library-page-search" "Project" in
    let* () = E2e_assert.have_count env ".ls-property-select-compact [role=option]" 2 in
    let* () = Pw.press_all env ["Enter"; "ArrowDown"; "Enter"] in
    let* () = E2e_assert.have_count env ".ls-property-select-compact [aria-selected=true]" 2 in
    let* () = E2e_assert.have_count env "button[aria-label^='Deselect ']" 0 in
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Move 2 pages to Library" "button") in
    let* _ = E2e_assert.is_hidden env "#library-page-search" in
    let* root = get_page env "Library" in
    let* top = parent_id env parent in
    let* nested = parent_id env child in
    Fest.equal top (Api.get_int root "id") Fest.expect;
    Fest.equal nested (Api.get_int parent "id") Fest.expect;
    Js.Promise.resolve ());

  test "library-remove-and-undo-preserve-the-page-and-its-body" (fun env ->
    let* () = library env in
    let* () = add env "Keep contents" in
    let* page = get_page env "Keep contents" in
    let* content = append env page (Const.name "Still here") in
    let link = main ^ "a[aria-label='Open Keep contents']" in
    let* () = Pw.click_right env link in
    let* () = Pw.click_l (Pw.get_by_text env ~exact:true "Remove from Library") in
    let* () = E2e_assert.have_count env link 0 in
    let* detached = get_page env "Keep contents" in
    Fest.equal (uuid detached) (uuid page) Fest.expect;
    let* owner = parent_id env content in
    Fest.equal owner (Api.get_int page "id") Fest.expect;
    let* () = Block.undo env in
    let* () = row env "Keep contents" in
    let* () = E2e_assert.have_count env (main ^ title (Const.name "Still here")) 0 in
    let* () = Playwright.focus (Pw.q env link) in
    let* () = Pw.press env "Enter" in
    row env (Const.name "Still here"));

  test "library-picker-toggles-in-place-and-reaches-confirmation" (fun env ->
    let* _ = create env (Const.name "Maple A") in
    let* _ = create env (Const.name "Maple B") in
    let last = Const.name "Maple C" in
    let* _ = create env last in
    let* () = library env in
    let* () = Pw.click env "#library-add-pages" in
    let* () = Pw.fill env "input[placeholder='Search pages']" "Maple" in
    let* () = Pw.wait_for env (Printf.sprintf ".ls-property-select-compact :text-is('%s')" last) in
    let* () = Pw.press_all env ["ArrowDown"; "Enter"; "Enter"] in
    let* () = E2e_assert.have_count env "button[aria-label^='Deselect ']" 0 in
    let* () = Pw.press_all env ["Enter"; "ArrowDown"; "Enter"] in
    let* () = Pw.wait_for env "button:has-text('Move 2 pages to Library')" in
    let* () = E2e_assert.have_count env ".ls-property-select-compact [aria-selected=true]" 2 in
    let* () = Pw.press env "Tab" in
    let* () = Pw.wait_for env ".ls-property-select-compact [role=listbox]:focus" in
    let* () = Pw.press env "Space" in
    let* () = E2e_assert.have_count env ".ls-property-select-compact [role=option][aria-selected=true]" 1 in
    let* () = Pw.press_all env ["Enter"; "Tab"] in
    let* () = Pw.wait_for env "button:focus:has-text('Move 2 pages to Library')" in
    let* () = Pw.press env "Enter" in
    let* () = E2e_assert.have_count env (main ^ ".block-title-wrap") 2 in
    let* titles = Pw.all_text env (main ^ ".block-title-wrap") in
    Fest.deep_equal (Array.to_list titles) [ Const.name "Maple B"; last ] Fest.expect;
    Js.Promise.resolve ());

  test "library-long-picker-keeps-the-last-row-and-restores-focus" (fun env ->
    let* () = Pw.eval_js env {js|(async () => {
      for (let n = 100; n < 205; n++) {
        await window.logseq.api.create_page("Cedar " + n, {}, {redirect: false})
      }
    })()|js} in
    let* () = library env in
    let* () = Pw.click env "#library-add-pages" in
    let* () = Pw.fill env "input[placeholder='Search pages']" "Cedar" in
    let options = ".ls-property-select-compact [role=option]" in
    let* () = E2e_assert.have_count env options 100 in
    let* () = Pw.press env "Tab" in
    let* () = Pw.wait_for env ".ls-property-select-compact [role=listbox]:focus" in
    let check_active edge =
      let* () = Pw.wait_for env (options ^ edge ^ "[data-highlighted]") in
      let* (visible : bool) = Pw.eval_js env {js|new Promise(resolve =>
        requestAnimationFrame(() => requestAnimationFrame(() => {
          const list = document.querySelector('.ls-property-select-compact [role=listbox]')
          const box = list.getBoundingClientRect()
          const row = list.querySelector('[data-highlighted]').getBoundingClientRect()
          resolve(row.top >= box.top - 1 && row.bottom <= box.bottom + 1)
        })))|js} in
      Fest.equal visible true Fest.expect;
      Js.Promise.resolve () in
    let* () = Pw.press env "End" in
    let* () = check_active ":last-child" in
    let* () = Pw.press env "Home" in
    let* () = check_active ":first-child" in
    let* () = Pw.press env "End" in
    let* () = check_active ":last-child" in
    let* () = Pw.press_all env ["Shift+Tab"; "End"; "Backspace"] in
    let* () = Pw.wait_for env "#library-page-search[aria-activedescendant]" in
    let* () = check_active ":first-child" in
    let* () = Pw.press_all env ["ArrowUp"; "Enter"] in
    let last = options ^ ":last-child[data-highlighted]" in
    let* () = Pw.wait_for env (last ^ "[aria-selected=true]") in
    let* () = Pw.press env "Enter" in
    let* () = Pw.wait_for env (last ^ "[aria-selected=false]") in
    let* () = Pw.click env last in
    let* () = Pw.wait_for env ".ls-property-select-compact [role=listbox]:focus" in
    let* () = Pw.press env "ArrowDown" in
    let* () = Pw.wait_for env (options ^ ":first-child[data-highlighted]") in
    (* A stationary pointer receives enter events as the list scrolls. *)
    let* () = Pw.eval_js env "new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve())))" in
    let* () = Pw.press env "Enter" in
    let* () = Pw.wait_for env (options ^ ":first-child[aria-selected=true]") in
    let* () = Pw.press env "Escape" in
    Pw.wait_for env "#library-add-pages:focus");

  test "library-paste-keeps-conflicting-pages-and-their-notes-reachable" (fun env ->
    let* original = create env "Field Notes" in
    let* _ = append env original (Const.name "Original note") in
    let* () = library env in
    let* () = nest env (Const.name "Project Atlas") (Const.name "Project Brief") in
    let* () = Pw.click env (main ^ title (Const.name "Project Brief")) in
    let* () = paste env "- Field Notes\n  - Note child\n- Field Notes\n  - Another note" in
    let* () = row env "Field Notes (2)" in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = row env "Field Notes (3)" in
    let* () = Pw.refresh env in
    let* () = row env "Field Notes (2)" in
    let* () = row env "Field Notes (3)" in
    let* parent = get_page env (Const.name "Project Atlas") in
    let check name note =
      let* page = get_page env name in
      let* owner = parent_id env page in
      Fest.equal owner (Api.get_int parent "id") Fest.expect;
      let* () = visit env page in
      row env note in
    let* () = check "Field Notes (2)" "Note child" in
    let* () = check "Field Notes (3)" "Another note" in
    let* () = visit env original in
    let* () = row env (Const.name "Original note") in
    E2e_assert.have_count env (main ^ ".block-title-wrap") 1);

  test "library-paste-resolves-references-to-pages-in-the-same-batch" (fun env ->
    let* () = library env in
    let* () = nest env (Const.name "Hub") (Const.name "Anchor") in
    let* () = Pw.click env (main ^ title (Const.name "Anchor")) in
    let* () = paste env
      "- First topic\n  - See [[First topic]] and [[Later topic]]\n- Later topic\n  - See [[First topic]]" in
    let* () = row env "First topic" in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = row env "Later topic" in
    let* () = Pw.refresh env in
    let* () = row env "Later topic" in
    let* (valid : bool) = Pw.eval_js env {js|(async () => {
      const api = window.logseq.api
      const pages = (await api.get_all_pages()).filter(p => ['First topic', 'Later topic'].includes(p.title))
      if (pages.length !== 2) return false
      const first = pages.find(p => p.title === 'First topic')
      const later = pages.find(p => p.title === 'Later topic')
      const note = async page => api.get_block((await api.get_page_blocks_tree(page.uuid))[0].uuid)
      const refs = (await note(first)).refs.map(r => r.uuid)
      return refs.includes(first.uuid) && refs.includes(later.uuid) &&
        (await note(later)).refs.some(r => r.uuid === first.uuid)
    })()|js} in
    Fest.equal valid true Fest.expect;
    Js.Promise.resolve ());

  test "library-paste-updates-the-page-name-after-resolving-title-references" (fun env ->
    let* () = library env in
    let* () = Pw.click env "#library-new-page" in
    let* () = Pw.wait_for env "[data-testid='block editor']:focus" in
    let* () = paste env "- Mention [[Next]]\n- Mention [[Next]]\n- Next\n  - Linked [[Next]]" in
    let* () = row env "Next" in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = Pw.refresh env in
    let* () = row env "Next" in
    let* (valid : bool) = Pw.eval_js env {js|(async () => {
      const api = window.logseq.api
      const next = await api.get_page('Next')
      const pages = await api.get_page_blocks_tree('Library')
      const blocks = await Promise.all(pages.map(p => api.get_block(p.uuid)))
      const title = 'Mention [[' + next.uuid + ']]'
      return [title, title + ' (2)'].every(expected =>
        blocks.some(p => p.rawTitle === expected && p.name === expected.toLowerCase()))
    })()|js} in
    Fest.equal valid true Fest.expect;
    Js.Promise.resolve ());

  test "library-paste-into-blank-page-keeps-the-page-owner-at-every-depth" (fun env ->
    let* () = library env in
    let* () = Pw.click env "#library-new-page" in
    let* () = Pw.wait_for env "[data-testid='block editor']:focus" in
    let name = {js|École|js} in
    let* () = paste env {js|- École
  - Child
    - Grandchild
- Sibling
  - Separate note|js} in
    let* () = row env "Sibling" in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = row env name in
    let* () = Pw.refresh env in
    let* () = row env name in
    let* (valid : bool) = Pw.eval_js env {js|(async () => {
      const api = window.logseq.api
      const page = await api.get_page('école')
      const sibling = await api.get_page('Sibling')
      const [child] = await api.get_page_blocks_tree(page.uuid)
      const [other] = await api.get_page_blocks_tree(sibling.uuid)
      const grandchild = await api.get_block(child.children[0].uuid)
      return (await api.get_block(child.uuid)).pageId === page.id &&
        grandchild.pageId === page.id && grandchild.rawTitle === 'Grandchild' &&
        (await api.get_block(other.uuid)).pageId === sibling.id
    })()|js} in
    Fest.equal valid true Fest.expect;
    Js.Promise.resolve ());

  test "library-paste-keeps-multibyte-titles-and-notes-intact" (fun env ->
    let* () = library env in
    let* () = add env (Const.name "Paste target") in
    let* () = Pw.click env (main ^ title (Const.name "Paste target")) in
    let books = Unicode_samples.app_books in
    let* () = paste env ("- " ^ books ^ {js|
  - 阅读笔记
- 第二页
  - Another note|js}) in
    let* () = row env books in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = row env {js|第二页|js} in
    let* page = get_page env books in
    let* () = visit env page in
    row env {js|阅读笔记|js});

  test "library-paste-respects-the-pane-and-keeps-nested-content" (fun env ->
    let* notes = create env (Const.name "Paste notes") in
    let* _ = append env notes (Const.name "Plain block") in
    let* () = library env in
    let* () = add env (Const.name "Paste anchor") in
    let* { Panes.side; main = _ } = Panes.open_beside env (uuid notes) in
    let* () = Pw.click env (side ^ title (Const.name "Plain block")) in
    let* () = paste env "- Plain first\n- Plain last" in
    let* () = Pw.wait_for env (side ^ title "Plain first") in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* ordinary = get_page env "Plain first" in
    Fest.equal (Api.get_string ordinary "uuid") None Fest.expect;
    let* root = get_page env "Library" in
    let* () = Panes.close_all env in
    let* () = visit env notes in
    let* { Panes.side; main = _ } = Panes.open_beside env (uuid root) in
    let* () = Pw.click env (side ^ title (Const.name "Paste anchor")) in
    let* () = paste env "- Pasted parent\n  - Nested note\n- Pasted sibling" in
    let* () = Pw.wait_for env (side ^ title "Pasted parent") in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = Pw.wait_for env (side ^ title "Pasted sibling") in
    let* () = E2e_assert.have_count env (side ^ title "Nested note") 0 in
    let* () = library env in
    let* () = row env "Pasted parent" in
    let* () = row env "Pasted sibling" in
    let* () = E2e_assert.have_count env (main ^ title "Nested note") 0 in
    let* page = get_page env "Pasted parent" in
    let* () = visit env page in
    row env "Nested note");

  test "pane-enter-uses-the-owner-of-the-editing-outline" (fun env ->
    let* notes = create env (Const.name "Pane notes") in
    let* block = append env notes "Regular note" in
    let* () = library env in
    let* () = add env (Const.name "Library sibling") in
    let* { Panes.side; main = library_pane } = Panes.open_beside env (uuid notes) in
    let* () = Pw.click env (side ^ "#block-content-" ^ uuid block) in
    let* () = Pw.press_all env ["End"; "Enter"] in
    let* () = type_title env "Another note" in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = Pw.wait_for env (side ^ title "Another note") in
    let* note = get_page env "Another note" in
    Fest.equal (Api.get_string note "uuid") None Fest.expect;
    let* () = E2e_assert.have_count env (library_pane ^ title "Another note") 0 in
    let* () = Pw.click env (side ^ title "Regular note") in
    let* () = Pw.press_all env ["End"; "Delete"] in
    let* () = E2e_assert.have_count env (side ^ title "Another note") 0 in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = Pw.wait_for env ~timeout:5000. (side ^ title "Regular noteAnother note") in
    let* () = Block.undo env in
    let* () = Pw.wait_for env (side ^ title "Another note") in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* root = get_page env "Library" in
    let* () = Panes.close_all env in
    let* () = visit env notes in
    let* { Panes.side; main = _ } = Panes.open_beside env (uuid root) in
    let* () = Pw.click env (side ^ title (Const.name "Library sibling")) in
    let* () = Pw.press_all env ["End"; "Enter"] in
    let* () = type_title env (Const.name "New pane page") in
    let* () = Pw.press_all env ["Escape"; "Escape"] in
    let* () = library env in
    row env (Const.name "New pane page"))
