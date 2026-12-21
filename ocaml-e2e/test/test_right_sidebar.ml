(** Port of right_sidebar_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let use_dark_neutral_theme env =
  let* _ =
    Pw.eval_js env
      "window.logseq.api.set_theme_mode('dark');\n\
      \    window.logseq.api.set_state_from_store(['ui/system-theme?'], \
       false);\n\
      \    window.logseq.api.set_state_from_store(['ui/radix-color'], \
       'none');"
  in
  Util.wait_timeout env 100.

let right_sidebar_backgrounds env =
  Pw.eval_js env
    "(() => {\n\
    \          const topbar = \
     document.querySelector('.cp__right-sidebar-topbar');\n\
    \          const inner = \
     document.querySelector('.cp__right-sidebar-inner');\n\
    \          return [\n\
    \            getComputedStyle(topbar).backgroundColor,\n\
    \            getComputedStyle(inner).backgroundColor,\n\
    \            document.documentElement.dataset.theme,\n\
    \            document.documentElement.dataset.color\n\
    \          ].join('|');\n\
    \        })()"

let () =
  Fest.Promise.test "right-sidebar-topbar-uses-dark-neutral-background"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = use_dark_neutral_theme env in
    let* () = Pw.click env ".toggle-right-sidebar" in
    let* _ =
      E2e_assert.is_visible env
        ".cp__right-sidebar.open .cp__right-sidebar-topbar"
    in
    let* _ = E2e_assert.is_visible env ".cp__right-sidebar .sidebar-item" in
    let* () = E2e_assert.have_count env ".cp__right-sidebar-settings button" 2 in
    let* (bgs : string) = right_sidebar_backgrounds env in
    (match String.split_on_char '|' bgs with
     | [ topbar_bg; inner_bg; theme; color ] ->
         Fest.equal theme "dark" Fest.expect;
         Fest.equal color "none" Fest.expect;
         Fest.equal inner_bg topbar_bg Fest.expect
     | _ -> failwith ("unexpected backgrounds string: " ^ bgs));
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "right-sidebar-uses-only-content-scrollbar" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Pw.click env ".toggle-right-sidebar" in
    let* _ =
      E2e_assert.is_visible env ".cp__right-sidebar.open .sidebar-item-list"
    in
    let* (outer_overflow : string) =
      Pw.eval_js env
        "getComputedStyle(document.querySelector('.cp__right-sidebar-scrollable')).overflowY"
    in
    let* (content_overflow : string) =
      Pw.eval_js env
        "getComputedStyle(document.querySelector('.sidebar-item-list')).overflowY"
    in
    Fest.equal outer_overflow "visible" Fest.expect;
    Fest.equal content_overflow "auto" Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "same-block-updates-in-main-and-right-sidebar" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page_name = Ls_page.get_page_name env in
    let initial_title = "sidebar live block before" in
    let updated_title = "sidebar live block after" in
    let property_name = "sidebar-live-property" in
    let initial_property_value = "sidebar property before" in
    let updated_property_value = "sidebar property after" in
    let* block =
      Api.ls_api_call env "editor.appendBlockInPage"
        [| Api.str initial_title
         ; Api.obj
             [ ( "properties"
               , Api.obj
                   [ property_name, Api.str initial_property_value ] ) ]
        |]
    in
    let block_uuid = Option.get (Api.get_uuid block ()) in
    let main_block =
      Printf.sprintf "#left-container #ls-block-%s" block_uuid
    in
    let sidebar_block =
      Printf.sprintf ".cp__right-sidebar #ls-block-%s" block_uuid
    in
    let* () =
      Pw.wait_for env
        (Printf.sprintf "%s .block-title-wrap:text('%s')" main_block
           initial_title)
    in
    let* _ =
      Api.ls_api_call env "editor.openInRightSidebar"
        [| Api.str block_uuid |]
    in
    let* () = Pw.wait_for env sidebar_block in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:page_name
           ".cp__right-sidebar .sidebar-item-header .breadcrumb")
    in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf "#ls-block-%s" block_uuid)
        2
    in
    let* _ =
      Api.ls_api_call env "editor.updateBlock"
        [| Api.str block_uuid; Api.str updated_title |]
    in
    let* _ =
      Api.ls_api_call env "editor.upsertBlockProperty"
        [| Api.str block_uuid
         ; Api.str property_name
         ; Api.str updated_property_value |]
    in
    let rec go = function
      | [] -> Js.Promise.resolve ()
      | block_selector :: rest ->
          let* () =
            Pw.wait_for env
              (Printf.sprintf "%s .block-title-wrap:text('%s')"
                 block_selector updated_title)
          in
          let* () =
            Pw.wait_for env
              (Printf.sprintf "%s .property-k:has-text('%s')" block_selector
                 property_name)
          in
          let* () =
            Pw.wait_for env
              (Printf.sprintf "%s .property-value :text('%s')"
                 block_selector updated_property_value)
          in
          go rest
    in
    let* () = go [ main_block; sidebar_block ] in
    let* () =
      Pw.wait_for_hidden env
        (Printf.sprintf "#ls-block-%s .block-title-wrap:text('%s')"
           block_uuid initial_title)
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "contents-open-as-page-navigates-to-contents" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* source_page = Ls_page.get_page_name env in
    let* () = Pw.click env ".toggle-right-sidebar" in
    let* _ =
      E2e_assert.is_visible env
        ".cp__right-sidebar.open .sidebar-item.item-type-contents"
    in
    let* () =
      Pw.click env
        ".cp__right-sidebar .item-type-contents \
         .sidebar-item-more"
    in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"Open as page"
           "[role='menuitem']")
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:"Open as page"
           "[role='menuitem']")
    in
    let* () =
      Pw.wait_for env
        "div[data-testid='page title'] .block-title-wrap:text('Contents')"
    in
    let* name = Ls_page.get_page_name env in
    Fest.equal name "Contents" Fest.expect;
    Fest.equal (name <> source_page) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "journal-and-sidebar-share-live-outline-edits" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = Pw.eval_js env "location.hash = '#/journals'" in
    let title = Playwright.locator_first (Pw.q env "#journals .ls-page-title .ls-block") in
    let* uuid = Pw.attr_l title "data-blockid" in
    let* _ = Api.ls_api_call env "editor.insertBlock"
      [| Api.str (Option.get uuid); Api.str "Journal root";
         Api.obj ["sibling", Api.bool false] |] in
    let main = "#left-container" and side = ".cp__right-sidebar.open" in
    let row panel text =
      Printf.sprintf "%s .block-title-wrap:text-is('%s')" panel text in
    let* () = Pw.wait_for env (row main "Journal root") in
    let route = Pw.url env in
    let heading = Pw.sub title ".block-title-wrap" in
    let keyboard = Playwright.page_keyboard (Pw.page env) in
    let cursor () = Pw.eval_on_element env "#journals .ls-page-title .block-title-wrap"
        "el => getComputedStyle(el).cursor" in
    let* before = cursor () in
    let* () = Playwright.keyboard_down keyboard "Shift" in
    let* held = cursor () in
    let* () = Playwright.keyboard_up keyboard "Shift" in
    let* after = cursor () in
    Fest.equal held "e-resize" Fest.expect;
    Fest.equal after before Fest.expect;
    let* () = Pw.click_l ~modifiers:[| "Shift" |] heading in
    let* _ = E2e_assert.is_visible env (row side "Journal root") in
    Fest.equal (Pw.url env) route Fest.expect;
    let* () = Pw.click env (row main "Journal root") in
    let* () = Pw.press env "End" in
    let* () = Keyboard.type_in_editor env " edited" in
    (* Check before a worker refresh could mask a stale mounted copy. *)
    let live_title panel text =
      E2e_assert.have_count ~timeout:250. env (row panel text) 1 in
    let* () = live_title side "Journal root edited" in
    let* () = Keyboard.enter env in
    let* () = Keyboard.type_in_editor env "Journal sibling" in
    let* () = live_title side "Journal sibling" in
    let* () = Keyboard.tab env in
    let* _ = E2e_assert.is_visible env
      (row (side ^ " .block-children") "Journal sibling") in
    let* () = Keyboard.esc env in
    let* () = Pw.click env (row side "Journal sibling") in
    let* () = Pw.press env "End" in
    let* () = Keyboard.type_in_editor env " updated" in
    let* () = live_title main "Journal sibling updated" in
    let* () = E2e_assert.have_count env "[data-testid='block editor']" 1 in
    let* () = Keyboard.esc env in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "linked-reference-edits-reach-page-and-sidebar" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* source_page = Api.ls_api_call env "editor.getCurrentPage" [||] in
    let target = "shared-references-" ^ Util.random_uuid () in
    let* target_page = Api.ls_api_call env "editor.createPage"
      [| Api.str target; Api.obj []; Api.obj ["redirect", Api.bool false] |] in
    let* parent = Api.ls_api_call env "editor.appendBlockInPage"
      [| Api.str ("[[" ^ target ^ "]]") |] in
    let* _ = Api.ls_api_call env "editor.insertBlock"
      [| Api.get_raw parent "uuid"; Api.str "Shared child";
         Api.obj ["sibling", Api.bool false] |] in
    let open_page page = Api.ls_api_call env "editor.openInRightSidebar"
      [| Api.get_raw page "uuid" |] in
    let* _ = open_page source_page in
    let* _ = open_page target_page in
    let title text = Printf.sprintf ".block-title-wrap:text-is('%s')" text in
    let* () = E2e_assert.have_count env (title "Shared child") 3 in
    let view = ".cp__right-sidebar [data-cid^='views-list-'] " in
    let* () = Pw.click env (view ^ title "Shared child") in
    let* () = Pw.press env "End" in
    let* () = Keyboard.type_in_editor env " edited" in
    let* () = E2e_assert.have_count ~timeout:250. env (title "Shared child edited") 2 in
    let* () = Keyboard.enter env in
    let* () = Keyboard.type_in_editor env "Shared sibling" in
    let* () = E2e_assert.have_count env (title "Shared sibling") 2 in
    let* () = E2e_assert.have_count env (view ^ "[data-testid='block editor']:focus") 1 in
    let* () = Keyboard.esc env in
    let* () = E2e_assert.have_count env (title "Shared sibling") 3 in
    Fixtures.validate_graph env)

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]

let () =
  Fest.Promise.test "sidebar-block-reference-count-and-disclosure" (fun () ->
    Fixtures.with_page_open (fun env ->
      let resize width = set_viewport_size (Pw.page env) [%mel.obj {width; height = 780}] in
      let* () = resize 1100 in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_blocks env ["Parent"; "Reference target"] in
      let* () = Block.indent env in
      let* target = Util.editing_uuid env in
      let* () = Block.copy env in
      let* () = Block.new_block env "" in
      let* () = Block.paste env in
      let* () = Util.exit_edit env in
      let* page = Api.ls_api_call env "editor.getCurrentPage" [||] in
      let* _ = Api.ls_api_call env "editor.openInRightSidebar" [| Api.get_raw page "uuid" |] in
      let row = " #ls-block-" ^ Option.get target ^ " " in
      let main = "#left-container" ^ row and side = ".cp__right-sidebar.open" ^ row in
      let count = ".block-refs-count" in
      let* () = Pw.wait_for env (main ^ count ^ " :text-is('1')") in
      let* () = Pw.wait_for env (side ^ count ^ " :text-is('1')") in
      let check_center scope =
        let* centered = Pw.eval_on_element env (scope ^ count)
          {|button => {
            const row = button.closest('.block-row').getBoundingClientRect();
            const rect = button.getBoundingClientRect();
            return Math.abs(rect.top + rect.height / 2 - row.top - row.height / 2) < 1;
          }|} in
        Fest.equal centered true Fest.expect;
        Js.Promise.resolve () in
      let* () = check_center main in
      let* () = check_center side in
      let* () = Pw.click env (side ^ count) in
      let control = ".ls-foldable-title-control" in
      let* () = Pw.wait_for env (side ^ control) in
      let* () = E2e_assert.have_count env (main ^ control) 0 in
      let* () = E2e_assert.have_count env (side ^ ".view-actions, " ^ side ^ ".ls-add-view") 0 in
      let* title_visible = Pw.eval_on_element env (side ^ ".ls-view-tab")
        {|tab => {
          const viewport = tab.closest('.ls-view-head-left').getBoundingClientRect();
          const title = tab.getBoundingClientRect();
          return title.left >= viewport.left && title.right <= viewport.right;
        }|} in
      Fest.equal title_visible true Fest.expect;
      let* inset = Pw.eval_on_element env (side ^ control)
        {|button => {
          let panel = button.parentElement;
          while (panel && !parseFloat(getComputedStyle(panel).borderLeftWidth))
            panel = panel.parentElement;
          return button.getBoundingClientRect().left > panel.getBoundingClientRect().left
            + parseFloat(getComputedStyle(panel).borderLeftWidth);
        }|} in
      Fest.equal inset true Fest.expect;
      let* () = resize 1920 in
      let* () = Pw.hover_l (Pw.q env (side ^ ".ls-view-head")) in
      let* () = Pw.wait_for env (side ^ ".ls-add-view") in
      let* () = Pw.click env (side ^ ".view-actions button[aria-label='Search']") in
      let* () = Pw.fill env (side ^ ".view-action-search input") "absent-term" in
      let* () = resize 1100 in
      let* () = Pw.wait_for_hidden env (side ^ ".view-actions") in
      let* () = Pw.wait_for env (side ^ ":text('No results for')") in
      let* () = Pw.click env (side ^ ".ls-view-head button[aria-label='Clear search']") in
      let* () = Pw.wait_for_hidden env (side ^ ":text('No results for')") in
      let* () = Pw.click env (side ^ count) in
      let* () = Pw.wait_for_hidden env (side ^ control) in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "dedicated-block-references-keep-nested-disclosures" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = Util.exit_edit env in
      let* _ = Pw.eval_js env
        {|(async () => {
          const api = logseq.api;
          const root = await api.append_block_in_page("Reference target");
          const child = await api.insert_block(root.uuid, "Nested target", {sibling: false});
          await api.append_block_in_page("Parent mention [[" + root.uuid + "]]");
          await api.append_block_in_page("Child mention [[" + child.uuid + "]]");
        })()|} in
      let* () = Pw.click_l ~modifiers:[|"Shift"|]
        (Pw.q env "#left-container .block-row:has-text('Reference target') .block-refs-count") in
      let panel = ".sidebar-item.item-type-block-ref " in
      let nested = panel ^ ".block-children .block-refs-count" in
      let* () = Pw.wait_for env (panel ^ ".references :text('Parent mention')") in
      let* () = Pw.wait_for env nested in
      let* () = E2e_assert.have_count env (panel ^ ".ls-page-blocks .block-refs-count") 1 in
      let* () = Pw.click env nested in
      let* () = Pw.wait_for env (panel ^ ".block-children :text('Child mention')") in
      let* () = E2e_assert.have_count env (panel ^ ":text('Parent mention')") 1 in
      let* () = Pw.click env nested in
      let* () = Pw.wait_for_hidden env (panel ^ ".block-children :text('Child mention')") in
      let* () = E2e_assert.have_count env (panel ^ ".ls-view-tab") 1 in
      Fixtures.validate_graph env))
