open Fest.Promise

let wait env predicate =
  let* _ = Playwright.wait_for_function (Env.page env) predicate in
  Js.Promise.resolve ()

let text env selector expected =
  Playwright.expect_to_have_text
    (Playwright.expect (Pw.q env selector)) expected [%mel.obj { timeout = 5000. }]

let uuid block = Option.get (Api.get_string block "uuid")

let visit env page =
  let* () = Pw.eval_js_arg env "uuid => { location.hash = '#/page/' + uuid; }" (uuid page) in
  text env "[data-testid='page title'] .block-title-wrap"
    (Option.get (Api.get_string page "title"))

let create_page env prefix =
  let name = prefix ^ "-" ^ Util.random_uuid () in
  let* page = Api.ls_api_call env "editor.createPage" [| Api.str name |] in
  let* () = visit env page in
  Js.Promise.resolve page

let append env page content =
  Api.ls_api_call env "editor.appendBlockInPage"
    [| Api.str (uuid page); Api.str content |]

let edit env block =
  let* () = Pw.click env ("#block-content-" ^ uuid block) in
  wait env
    (Printf.sprintf
       "() => document.activeElement?.matches('.ed-input[data-block-id=\"%s\"]')"
       (uuid block))

let open_settings_editor env =
  let* () = Pw.click env "#toolbar-dots-btn" in
  let* () = Pw.click_l (Pw.get_by_role env "menuitem" ~name:"Settings") in
  let* () = Pw.click env ".settings-menu-item[data-id='editor']" in
  Pw.wait_for_l (Pw.q env "#settings .lui-select:not([disabled])")

let t name body =
  Fest.Promise.test name (fun () ->
      Fixtures.with_page_open (fun env ->
          let* _ = E2e_assert.graph_loaded env in
          body env))

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]
external expect_in_viewport : Playwright.assertion -> 'a Js.t -> unit Js.Promise.t =
  "toBeInViewport" [@@mel.send]

type pdf_bytes
external print_pdf : Playwright.page -> pdf_bytes Js.Promise.t = "pdf" [@@mel.send]
external encode : pdf_bytes -> string -> string = "toString" [@@mel.send]

let () =
  t "pdf-library-loads-on-first-document" (fun env ->
      let page = Env.page env in
      let* unloaded = Playwright.evaluate page
          "!window.pdfjsLib && !window.pdfjsViewer" in
      Fest.equal unloaded true Fest.expect;
      let* fixture = Playwright.browser_new_page (Playwright.context_browser (Playwright.page_context page)) in
      let* () = Playwright.evaluate fixture
          "document.body.textContent = 'Journals example page';" in
      let* bytes = print_pdf fixture in
      let* () = Playwright.page_close fixture in
      let* url = Pw.eval_js_arg env
          {|encoded => {
            const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
            const url = URL.createObjectURL(new Blob([bytes], {type: 'application/pdf'}));
            logseq.sdk.assets.built_in_open(url);
            return url;
          }|} (encode bytes "base64") in
      let* _ = Pw.wait_for env ".extensions__pdf-container .textLayer :text('Journals example page')" in
      let* _ = E2e_assert.is_visible env ".extensions__pdf-container canvas" in
      let* () = Playwright.evaluate page
          {|window.lsActivePdfViewer.eventBus.dispatch('find', {
              source: window, type: '', query: 'example', highlightAll: true, phraseSearch: true
            });|} in
      let* _ = E2e_assert.is_visible env ".textLayer .highlight" in
      Pw.eval_js_arg env "url => URL.revokeObjectURL(url)" url);

  t "typed-block-command-preserves-source-test" (fun env ->
      let rec commands = function
        | [] -> Js.Promise.resolve ()
        | command :: rest ->
            let* page = create_page env "typed-command" in
            let* source = append env page "alpha beta" in
            let* () = edit env source in
            let* () = Pw.press env "End" in
            let* () = Playwright.press_sequentially (Pw.q env ".ed-input") (" /" ^ command) in
            let* () = Pw.click env "#ui__ac-inner .menu-link.chosen" in
            let* _ = Pw.wait_for env "[data-node-type='code']" in
            let* original = Api.ls_api_call env "editor.getBlock" [| Api.str (uuid source) |] in
            let* inserted = Api.ls_api_call env "editor.getNextSiblingBlock" [| Api.str (uuid source) |] in
            Fest.equal (Api.get_string original "content") (Some "alpha beta") Fest.expect;
            Fest.equal (Api.get_string inserted "content") (Some "") Fest.expect;
            let parent_id block = Option.get (Api.get_int (Api.get_raw block "parent") "id") in
            Fest.equal (parent_id inserted) (parent_id original) Fest.expect;
            Fest.equal (parent_id inserted) (Option.get (Api.get_int page "id")) Fest.expect;
            Fest.equal (Api.get_string inserted ":logseq.property.node/display-type") (Some "code") Fest.expect;
            let* () = Pw.press env "Escape" in
            commands rest
      in
      commands [ "code block"; "calculator" ]);

  t "add-property-anchors-at-editor-and-restores-focus" (fun env ->
      let* page = create_page env "property-popup" in
      let* item = append env page "first" in
      let* () = edit env item in
      let* () = Pw.press_all env [ "End"; "x"; (if Config.mac then "Meta+p" else "Control+Alt+p") ] in
      let* () = wait env (Printf.sprintf
          {|(() => {
            const editor = document.getElementById('editor-edit-block-%s');
            const picker = document.querySelector('.lui-popover .ls-property-dialog');
            if (!editor || !picker || !picker.querySelector('input:focus')) return false;
            const anchor = editor.getBoundingClientRect();
            const menu = picker.getBoundingClientRect();
            return Math.abs(anchor.left - menu.left) < 10 && Math.abs(anchor.bottom - menu.top) < 10;
          })()|} (uuid item)) in
      let* () = Pw.press env "Escape" in
      let* () = wait env (Printf.sprintf
          {|!document.querySelector('.ls-property-dialog') &&
            document.activeElement.matches('.ed-input[data-block-id="%s"]')|} (uuid item)) in
      let* () = Pw.press_all env [ "y"; "Escape" ] in
      text env ("#block-content-" ^ uuid item ^ " .block-title-wrap") "firstxy");

  t "move-block-while-editing-preserves-draft-and-focus" (fun env ->
      let* page = create_page env "move-editing" in
      let* first = append env page "first" in
      let* item = append env page "second" in
      let* _ = append env page "last" in
      let* () = edit env item in
      let* () = Pw.press_all env [ "End"; "x" ] in
      let move direction before after =
        let chord = (if Config.mac then "Meta" else "Alt") ^ "+Shift+Arrow" ^ direction in
        let* () = Pw.press env chord in
        wait env (Printf.sprintf
            {|(() => {
              const a = document.getElementById('ls-block-%s');
              const b = document.getElementById('ls-block-%s');
              const input = document.activeElement;
              return a && b && (a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING)
                && input.matches('.ed-input[data-block-id="%s"]');
            })()|} (uuid before) (uuid after) (uuid item))
      in
      let* () = move "Up" item first in
      let* () = move "Down" first item in
      let* () = Pw.press env "Escape" in
      text env ("#block-content-" ^ uuid item ^ " .block-title-wrap") "secondx");

  t "move-across-parents-keeps-selection-test" (fun env ->
      let* page = create_page env "move-selection" in
      let block ?(children = [||]) content =
        Api.obj [ "content", Api.str content; "children", Api.arr children ]
      in
      let* blocks = Api.ls_api_call env "editor.insertBatchBlock"
          [| Api.str (uuid page);
             Api.arr [| block "parent-a" ~children:[| block "item" |];
                        block "parent-b"; block "parent-c";
                        block "parent-d" ~children:[| block "tail" |] |] |] in
      let find title = Array.find_opt (fun b -> Api.get_string b "content" = Some title) blocks |> Option.get in
      let item = find "item" and parent = find "parent-d" in
      let* () = edit env item in
      let* () = Pw.press env "Escape" in
      let chord = (if Config.mac then "Meta" else "Alt") ^ "+Shift+ArrowDown" in
      let* () = Pw.press_all env [ chord; chord; chord ] in
      (* Projected rows are siblings. Verify the new parent on the rendered occurrence. *)
      let* _ = Pw.wait_for env (Printf.sprintf
          ".page-blocks-inner[data-projection-parent='%s'] #ls-block-%s"
          (uuid parent) (uuid item)) in
      let* () = Pw.press env "Shift+ArrowDown" in
      let* () = wait env
          "async () => (await logseq.api.get_selected_blocks()).map(b => b.content).join('|') === 'item|tail'" in
      let* selected = Api.ls_api_call env "editor.getSelectedBlocks" [||] in
      Fest.deep_equal (Array.to_list (Array.map (fun b -> Api.get_string b "content") selected))
        [ Some "item"; Some "tail" ] Fest.expect;
      Js.Promise.resolve ());

  t "linked-reference-heading-previews-the-source-page" (fun env ->
      let* target = create_page env "hover-target" in
      let* source = create_page env "hover-source" in
      let* _ = append env source "Only on the source page" in
      let name = Option.get (Api.get_string target "title") in
      let* _ = append env source ("See [[" ^ name ^ "]] here") in
      let* () = visit env target in
      let heading = Pw.q env (Printf.sprintf ".references a.page-ref[data-uuid='%s']" (uuid source)) in
      let page = Env.page env in
      let check_preview () =
        let* () = Pw.hover_l heading in
        let block = Playwright.locator_get_by_text ~exact:true
            (Pw.q env ".ls-preview-popup") "Only on the source page" in
        let* () = expect_in_viewport (Playwright.expect block) [%mel.obj { ratio = 1. }] in
        let* () = Playwright.mouse_move (Playwright.page_mouse page) 0. 0. in
        E2e_assert.have_count env ".ls-preview-popup" 0
      in
      let* () = check_preview () in
      let* bounds = Playwright.bounding_box heading in
      let box = Option.get (Js.Nullable.toOption bounds) in
      let height = int_of_float (ceil (Playwright.box_y box +. Playwright.box_height box)) + 6 in
      let* () = set_viewport_size page [%mel.obj { width = 1280; height }] in
      check_preview ());

  t "page-self-mentions-are-excluded-from-references" (fun env ->
      let* page = create_page env "self-ref-page" in
      let name = Option.get (Api.get_string page "title") in
      let* _ = append env page ("self-linked-mention-block [[" ^ name ^ "]]") in
      let* _ = append env page ("self-unlinked-mention-block " ^ name) in
      let* () = visit env page in
      let* () = E2e_assert.have_count_l (Ls_locator.filter env ".references" ~has_text:"self-linked-mention-block") 0 in
      let* () = E2e_assert.have_count_l (Ls_locator.filter env ".unlinked-references" ~has_text:"self-unlinked-mention-block") 0 in
      let* other = create_page env "self-ref-other" in
      let* _ = append env other ("other-linked-mention-block [[" ^ name ^ "]]") in
      let* _ = append env other ("other-unlinked-mention-block " ^ name) in
      let* () = visit env page in
      let* () = E2e_assert.is_visible_l (Ls_locator.filter env ".references" ~has_text:"other-linked-mention-block") in
      let* () = E2e_assert.is_visible_l (Ls_locator.filter env ".references" ~has_text:(Option.get (Api.get_string other "title"))) in
      let* () = E2e_assert.have_count_l (Ls_locator.filter env ".references" ~has_text:"self-linked-mention-block") 0 in
      let* () = Pw.click env ".unlinked-references .ls-foldable-title-control" in
      let* () = E2e_assert.is_visible_l (Ls_locator.filter env ".unlinked-references" ~has_text:"other-unlinked-mention-block") in
      let* () = E2e_assert.is_visible_l (Ls_locator.filter env ".unlinked-references" ~has_text:(Option.get (Api.get_string other "title"))) in
      E2e_assert.have_count_l (Ls_locator.filter env ".unlinked-references" ~has_text:"self-unlinked-mention-block") 0);

  t "property-panel-shares-width-with-long-values" (fun env ->
      let* page = create_page env "property-panel-width" in
      let* block = append env page "Panel owner" in
      let name = "steps-" ^ Util.random_uuid () in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str name; Api.obj [ "type", Api.str "default" ] |] in
      let value = String.concat " " (List.init 24 (fun _ -> "Follow the steps.")) in
      let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid block); Api.str name; Api.str value |] in
      let* _ = create_page env "other" in
      let* () = visit env page in
      let row = Ls_locator.filter env ("#ls-block-" ^ uuid block ^ " .property-panel-row") ~has_text:name in
      let* () = E2e_assert.is_visible_l row in
      let width locator =
        let* bounds = Playwright.bounding_box locator in
        Js.Promise.resolve (Playwright.box_width (Option.get (Js.Nullable.toOption bounds))) in
      let* total = width row in
      let* key = width (Pw.sub row ".property-key-panel") in
      let* value = width (Pw.sub row ".property-value-panel") in
      Fest.ok (key > 0. && value >= total *. 0.45 && total -. key -. value <= 26.) Fest.expect;
      Js.Promise.resolve ());

  t "tagged-page-show-hidden-when-all-tag-props-hide-empty-test" (fun env ->
      let* page = create_page env "hidden-tag-properties" in
      let property_name = "hide-empty-" ^ Util.random_uuid () in
      let* property = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str property_name; Api.obj [ "type", Api.str "default" ] |] in
      let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid property); Api.str "logseq.property/hide-empty-value"; Api.bool true |] in
      let* tag = Api.ls_api_call env "editor.createTag"
          [| Api.str ("Hidden Tag " ^ Util.random_uuid ());
             Api.obj [ "tagProperties", Api.arr [| Api.obj [ "name", Api.str property_name ] |] ] |] in
      let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid page); Api.str "block/tags"; Api.num (float_of_int (Option.get (Api.get_int tag "id"))) |] in
      let* () = visit env page in
      let row = Ls_locator.filter env ".ls-page-properties .property-pair" ~has_text:property_name in
      let toggle = Ls_locator.filter env ".hidden-properties-toggle-key" ~has_text:"Show hidden properties" in
      let* () = E2e_assert.have_count_l row 0 in
      let* () = E2e_assert.is_visible_l toggle in
      let* () = Pw.click_l toggle in
      let* () = E2e_assert.is_visible_l row in
      let* _ = Api.ls_api_call env "editor.openInRightSidebar" [| Api.str (uuid page) |] in
      let* () = Pw.click env ".cp__right-sidebar button:has-text('Open properties')" in
      let* () = Pw.click env ".cp__right-sidebar .hidden-properties-toggle-key:has-text('Show hidden properties')" in
      let* () = E2e_assert.have_count_l row 2 in
      let* () = Pw.click env ".cp__right-sidebar .hidden-properties-toggle-key" in
      let* () = E2e_assert.have_count_l row 1 in
      E2e_assert.have_count_l (Ls_locator.filter env ".cp__right-sidebar .property-pair" ~has_text:property_name) 0);

  t "property-interaction-sidebar-table-target" (fun env ->
      let create_tag name = Api.ls_api_call env "editor.createTag" [| Api.str name |] in
      let* main = create_tag "Roadmap" in
      let* sidebar = create_tag "Release" in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str "Estimate"; Api.obj ["type", Api.str "number"] |] in
      let* () = visit env main in
      let* _ = Api.ls_api_call env "editor.openInRightSidebar" [| Api.str (uuid sidebar) |] in
      let* () = Pw.click env ".cp__right-sidebar button:has-text('New property')" in
      let* () = Pw.fill env ".ls-property-dialog input" "Estimate" in
      let* () = Pw.click env ".ls-property-dialog button:has-text('Estimate')" in
      let* _ = E2e_assert.is_visible env ".cp__right-sidebar .ls-table-header-cell:has-text('Estimate')" in
      E2e_assert.have_count env ".ls-table-header-cell:has-text('Estimate')" 1);

  t "property-interaction-unset-only-removes-present-properties" (fun env ->
      let* page = create_page env "bulk" in
      let* first = append env page "First item" in
      let* second = append env page "Next item" in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str "Approved"; Api.obj ["type", Api.str "checkbox"] |] in
      let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid second); Api.str "Approved"; Api.bool false |] in
      let* () = edit env first in
      let* () = Pw.press_all env ["Escape"; "Shift+ArrowDown"] in
      let* () = Pw.click_l (Util.get_by_text env "Unset property" true) in
      let* () = Pw.wait_for env ".ls-property-dialog button:has-text('Approved'):has-text('1/2')" in
      let* () = Pw.fill env ".ls-property-dialog input" "Nonexistent" in
      let* () = E2e_assert.have_count env ".ls-property-dialog button:has-text('New option')" 0 in
      let* () = Pw.press env "Enter" in
      let* () = Pw.fill env ".ls-property-dialog input" "Approved" in
      let* () = Pw.click env ".ls-property-dialog button:has-text('Approved')" in
      wait env (Printf.sprintf "async () => (await logseq.api.get_block_property('%s', 'Approved')) == null"
        (uuid second)));

  t "property-interaction-number-commit" (fun env ->
      let* page = create_page env "numbers" in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str "Estimate"; Api.obj ["type", Api.str "number"] |] in
      let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid page); Api.str "Estimate"; Api.num 11. |] in
      let selector = ".ls-page-properties .property-pair:has-text('Estimate')" in
      let change value key =
        let* () = Pw.click env (selector ^ " .pv-scalar") in
        let* () = Pw.fill env (selector ^ " input") value in
        Pw.press env key in
      let* () = change "abc" "Escape" in
      let* () = text env (selector ^ " .pv-scalar") "11" in
      let* () = change "15" "Escape" in
      let* () = text env (selector ^ " .pv-scalar") "15" in
      let* () = Pw.click env (selector ^ " .pv-scalar") in
      let* () = Pw.fill env (selector ^ " input") "0" in
      let* () = Pw.click env "[data-testid='page title']" in
      let* () = text env (selector ^ " .pv-scalar") "0" in
      let* () = change "22" "Enter" in
      let* () = text env (selector ^ " .pv-scalar") "22" in
      let* () = Pw.refresh env in
      let* () = text env (selector ^ " .pv-scalar") "22" in
      let* () = change "" "Enter" in
      Pw.wait_for_hidden env selector);

  t "property-interaction-table-keyboard-edit" (fun env ->
      let* page = create_page env "records" in
      let* tag = Api.ls_api_call env "editor.createTag" [| Api.str "Milestone";
        Api.obj ["tagProperties", Api.arr [|
          Api.obj ["name", Api.str "Estimate"; "schema", Api.obj ["type", Api.str "number"]];
          Api.obj ["name", Api.str "Approved"; "schema", Api.obj ["type", Api.str "checkbox"]]
        |]] |] in
      let set name value = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid page); Api.str name; value |] in
      let* _ = set "block/tags" (Api.get_raw tag "id") in
      let* _ = set "Estimate" (Api.num 11.) in
      let* _ = set "Approved" (Api.bool false) in
      let* () = visit env tag in
      let cell = ".ls-table-cell[id$='/Estimate']" in
      let* () = Playwright.focus (Pw.q env cell) in
      let* () = Pw.press env "F2" in
      let* () = Pw.fill env ".ls-table-cell input:focus" "17" in
      let* () = Pw.press env "Escape" in
      let* () = text env (cell ^ ":focus") "11" in
      let* () = Pw.press env "F2" in
      let* () = Pw.fill env ".ls-table-cell input:focus" "abc" in
      let* () = Pw.press env "Enter" in
      let* () = Pw.fill env ".ls-table-cell input:focus" "17" in
      let* () = Pw.press env "Enter" in
      let* () = Pw.wait_for env (cell ^ ":focus:has-text('17')") in
      let checkbox = ".ls-table-row .ls-table-cell:has(input[aria-label='Approved'])" in
      let* () = Pw.press env "ArrowRight" in
      let* () = Pw.wait_for env (checkbox ^ ":focus") in
      let* () = Pw.press env "Space" in
      let* () = Pw.wait_for env (checkbox ^ " input:checked") in
      let* () = Playwright.focus (Pw.q env checkbox) in
      let* () = Pw.press env "F2" in
      let* () = Pw.wait_for env (checkbox ^ " input:focus:checked") in
      let* () = Pw.press env "Space" in
      wait env (Printf.sprintf "async () => (await logseq.api.get_block_property('%s', 'Approved')) === false"
        (uuid page)));

  t "property-interaction-edit-group-key" (fun env ->
      let* page = create_page env "grouped" in
      let* other = append env page "Second estimate" in
      let* tag = Api.ls_api_call env "editor.createTag" [| Api.str "Release";
        Api.obj ["tagProperties", Api.arr [|
          Api.obj ["name", Api.str "Estimate"; "schema", Api.obj ["type", Api.str "number"]]
        |]] |] in
      let seed owner estimate =
        let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
            [| Api.str (uuid owner); Api.str "block/tags"; Api.get_raw tag "id" |] in
        Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid owner); Api.str "Estimate"; Api.num estimate |] in
      let* _ = seed other 6. in
      let* _ = seed page 3. in
      let* () = visit env tag in
      let* () = Pw.click env ".ls-view-head button[aria-label='Show more']" in
      let* () = Pw.hover_l (Pw.q env ".ui__dropdown-menu-content :text-is('Group by')") in
      let* () = Pw.click env "[role='menuitemcheckbox']:has-text('Estimate')" in
      let row = ".ls-table-cell[id*='-cell-g'][id*='" ^ uuid page ^ "']" in
      let cell = row ^ "[id$='/Estimate']" in
      let* original = Pw.attr env cell "id" in
      let* () = Playwright.focus (Pw.q env cell) in
      let* () = Pw.press env "F2" in
      let* () = Pw.fill env ".ls-table-cell input:focus" "13" in
      let* () = Pw.press env "Enter" in
      let* () = text env (cell ^ ":focus:not([id='" ^ Option.get original ^ "'])") "13" in
      let* () = Pw.press env "ArrowLeft" in
      Pw.wait_for env (row ^ ":focus:not([id$='/Estimate'])"));

  t "property-interaction-pill-arrows" (fun env ->
      let* page = create_page env "pill-arrows" in
      let* block = append env page "Owner" in
      let add name value =
        let* _ = Api.ls_api_call env "editor.upsertProperty"
            [| Api.str name; Api.obj ["type", Api.str "number"] |] in
        Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid block); Api.str name; Api.num value |] in
      let* _ = add "Points" 42. in
      let* _ = add "Count" 83. in
      let* next = append env page "Next row" in
      let focus name = Pw.wait_for env (".bottom-property-pill:focus:has-text('" ^ name ^ "')") in
      let* () = edit env block in
      let* () = Pw.press_all env ["End"; "ArrowDown"] in
      let* () = focus "Points" in
      let* () = Pw.press_all env ["ArrowRight"; "ArrowRight"] in
      let* () = focus "Count" in
      let* () = wait env "getComputedStyle(document.activeElement).boxShadow.includes('1px inset')" in
      let* () = Pw.press_all env ["ArrowLeft"; "ArrowLeft"] in
      let* () = focus "Points" in
      let row = Pw.q env ".bottom-properties-row" in
      let* () = Playwright.focus row in
      let* () = Pw.press env "ArrowRight" in
      let* () = focus "Points" in
      let* () = Playwright.focus row in
      let* () = Pw.press env "ArrowUp" in
      let* () = Pw.wait_for env (".ed-input:focus[data-block-id='" ^ uuid block ^ "']") in
      let* () = Pw.press_all env ["x"; "ArrowDown"] in
      let* () = focus "Points" in
      let* () = Pw.wait_for env ("#block-content-" ^ uuid block ^ ":has-text('Ownerx')") in
      let* () = Pw.press env "ArrowDown" in
      let* () = Pw.wait_for env (".ed-input:focus[data-block-id='" ^ uuid next ^ "']") in
      let* () = Pw.press env "ArrowUp" in
      let* () = focus "Points" in
      let* () = Pw.press env "Enter" in
      let* () = Pw.fill env ".bottom-property-pill input:focus" "123" in
      let* () = Pw.press env "Escape" in
      text env ".bottom-property-pill:visible:has-text('Points') .pv-scalar" "123");

  t "property-interaction-pill-and-text-value" (fun env ->
      let* page = create_page env "mixed-properties" in
      let* block = append env page "Owner" in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str "Points"; Api.obj ["type", Api.str "number"] |] in
      let set name value = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid block); Api.str name; value |] in
      let* _ = set "Points" (Api.num 42.) in
      let* _ = set "Description" (Api.str "Details") in
      let* next = append env page "Next row" in
      let pill = ".bottom-property-pill:focus:has-text('Points')" in
      let field = ".property-value-panel .ls-block[data-block-title='Details'] .ed-input:focus" in
      let* () = edit env block in
      let* () = Pw.press_all env ["End"; "ArrowDown"] in
      let* () = Pw.wait_for env pill in
      let* () = Pw.press env "ArrowDown" in
      let* () = Pw.wait_for env field in
      let* () = Pw.press env "ArrowDown" in
      let* () = Pw.wait_for env (".ed-input:focus[data-block-id='" ^ uuid next ^ "']") in
      let* () = Pw.press env "ArrowUp" in
      let* () = Pw.wait_for env field in
      let* () = Pw.press env "ArrowUp" in
      Pw.wait_for env pill);

  t "property-interaction-collapse-fitting-pill" (fun env ->
      let* page = create_page env "fitting-pill" in
      let* block = append env page "Review estimate" in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
          [| Api.str "Estimate"; Api.obj ["type", Api.str "number"] |] in
      let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid block); Api.str "Estimate"; Api.num 3. |] in
      let* () = Pw.click env ("#block-content-" ^ uuid block) in
      let* () = Pw.wait_for env ".ed-input:focus" in
      let* () = Pw.press_all env ["End"; "ArrowDown"] in
      let* () = Pw.wait_for env ".bottom-property-pill:focus" in
      let* () = Pw.press env "Enter" in
      let* () = Pw.wait_for env ".bottom-property-pill input:focus" in
      let* () = Pw.press env "Escape" in
      let* () = Pw.wait_for env ".bottom-property-pill:focus" in
      let* () = Pw.press_all env ["ArrowRight"; "Enter"] in
      let* () = Pw.wait_for_hidden env ".bottom-property-expand-btn[aria-expanded='true']" in
      let* () = Pw.wait_for env ".bottom-property-pill:focus" in
      let* () = Pw.press env "Enter" in
      Pw.wait_for env ".bottom-property-pill input:focus");

  t "property-interaction-sidebar-pills" (fun env ->
      let* page = create_page env "sidebar-pills" in
      let* block = append env page "Review onboarding" in
      let set name ty value =
        let* _ = Api.ls_api_call env "editor.upsertProperty"
            [| Api.str name; Api.obj ["type", Api.str ty] |] in
        Api.ls_api_call env "editor.upsertBlockProperty"
          [| Api.str (uuid block); Api.str name; value |] in
      let* _ = set "Estimate" "number" (Api.num 3.) in
      let* _ = set "Brief" "string" (Api.str "First run") in
      let* _ = set "Approved" "checkbox" (Api.bool false) in
      let* _ = Api.ls_api_call env "editor.openInRightSidebar" [| Api.str (uuid page) |] in
      let sidebar = ".cp__right-sidebar " in
      let* () = Pw.click env (sidebar ^ "#block-content-" ^ uuid block) in
      let* () = Pw.wait_for env (sidebar ^ ".ed-input:focus") in
      let* () = Pw.press_all env ["End"; "ArrowDown"] in
      let* () = Pw.wait_for env (sidebar ^ ".bottom-property-pill:focus:has-text('Estimate')") in
      let* () = Pw.press env "ArrowRight" in
      let* () = Pw.wait_for env (sidebar ^ ".bottom-property-pill:focus:has-text('Brief')") in
      let* () = Pw.press env "Enter" in
      let* () = Pw.wait_for env (sidebar ^ ".bottom-property-pill input:focus") in
      wait env "document.activeElement.value === 'First run'");

  t "property-interaction-reopen-deadline" (fun env ->
      let* _ = create_page env "dates" in
      let* () = Pw.click env "button:has-text('Set property')" in
      let* () = Pw.fill env ".ls-property-dialog input" "Deadline" in
      let* () = Pw.click env ".ls-property-dialog button:has-text('Deadline')" in
      let* _ = E2e_assert.is_visible env ".ui__calendar-day:focus" in
      let* () = Pw.press_all env ["ArrowRight"; "Enter"] in
      let row = Pw.q env ".ls-page-properties .property-pair:has-text('Deadline')" in
      let* () = Pw.wait_for_l row in
      let* () = Pw.press env "Escape" in
      let* () = Pw.hover_l row in
      let* () = Pw.click_l (Pw.sub row "button[aria-label='Edit']") in
      let* _ = E2e_assert.is_visible env ".ls-property-date-picker .ui__calendar-day:focus" in
      let* () = Pw.press env "Escape" in
      let* () = Pw.click env ".ls-page-properties button:has-text('Add property')" in
      Pw.wait_for env ".ls-property-dialog input:focus");

  t "preferred-date-format-survives-reload-test" (fun env ->
      let* _ = create_page env "journal-format" in
      let preferred = "yyyy-MM-dd" in
      let format_query = Api.str "[:find ?format . :where [?journal :db/ident :logseq.class/Journal] [?journal :logseq.property.journal/title-format ?format]]" in
      let* original = Api.ls_api_call env "datascript_query" [| format_query |] in
      Fest.equal (original <> preferred) true Fest.expect;
      let* () = open_settings_editor env in
      let* () = Pw.click env "#settings .lui-select" in
      let* () = Pw.click_l (Playwright.locator_get_by_text ~exact:true (Pw.q env ".ls-select-content") preferred) in
      let* _ = E2e_assert.is_visible env ".lui-toast:has-text('Please refresh the app')" in
      let* () = Pw.wait_for_hidden_l (Pw.q env "#settings") in
      let* saved = Api.ls_api_call env "datascript_query" [| format_query |] in
      Fest.equal saved preferred Fest.expect;
      let* _ = Pw.refresh env in
      let* _ = E2e_assert.graph_loaded env in
      let* persisted = Api.ls_api_call env "datascript_query" [| format_query |] in
      Fest.equal persisted preferred Fest.expect;
      let* () = open_settings_editor env in
      let* () = text env "#settings .lui-select" preferred in
      let* () = Pw.click_l (Pw.get_by_role env "button" ~name:"Close") in
      let* journal = Api.ls_api_call env "editor.createJournalPage" [| Api.str "2026-01-15" |] in
      let* () = visit env journal in
      text env "[data-testid='page title'] .block-title-wrap" "2026-01-15")
