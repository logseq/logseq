(** Port of tag_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let uuid_re =
  "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"

let add_new_tags env title_prefix =
  let* () = Block.new_block env (title_prefix ^ "1 #" ^ title_prefix ^ "1") in
  let* () = Util.double_esc env in
  let* () = Block.new_block env (title_prefix ^ "2") in
  Util.set_tag env (title_prefix ^ "2")

let () =
  Fest.Promise.test "tag-alias-hashtag-completes-to-source-tag-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let suffix = Util.random_uuid () in
    let source_name = Const.name ("alias-source-" ^ suffix) in
    let alias_name = Const.name ("alias-target-" ^ suffix) in
    let* tag = Api.ls_api_call env "editor.createTag" [| Api.str source_name |] in
    let tag_uuid = Option.value ~default:"" (Api.get_uuid tag ()) in
    let* alias_page =
      Api.ls_api_call env "editor.createPage" [| Api.str alias_name; Api.obj [] |]
    in
    let alias_id = Option.value ~default:0 (Api.get_id alias_page ()) in
    let* _ =
      Api.ls_api_call env "editor.upsertBlockProperty"
        [| Api.str tag_uuid; Api.str ":block/alias";
           Api.arr [| Api.num (float_of_int alias_id) |] |]
    in
    let* () = Block.new_block env "" in
    let* editing = Util.editing_uuid env in
    let block_uuid = Option.value ~default:"" editing in
    let* () = Util.press_seq ~delay:20. env "#" in
    let* () = Util.press_seq ~delay:20. env alias_name in
    let* _ = E2e_assert.is_visible env ".ui__popover-content, .lui-popup-portal" in
    let* () =
      E2e_assert.have_count env
        ".ui__popover-content a.menu-link:has-text('Convert'), .lui-popup-portal a.menu-link:has-text('Convert')"
        0
    in
    let* () =
      E2e_assert.have_count env
        ".ui__popover-content a.menu-link:has-text('New tag'), .lui-popup-portal a.menu-link:has-text('New tag')"
        0
    in
    let source_item =
      Playwright.locator_first
        (Ls_locator.filter env ".ui__popover-content a, .lui-popup-portal a"
           ~has_text:source_name)
    in
    let* _ = E2e_assert.is_visible_l source_item in
    let* () = Pw.click_l source_item in
    let* () = Util.exit_edit env in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ".ls-block .block-title-wrap, .ls-block .block-tag"
           ~has_text:source_name)
    in
    let* block =
      Api.ls_api_call env "editor.getBlock" [| Api.str block_uuid |]
    in
    let encoded = Api.json_stringify block in
    Fest.equal (Util.contains_sub encoded tag_uuid) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "new-tag-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = add_new_tags env "tag-test-" in
    let* () = Util.exit_edit env in
    let* _ =
      E2e_assert.is_visible env
        ".ls-block .block-title-wrap a.tag:has-text('#tag-test-1')"
    in
    let* titles = Pw.all_text env ".ls-block .block-title-wrap" in
    let pattern = Js.Re.fromString uuid_re in
    Fest.equal (Array.exists (fun str -> Js.Re.test ~str pattern) titles) false Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "page-title-tag-autocomplete-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let tag_name = Const.name "page-title-autocomplete-tag" in
    let rec go = function
      | [] -> Js.Promise.resolve ()
      | page_name :: rest ->
          let* () = Ls_page.new_page env page_name in
          let* () =
            Pw.click env "div[data-testid='page title'] .block-title-wrap"
          in
          let* () = Pw.wait_for env "[data-testid='page title'] .editor-wrapper textarea:focus" in
          let* () = Keyboard.press_in_editor ~delay:30. env "End" in
          let* () = Util.press_seq env " " in
          let* draft = Pw.eval_js env "logseq.api.get_editing_block_content()" in
          Fest.equal draft (page_name ^ " ") Fest.expect;
          let* () = Util.press_seq env ("#" ^ tag_name) in
          let* _ =
            E2e_assert.is_visible_l
              (Ls_locator.filter env ~has_text:tag_name
                 ".ui__popover-content a.menu-link.chosen")
          in
          let* () = Keyboard.enter env in
          let* _ =
            E2e_assert.is_visible_l
              (Ls_locator.filter env ~has_text:tag_name
                 "div[data-testid='page title'] .block-tag")
          in
          let* draft = Pw.eval_js env "logseq.api.get_editing_block_content()" in
          Fest.equal draft (page_name ^ " ") Fest.expect;
          let* () = Util.exit_edit env in
          let* name = Ls_page.get_page_name env in
          Fest.equal name page_name Fest.expect;
          let* () =
            Pw.click env "div[data-testid='page title'] .block-title-wrap"
          in
          let* () = Keyboard.enter_in_editor env in
          let* _ = E2e_assert.is_hidden env Util.editor_q in
          let* name = Ls_page.get_page_name env in
          Fest.equal name page_name Fest.expect;
          go rest
    in
    let* () = go [ "new-tag-page-title"; "existing-tag-page-title" ] in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test
    "page-tag-conversion-persists-and-removes-tag-from-objects-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let tag_name = "page-tag-conversion" in
    let object_page = Const.name "page-tag-object" in
    let* () = Ls_page.new_page env tag_name in
    let* () = Keyboard.esc env in
    let* () = Pw.click env ".toolbar-dots-btn" in
    let* () = Pw.click env "[role='menuitem']:has-text('Convert to Tag')" in
    let* _ =
      E2e_assert.is_visible env "div[data-testid='page title'] :text('Tag')"
    in
    let* () = Ls_page.new_page env object_page in
    let* () = Block.save_block env "Tagged object" in
    let* () = Util.set_tag env tag_name in
    let* () = Keyboard.esc env in
    let object_url = Pw.url env in
    let* () = Pw.click env ".block-tag[data-tag-title='page-tag-conversion'] a" in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"Tagged object"
           ".ls-view-body")
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"Tagged object"
           ".ls-view-body")
    in
    let* () = Pw.click env ".toolbar-dots-btn" in
    let* () =
      Pw.click_l
        (Ls_locator.filter env
           ~has_text:"Convert Tag to Page"
           "[role='menuitem']")
    in
    let* () =
      Pw.click env "[role='alertdialog'] button:has-text('Convert Tag to Page')"
    in
    let* () =
      E2e_assert.have_count env "button:text('Add tag property')" 0
    in
    let* () = E2e_assert.have_count env ".page-tabs .ls-view-body" 0 in
    let* _ = Pw.navigate env object_url in
    let* _ = E2e_assert.is_visible env ".block-title-wrap:text('Tagged object')" in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf ".block-tag :text('%s')" tag_name)
        0
    in
    Fixtures.validate_graph env)

let journal_test name f =
  Fest.Promise.test name (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = f env in
      Fixtures.validate_graph env))

let complete ?(inline = false) env name =
  let* () = Util.press_seq env ~delay:15. (" #" ^ name) in
  let* () = E2e_assert.is_visible_l
    (Ls_locator.filter env ".ui__popover-content a.menu-link.chosen" ~has_text:name) in
  let* () = Keyboard.press env (if inline then "ControlOrMeta+Enter" else "Enter") in
  Pw.wait_for_hidden env ".ui__popover-content a.menu-link"

let chip name = Printf.sprintf ".block-tag[data-tag-title='%s']" name

let () =
  journal_test "multiword tag completion trims the name and preserves the surrounding text" (fun env ->
    let name = "Project Alpha" in
    let query prefix =
      let* () = Pw.click env ".block-add-button" in
      let* () = Util.press_seq ~delay:15. env (prefix ^ " #" ^ name ^ " ") in
      E2e_assert.is_visible_l
        (Ls_locator.filter env ".ui__popover-content a.menu-link.chosen" ~has_text:name)
    in
    let* _ = query "Inline" in
    let hint label binding =
      E2e_assert.is_visible env
        (Printf.sprintf ".ls-tag-search-hint > :has-text('%s') [data-shortcut-binding='%s']"
           label binding)
    in
    let* _ = hint "Add tag" "enter" in
    let* _ = hint "Show inline" (if Config.mac then "meta+enter" else "ctrl+enter") in
    let* () = Keyboard.press env "ControlOrMeta+Enter" in
    let* () = Pw.wait_for_hidden env ".ui__popover-content a.menu-link" in
    let* draft = Pw.eval_js env "logseq.api.get_editing_block_content()" in
    Fest.equal draft "Inline #[[Project Alpha]]" Fest.expect;
    let* () = Util.exit_edit env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env "a.tag:has-text('#Project Alpha')" in
    let* () = E2e_assert.have_count env (chip name) 0 in
    let* _ = query "Notes" in
    let* () = E2e_assert.have_count env ".ui__popover-content a.menu-link" 1 in
    let* () = Keyboard.enter env in
    let* _ = E2e_assert.is_visible env (chip name) in
    let* () = Util.press_seq env "next" in
    let* () = Util.exit_edit env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env ".ls-block:has-text('Notes next') .block-tag:has-text('Project Alpha')" in
    E2e_assert.have_count env (chip name) 1)

let () =
  journal_test "moving a tagged block keeps the separator only in the editor" (fun env ->
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "First" in
    let* () = Util.exit_edit env in
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "Notes" in
    let* () = complete env "Project Alpha" in
    let* _ = E2e_assert.is_visible env (chip "Project Alpha") in
    let* id = Api.editing_uuid env in
    let* () = Keyboard.press env (if Config.mac then "Meta+Shift+ArrowUp" else "Alt+Shift+ArrowUp") in
    let* _ = E2e_assert.is_visible env ".ls-block:has-text('Notes'):above(.ls-block:has-text('First'))" in
    let* draft = Pw.eval_js env "logseq.api.get_editing_block_content()" in
    Fest.equal draft "Notes " Fest.expect;
    let* () = Util.exit_edit env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env ".ls-block:has-text('Notes'):above(.ls-block:has-text('First'))" in
    let* block = Api.ls_api_call env "editor.getBlock" [| Api.str (Option.get id) |] in
    Fest.equal (Api.get_string block "title") (Some "Notes") Fest.expect;
    E2e_assert.have_count env (chip "Project Alpha") 1)

let () =
  journal_test "new tag attaches by identity across page collisions and namespaces" (fun env ->
    let* _ = Api.ls_api_call env "editor.createPage" [| Api.str "Atlas"; Api.obj [] |] in
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "Notes" in
    let* () = complete env "Atlas" in
    let* _ = E2e_assert.is_visible env (chip "Atlas") in
    let* () = complete env "Work/Client" in
    let* _ = E2e_assert.is_visible env (chip "Client") in
    let* () = Util.exit_edit env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env (chip "Client") in
    let* () = Pw.click env (chip "Atlas" ^ " a") in
    let* _ = E2e_assert.is_visible env ".ls-view-body:has-text('Notes')" in
    Js.Promise.resolve ())

let () =
  journal_test "bracketed inline tags keep the following word separate" (fun env ->
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "next" in
    let* () = Keyboard.press_in_editor env "Home" in
    let* () = Util.press_seq env "#[[Project" in
    let* () = Pw.wait_for env "#ui__ac a.chosen:has-text('Project')" in
    let* () = Keyboard.press_in_editor env "ControlOrMeta+Enter" in
    let* () = Pw.wait_for_hidden env "#ui__ac" in
    let* content = Util.edit_content env in
    Fest.deep_equal content "#[[Project]]next" Fest.expect;
    let* () = Util.exit_edit env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env ".block-title-wrap:has-text('next') a.tag[data-ref='project']" in
    Js.Promise.resolve ())

let () =
  journal_test "converting one tag preserves other inline tags" (fun env ->
    let journal = Pw.url env in
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "one" in
    let* () = complete ~inline:true env "Alpha" in
    let* () = Util.press_seq env " two" in
    let* () = complete ~inline:true env "Beta" in
    let* () = Util.exit_edit env in
    let* _ = E2e_assert.is_visible env "a.tag:has-text('#Beta')" in
    let* () = Pw.click env "a.tag:has-text('#Alpha')" in
    let* _ = E2e_assert.is_visible env ".ls-view-body:has-text('one')" in
    let* () = Pw.click env ".toolbar-dots-btn" in
    let* () = Pw.click env "[role=menuitem]:has-text('Convert Tag to Page')" in
    let* () = Pw.click env "[role=alertdialog] button:has-text('Convert Tag to Page')" in
    let* () = E2e_assert.have_count env ".page-tabs .ls-view-body" 0 in
    let* _ = Pw.navigate env journal in
    let* _ = E2e_assert.is_visible env "a.page-ref:has-text('Alpha')" in
    let* _ = E2e_assert.is_visible env "a.tag:has-text('#Beta')" in
    E2e_assert.have_count env (chip "Beta") 0)

let () =
  journal_test "tag removal cancels outside and activates from the keyboard" (fun env ->
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "Proposal" in
    let* () = complete env "Product" in
    let* _ = E2e_assert.is_visible env (chip "Product") in
    let* () = complete env "Release" in
    let* _ = E2e_assert.is_visible env (chip "Release") in
    let* () = Util.exit_edit env in
    let product = chip "Product" in
    let remove = Pw.q env (product ^ " .tag-x") in
    let mouse = Playwright.page_mouse (Pw.page env) in
    let* () = Pw.hover_l (Pw.q env product) in
    let* () = Pw.hover_l remove in
    let* () = Playwright.mouse_down mouse in
    let* () = Playwright.mouse_move mouse 20. 450. in
    let* () = Playwright.mouse_up mouse in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env product in
    let* () = Playwright.focus (Pw.q env (product ^ " a")) in
    let* () = E2e_assert.is_visible_l remove in
    let* () = Keyboard.shift_tab env in
    let* () = Keyboard.press env "Space" in
    let* () = E2e_assert.have_count env product 0 in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env (chip "Release") in
    E2e_assert.have_count env product 0)

let () =
  journal_test "restored tag pane loads its object table" (fun env ->
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq env "Proposal" in
    let* () = complete env "Product" in
    let* _ = E2e_assert.is_visible env (chip "Product") in
    let* () = Util.exit_edit env in
    let* () = Pw.click_l ~modifiers:[|"Shift"|] (Pw.q env (chip "Product" ^ " a")) in
    let table = Panes.selected ^ " .ls-view-body:has-text('Proposal')" in
    let* _ = E2e_assert.is_visible env table in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env table in
    Js.Promise.resolve ())

let () =
  journal_test "new tag dialog keeps its property picker open" (fun env ->
    let* () = Keyboard.press env "ControlOrMeta+k" in
    let* _ = E2e_assert.is_visible env ".cp__cmdk-search-input" in
    let* () = Util.press_seq ~delay:25. env "#MeetingNotes" in
    let* _ = E2e_assert.is_visible env ".search-results :text('Create tag called')" in
    let* () = Keyboard.enter env in
    let add = ".ls-dialog-block button:has-text('Add property')" in
    let choice = ".ls-property-dialog :text('Description')" in
    let* () = Pw.click env add in
    let* _ = E2e_assert.is_visible env choice in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.is_visible env add in
    let* _ = E2e_assert.is_hidden env choice in
    let* () = Pw.click env add in
    let* () = Pw.click env choice in
    let* _ = E2e_assert.is_visible env ".ls-dialog-block :text('Description')" in
    Keyboard.esc env)

let () =
  journal_test "title tag cancellation and completion preserve text past the query" (fun env ->
    let* () = Pw.click env ".block-add-button" in
    let* () = Util.press_seq ~delay:20. env "[[Brief Report" in
    let* _ = E2e_assert.is_visible env "a.menu-link.chosen:has-text('Brief Report')" in
    let* () = Keyboard.enter env in
    let* () = Util.exit_edit env in
    let* () = Pw.click env "a.page-ref:has-text('Brief Report')" in
    let title = "[data-testid='page title']" in
    let choose ~original ~suffix ~edit ~expected key =
      let* () = Pw.click env
        (Printf.sprintf "%s .block-title-wrap:has-text('%s')" title original) in
      let* () = Pw.wait_for env "[data-testid='page title'] .editor-wrapper textarea:focus" in
      let* () = Keyboard.press_in_editor ~delay:30. env "End" in
      let rec move_left = function
        | 0 -> Js.Promise.resolve ()
        | n -> let* () = Keyboard.press_in_editor ~delay:20. env "ArrowLeft" in move_left (n - 1)
      in
      let* () = move_left (String.length suffix) in
      let* () = Util.press_seq ~delay:20. env (if suffix = "" then " #Task" else "#Task") in
      let* _ = E2e_assert.is_visible env "a.menu-link.chosen:has-text('Task')" in
      let* () = edit () in
      let* () = Keyboard.press env key in
      let* () = Pw.wait_for_hidden env "a.menu-link.chosen" in
      let* () = Util.exit_edit env in
      let* name = Ls_page.wait_page_name env expected in
      Fest.equal name expected Fest.expect;
      Js.Promise.resolve ()
    in
    let append text () =
      let* () = Keyboard.press_in_editor ~delay:30. env "End" in
      Util.press_seq ~delay:20. env text
    in
    let* () = choose ~original:"Brief Report" ~suffix:"Report" ~edit:(append "s")
      ~expected:"Brief Reports" "Escape" in
    let* () = choose ~original:"Brief Reports" ~suffix:""
      ~edit:(fun () ->
        let* () = Keyboard.press_in_editor ~delay:30. env "Home" in
        let* () = Util.press_seq ~delay:20. env "Weekly " in
        Keyboard.press_in_editor ~delay:30. env "Home")
      ~expected:"Weekly Brief Reports" "Escape" in
    let* () = E2e_assert.have_count env (title ^ " " ^ chip "Task") 0 in
    let* () = choose ~original:"Weekly Brief Reports" ~suffix:"Reports" ~edit:(append " 2026")
      ~expected:"Weekly Brief Reports 2026" "Enter" in
    let* _ = E2e_assert.is_visible env (title ^ " " ^ chip "Task") in
    Js.Promise.resolve ())
