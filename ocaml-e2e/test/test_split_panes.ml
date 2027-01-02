(** Documents shown side by side. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let () =
  Fest.Promise.test "same-block-updates-in-both-panes" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let initial_title = Const.text "live block before" in
    let updated_title = Const.text "live block after" in
    let property_name = Const.name "live-property" in
    let initial_property_value = Const.text "property before" in
    let updated_property_value = Const.text "property after" in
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
    let* page = Api.ls_api_call env "editor.getCurrentPage" [||] in
    let* panes = Panes.open_beside env (Option.get (Api.get_uuid page ())) in
    let block = "#ls-block-" ^ block_uuid in
    let main_block = panes.main ^ block and side_block = panes.side ^ block in
    let* () =
      Pw.wait_for env
        (Printf.sprintf "%s .block-title-wrap:text('%s')" main_block initial_title)
    in
    let* () = Pw.wait_for env side_block in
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
    let* () = go [ main_block; side_block ] in
    let* () =
      Pw.wait_for_hidden env
        (Printf.sprintf "#ls-block-%s .block-title-wrap:text('%s')"
           block_uuid initial_title)
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "journal-and-pane-share-live-outline-edits" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = Pw.eval_js env "location.hash = '#/journals'" in
    let title = Playwright.locator_first (Pw.q env "#journals .ls-page-title .ls-block") in
    let* uuid = Pw.attr_l title "data-blockid" in
    let* _ = Api.ls_api_call env "editor.insertBlock"
      [| Api.str (Option.get uuid); Api.str "Journal root";
         Api.obj ["sibling", Api.bool false] |] in
    let row panel text =
      Printf.sprintf "%s .block-title-wrap:text-is('%s')" panel text in
    let* () = Pw.wait_for env (row "#journals" "Journal root") in
    let* { Panes.main; side } = Panes.open_beside env (Option.get uuid) in
    let* _ = E2e_assert.is_visible env (row side "Journal root") in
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
  Fest.Promise.test "linked-reference-edits-reach-the-page-in-another-pane" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let target = Const.name ("shared-references-" ^ Util.random_uuid ()) in
    let* target_page = Api.ls_api_call env "editor.createPage"
      [| Api.str target; Api.obj []; Api.obj ["redirect", Api.bool false] |] in
    let* parent = Api.ls_api_call env "editor.appendBlockInPage"
      [| Api.str ("[[" ^ target ^ "]]") |] in
    let* _ = Api.ls_api_call env "editor.insertBlock"
      [| Api.get_raw parent "uuid"; Api.str "Shared child";
         Api.obj ["sibling", Api.bool false] |] in
    let* panes = Panes.open_beside env (Option.get (Api.get_uuid target_page ())) in
    let title text = Printf.sprintf ".block-title-wrap:text-is('%s')" text in
    let* () = E2e_assert.have_count env (title "Shared child") 2 in
    let view = panes.side ^ "[data-cid^='views-list-'] " in
    let* () = Pw.click env (view ^ title "Shared child") in
    let* () = Pw.press env "End" in
    let* () = Keyboard.type_in_editor env " edited" in
    let* () = E2e_assert.have_count ~timeout:250. env (title "Shared child edited") 1 in
    let* () = Keyboard.enter env in
    let* () = Keyboard.type_in_editor env "Shared sibling" in
    let* () = E2e_assert.have_count env (title "Shared sibling") 1 in
    let* () = E2e_assert.have_count env (view ^ "[data-testid='block editor']:focus") 1 in
    let* () = Keyboard.esc env in
    let* () = E2e_assert.have_count env (title "Shared sibling") 2 in
    Fixtures.validate_graph env)

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]

let () =
  Fest.Promise.test "pane-block-reference-count-and-disclosure" (fun () ->
    Fixtures.with_page_open (fun env ->
      let resize width = set_viewport_size (Pw.page env) [%mel.obj {width; height = 780}] in
      let* () = resize 800 in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_blocks env ["Parent"; "Reference target"] in
      let* () = Block.indent env in
      let* target = Util.editing_uuid env in
      let* () = Block.copy env in
      let* () = Block.new_block env "" in
      let* () = Block.paste env in
      let* () = Util.exit_edit env in
      let* page = Api.ls_api_call env "editor.getCurrentPage" [||] in
      let* panes = Panes.open_beside env (Option.get (Api.get_uuid page ())) in
      let row = "#ls-block-" ^ Option.get target ^ " " in
      let main = panes.main ^ row and side = panes.side ^ row in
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
      let* () = resize 800 in
      let* () = Pw.wait_for_hidden env (side ^ ".view-actions") in
      let* () = Pw.wait_for env (side ^ ":text('No results for')") in
      let* () = Pw.click env (side ^ ".ls-view-head button[aria-label='Clear search']") in
      let* () = Pw.wait_for_hidden env (side ^ ":text('No results for')") in
      let* () = Pw.click env (side ^ count) in
      let* () = Pw.wait_for_hidden env (side ^ control) in
      Fixtures.validate_graph env))
