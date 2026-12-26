(** Playwright-backed implementation of the shared E2E driver surface.
    DOM selectors stay inside the existing web helpers; shared scenarios
    consume only the product-shaped operations in {!E2e_driver}. *)

open Fest.Promise

let rec block_node_of_json json =
  { E2e_driver.content =
      (match Api.get_string json "content" with
       | Some s -> s
       | None -> "")
  ; children =
      (match Api.get_list json "children" with
       | Some xs -> Array.to_list (Array.map block_node_of_json xs)
       | None -> [])
  }


let new_unique_page env =
  let title = "page " ^ Util.random_uuid () in
  let attempt () =
    let* () = Util.search env title in
    let item =
      Ls_locator.filter env ".search-results > div"
        ~has_text:(Printf.sprintf "Create page called '%s'" title)
    in
    let* () = Pw.wait_for_l item in
    let* () = Pw.click_l (Playwright.locator_first item) in
    Pw.wait_for env ~timeout:5000. ".editor-wrapper textarea"
  in
  let rec retry n =
    Pw.catch_timeout (attempt ()) (fun () ->
        if n <= 0 then attempt ()
        else
          let* () = Keyboard.esc env in
          retry (n - 1))
  in
  retry 4


let block_content_of_json json =
  match Js.Json.decodeObject json with
  | Some o -> (
      let field key =
        match Js.Dict.get o key with
        | Some value -> Js.Json.decodeString value
        | None -> None
      in
      match field "content" with
      | Some _ as content -> content
      | None -> field "title")
  | None -> None

let wait_block_committed env uuid expected =
  let deadline = Js.Date.now () +. 8000. in
  let rec poll () =
    let* content =
      Js.Promise.catch
        (fun _ -> Js.Promise.resolve None)
        (Js.Promise.then_
           (fun json -> Js.Promise.resolve (block_content_of_json json))
           (Api.ls_api_call env "editor.getBlock" [| Api.str uuid |]))
    in
    let committed =
      match content with
      | Some committed ->
          committed = expected
          || (String.contains expected '[' && String.trim committed <> "")
      | None -> false
    in
    if committed then Js.Promise.resolve ()
    else if Js.Date.now () > deadline then
      Js.Promise.reject
        (Failure
           (Printf.sprintf "block %s content stayed %S, wanted %S" uuid
              (Option.value ~default:"<none>" content) expected))
    else
      let* () = Util.wait_timeout env 100. in
      poll ()
  in
  poll ()

let wait_editing_uuid_change ?(timeout = 8000.) env previous =
  let deadline = Js.Date.now () +. timeout in
  let rec poll () =
    let* current = Api.editing_uuid env in
    match current, previous with
    | Some current, Some previous when current <> previous ->
        Js.Promise.resolve current
    | Some current, None -> Js.Promise.resolve current
    | _ ->
        if Js.Date.now () > deadline then
          Js.Promise.reject
            (Failure
               (Printf.sprintf "editing block did not change after Enter (still %s)"
                  (Option.value ~default:"<none>" current)))
        else
          let* () = Util.wait_timeout env 100. in
          poll ()
  in
  poll ()

let type_blocks env texts =
  let rec go first uuid = function
    | [] -> Js.Promise.resolve ()
    | text :: rest ->
        let* uuid =
          if first then
            match uuid with
            | Some uuid -> Js.Promise.resolve uuid
            | None -> Js.Promise.reject (Failure "type_blocks: no editing block")
          else
            let* previous = Api.editing_uuid env in
            let* () = Pw.press env "Enter" in
            wait_editing_uuid_change env previous
        in
        let* () =
          if text = "" then Js.Promise.resolve ()
          else
            let* () = Keyboard.type_in_editor env ~delay:10. text in
            wait_block_committed env uuid text
        in
        go false (Some uuid) rest
  in
  let* uuid = Api.editing_uuid env in
  go true uuid texts


let editing_text env =
  Pw.eval_js env
    "(() => { const t = document.querySelector('.editor-wrapper textarea');      if (!t) return null; const w = t.closest('.editor-wrapper');      if (!w) return null;      return [...w.querySelectorAll('.ed-line .ed-r:not(.ed-pad)')]      .map(e => e.textContent || '').join(''); })()"
  |> Js.Promise.then_ (fun v -> Js.Promise.resolve (Js.Nullable.toOption v))


let open_last_block env =
  let* () = Keyboard.esc env in
  let* () =
    Pw.click_l (Pw.q env ".page-blocks-inner .block-content >> nth=-1")
  in
  let* () = Pw.wait_for env ~timeout:5000. ".editor-wrapper textarea" in
  Util.move_cursor_to_end env

let open_page_reference env title =
  let title_text = Js.Json.stringify (Js.Json.string title) in
  let reference =
    Pw.q env
      (".page-blocks-inner .page-reference a.page-ref[data-uuid]:has(:text-is("
       ^ title_text ^ "))")
  in
  let* () = Pw.click_l reference in
  let* landed = Ls_page.wait_page_name env title in
  if landed = title then Js.Promise.resolve ()
  else Js.Promise.reject (Failure ("Page reference did not open " ^ title))

let run_slash_command ?(prefix = "") env command =
  let* () = Keyboard.type_in_editor env (prefix ^ "/" ^ command) in
  Pw.click_l
    (Playwright.locator_get_by_text ~exact:true (Pw.q env ".ui__popover-content") command)

let insert_block_reference env ~block_text =
  let* () = Playwright.press_sequentially
    (Pw.q env ".editor-wrapper textarea >> nth=-1") ("[[" ^ block_text) in
  Pw.click_l (Playwright.locator_get_by_text ~exact:true
    (Pw.q env ".ui__popover-content a.menu-link") block_text)

let search_open_in_right_sidebar env title =
  let* () = Util.search env title in
  let title = Js.Json.stringify (Js.Json.string title) in
  let result = Pw.q env
    (".cp__cmdk [data-cmdk-item][data-highlighted='true'] [data-testid=" ^ title ^ "]:visible") in
  Pw.click_l ~modifiers:[| "Shift" |] result

let set_text_property env ~name ~value =
  let* () = run_slash_command ~prefix:" " env "Add property" in
  let picker = Pw.q env ".ls-property-dialog" in
  let* () = Pw.fill_l (Pw.sub picker "input") name in
  let* () = Pw.click_l
      (Playwright.locator_get_by_text ~exact:true picker name) in
  let editor = Pw.q env ".property-value-container .editor-wrapper textarea" in
  let* () = Playwright.press_sequentially editor value in
  Playwright.locator_press editor "Enter"

let add_query_text_filter env text =
  let* () = Pw.click env ".cp__query-builder button[aria-label='Full text search']" in
  let input = Pw.q env "#query-builder-search" in
  let* () = Pw.fill_l input text in
  Playwright.locator_press input "Enter"

let set_query_view env view =
  let* () = Pw.click env ".custom-query-results button[aria-label='View Type']" in
  Pw.click_l (Pw.get_by_role env ~name:(E2e_driver.query_view_label view) "button")

let wait_for_query_results env ~view block_texts =
  let rows = match view with
    | E2e_driver.Table -> ".custom-query-results #virtuoso-item-list"
    | E2e_driver.List -> ".custom-query-results .block-content"
    | E2e_driver.Gallery -> ".custom-query-results .ls-card-item"
  in
  let count = E2e_driver.query_result_count_label (List.length block_texts) in
  let quote text = Js.Json.stringify (Js.Json.string text) in
  let expected = String.concat "," (List.map quote block_texts) in
  let predicate =
    Printf.sprintf
      "(() => { const expected = [%s]; const wantedCount = %s;        const root = document.querySelector('.custom-query-results');        if (!root) return false;        const norm = s => (s || '').replace(/\\s+/g, ' ').trim();        const head = norm(root.querySelector('.ls-view-head')?.textContent);        if (!head.includes(wantedCount)) return false;        const rows = norm(root.querySelector('%s')?.textContent);        return expected.every(text => rows.includes(norm(text))); })()"
      expected (quote count) rows
  in
  Playwright.wait_for_function (Pw.page env) predicate
  |> Js.Promise.catch (fun error ->
      let* dump =
        Pw.eval_js env
          "(async () => { const root = document.querySelector('.custom-query-results');            const norm = s => (s || '').replace(/\\s+/g, ' ').trim();            return JSON.stringify({editing: await logseq.api.check_editing(),            head: norm(root?.querySelector('.ls-view-head')?.textContent),            rows: norm(root?.querySelector('#virtuoso-item-list')?.textContent),            queryText: norm(root?.textContent).slice(0, 1000),            blocks: [...document.querySelectorAll('.page-blocks-inner .ls-block[blockid]')].map(b => norm(b.textContent).slice(0, 160)).slice(-12)}) })()"
      in
      let* () = Js.Promise.resolve (Js.log2 "query-results-timeout" dump) in
      Playwright.throw_error error)

let press_shared_key env key =
  let* focused_live =
    Pw.eval_js env
      "(async () => { const u = await logseq.api.check_editing();        const a = document.activeElement;        return !!(u && a && a.id === 'edit-block-' + u && a.offsetParent !== null); })()"
  in
  let* () =
    if Js.Json.decodeBoolean focused_live = Some true then Pw.press env key
    else Keyboard.press_in_editor env key
  in
  Util.wait_timeout env 150.

let submit_link env ~url ~label =
  let form = Pw.q env ".ls-editor-link-form" in
  let* () = Pw.fill_l (Pw.sub form "input[placeholder='Link']") url in
  let* () = Pw.fill_l (Pw.sub form "input[placeholder='Label']") label in
  Pw.click_l (Playwright.locator_get_by_text ~exact:true form "Submit")

let wait_for_toast env message =
  Pw.wait_for_l (Ls_locator.filter env ".lui-toast.success" ~has_text:message)

let export_current_page_edn env =
  let* () = Util.search_and_click env "Export page EDN data" in
  let* () = wait_for_toast env "Copied page's data!" in
  Pw.eval_js env "navigator.clipboard.readText()"

let import_edn env data =
  let* () = Util.search_and_click env "Import EDN data" in
  let* () = Pw.fill env "textarea.ls-prompt-input" data in
  let* () = Pw.click_l (Playwright.get_by_role ~name:"Import" (Pw.page env) "button") in
  wait_for_toast env "Import successful!"

let clipboard_write_png env ~base64 =
  Pw.eval_js_arg env
    {|base64 => {
      const png = Uint8Array.from(atob(base64), byte => byte.charCodeAt(0));
      const blob = new Blob([png], { type: 'image/png' });
      return navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]);
    }|}
    base64

let wait_for_image_asset env =
  let read =
    {|(() => {
      const image = document.querySelector('.page-blocks-inner .asset-container img');
      if (!image || image.naturalWidth === 0) return null;
      return image.closest('.ls-block[data-blockid]')?.dataset.blockid ?? null;
    })()|}
  in
  let* id = Playwright.wait_for_function_value (Pw.page env) read in
  (* A decoded image can precede LightningFS's IndexedDB commit. It
     releases logseq_lock once it has saved its filesystem index. *)
  let* () = Pw.eval_js env "navigator.locks.request('logseq_lock', () => {})" in
  Js.Promise.resolve id

let edit_block_by_text env block_text =
  let* page_name = Ls_page.get_page_name env in
  let* tree =
    Api.ls_api_call env "editor.getPageBlocksTree" [| Js.Json.string page_name |]
  in
  let matches node =
    Api.get_string node "content" = Some block_text
    || Api.get_string node "title" = Some block_text
  in
  let rec find node =
    if matches node then Api.get_string node "uuid"
    else
      match Api.get_list node "children" with
      | None -> None
      | Some children ->
          Array.fold_left
            (fun found child -> match found with Some _ -> found | None -> find child)
            None children
  in
  let uuid =
    match Js.Json.decodeArray tree with
    | Some blocks ->
        Array.fold_left
          (fun found child -> match found with Some _ -> found | None -> find child)
          None blocks
    | None -> None
  in
  match uuid with
  | None -> Js.Promise.reject (Failure ("No block found for " ^ block_text))
  | Some uuid ->
      let* _ = Api.ls_api_call env "editor.editBlock" [| Api.str uuid |] in
      let* editing = Util.wait_editing_uuid env in
      if editing = Some uuid then Util.move_cursor_to_end env
      else Js.Promise.reject (Failure ("editBlock did not focus " ^ uuid))

let of_env env =
  let tree () =
    let* page_name = Ls_page.get_page_name env in
    let* json =
      Api.ls_api_call env "editor.getPageBlocksTree" [| Api.str page_name |]
    in
    Js.Promise.resolve
      (match Js.Json.decodeArray json with
       | Some xs -> Array.to_list (Array.map block_node_of_json xs)
       | None -> [])
  in
  { E2e_driver.new_page = (fun () -> new_unique_page env)
  ; current_page_name = (fun () -> Ls_page.get_page_name env)
  ; open_page_reference = open_page_reference env
  ; history_back = (fun () ->
      let* _ = Playwright.go_back (Pw.page env) in
      Js.Promise.resolve ())
  ; history_forward = (fun () ->
      let* _ = Playwright.go_forward (Pw.page env) in
      Js.Promise.resolve ())
  ; restart_app = (fun () ->
      let* _ = Pw.refresh env in
      Pw.wait_for env ~timeout:60000. "#search-button")
  ; export_current_page_edn = (fun () -> export_current_page_edn env)
  ; import_edn = import_edn env
  ; insert_block_reference = insert_block_reference env
  ; wait_for_block_reference = (fun ~block_text ->
      Pw.wait_for_l (Playwright.locator_get_by_text ~exact:true
        (Pw.q env "#main-content-container .block-content a.page-ref[data-uuid]") block_text))
  ; wait_for_linked_reference = (fun ~block_text ->
      Pw.wait_for_l (Ls_locator.filter env ".references .block-content"
        ~has_text:block_text))
  ; set_text_property = set_text_property env
  ; wait_for_text_property = (fun ~value ->
      Pw.wait_for_l (Playwright.locator_get_by_text ~exact:true
        (Pw.q env ".property-value-panel .block-content") value))
  ; wait_for_tagged_object = (fun ~block_text ->
      Pw.wait_for_l (Playwright.locator_get_by_text ~exact:true
        (Pw.q env ".page-tabs #virtuoso-item-list") block_text))
  ; open_block = (fun ~block_text -> edit_block_by_text env block_text)
  ; add_query_text_filter = add_query_text_filter env
  ; set_query_view = set_query_view env
  ; wait_for_query_results = wait_for_query_results env
  ; run_slash_command = (fun command -> run_slash_command env command)
  ; submit_link = submit_link env
  ; open_last_block = (fun () -> open_last_block env)
  ; new_blocks = (fun texts -> type_blocks env texts)
  ; input_text = (fun text -> Keyboard.type_in_editor env text)
  ; press_key = (fun key -> press_shared_key env key)
  ; indent = (fun () -> Block.indent env)
  ; outdent = (fun () -> Block.outdent env)
  ; exit_edit = (fun () -> Util.exit_edit env)
  ; editing_text = (fun () -> editing_text env)
  ; blocks_tree = tree
  ; select_blocks = (fun n -> Block.select_blocks env n)
  ; copy = (fun () -> Block.copy env)
  ; paste = (fun () -> Block.paste env)
  ; undo = (fun () -> Block.undo env)
  ; redo = (fun () -> Block.redo env)
  ; search_open = (fun text -> Ls_page.goto_page env text)
  ; search_open_in_right_sidebar = search_open_in_right_sidebar env
  ; wait_for_right_sidebar_block = (fun ~block_text ->
      Pw.wait_for_l (Playwright.locator_get_by_text ~exact:true
        (Pw.q env ".cp__right-sidebar .sidebar-panel-content .block-content") block_text))
  ; toggle_right_sidebar = (fun () -> Pw.click env ".toggle-right-sidebar")
  ; right_sidebar_open =
      (fun () ->
        Pw.eval_js env
          "(() => { const el = document.querySelector('.cp__right-sidebar'); return !!el && el.classList.contains('open'); })()")
  ; clipboard_write = (fun text -> Util.clipboard_write env text)
  ; clipboard_write_png = clipboard_write_png env
  ; wait_for_image_asset = (fun () -> wait_for_image_asset env)
  ; wait_ms = (fun ms -> Util.wait_timeout env ms)
  }
