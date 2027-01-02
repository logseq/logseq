(** Port of undo_redo_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let block_json ?(children = [||]) content =
  Js.Json.object_
    (Js.Dict.fromList
       [ "content", Js.Json.string content
       ; "children", Js.Json.array children ])

let titles_of tree =
  Array.to_list
    (Array.map
       (fun b -> Option.value ~default:"" (Api.get_string b "content"))
       tree)

let non_blank blocks =
  List.filter (fun b -> String.trim b <> "") blocks

let () =
  Fest.Promise.test "undo-redo-paste" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let first = Const.text "b1" in
    let second = Const.text "b2" in
    let* () = Block.new_blocks env [ first; second ] in
    let* () = Block.select_blocks env 2 in
    let* () = Block.copy env in
    let* () = Keyboard.esc env in
    let* () = Block.new_block env "" in
    (* let the empty block's tx commit before pasting into it — under load
       the paste op can otherwise record an inverse against a pending
       block and its undo replays to ["b1" "b2"] instead of
       ["b1" "b2" ""]. *)
    let* _ = Util.wait_edit_content env "" in
    let* () = Util.wait_timeout env 300. in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* contents =
      Util.wait_page_blocks_contents env [ first; second; first; second ]
    in
    Fest.deep_equal (Array.to_list contents) [ first; second; first; second ] Fest.expect;
    (* the paste op's undo entry is generated worker-side when its tx
       commits; settle so Ctrl+z pops the paste op, not an older entry. *)
    let* () = Util.wait_timeout env 400. in
    let* () = Block.undo env in
    let* () = Util.exit_edit env in
    let* contents =
      Util.wait_page_blocks_contents env [ first; second; "" ]
    in
    Fest.deep_equal (Array.to_list contents) [ first; second; "" ] Fest.expect;
    let* () = Block.redo env in
    let* () = Util.exit_edit env in
    let* contents =
      Util.wait_page_blocks_contents env [ first; second; first; second ]
    in
    Fest.deep_equal (Array.to_list contents) [ first; second; first; second ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "undo-latest-saved-block-content-once" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_blocks env [ Const.text "b1" ] in
    let* () = Util.wait_timeout env 2000. in
    let* () = Util.move_cursor_to_end env in
    let* () = Util.press_seq env ~delay:20. " new text" in
    let* () = Util.wait_timeout env 1000. in
    let* () = Block.undo env in
    let* () = Util.exit_edit env in
    let* contents = Util.settled_page_blocks_contents env in
    Fest.deep_equal (Array.to_list contents) [ Const.text "b1" ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "cut-and-paste-preserves-multiple-block-trees" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page_name = Ls_page.get_page_name env in
    let* page_block =
      Api.ls_api_call env "editor.getBlock" [| Js.Json.string page_name |]
    in
    let page_uuid =
      match Api.get_string page_block "uuid" with
      | Some u -> u
      | None -> failwith "no page uuid"
    in
    let rec wait_first_block remaining =
      let* tree =
        Api.ls_api_call env "editor.getPageBlocksTree"
          [| Js.Json.string page_name |]
      in
      (* the api returns undefined until the page's initial block lands *)
      if Js.Array.isArray tree && Array.length (tree : 'a array) > 0 then
        Js.Promise.resolve (tree : 'a array)
      else if remaining <= 0 then failwith "no initial block in page tree"
      else
        let* () = Util.wait_timeout env 100. in
        wait_first_block (remaining - 1)
    in
    let* tree0 = wait_first_block 50 in
    let target_uuid =
      match Api.get_string tree0.(0) "uuid" with
      | Some u -> u
      | None -> failwith "no target block uuid"
    in
    let* () = Util.exit_edit env in
    let* _ =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Js.Json.string page_uuid
         ; Js.Json.array
             [| block_json "parent a"
                  ~children:
                    [| block_json "child a1"; block_json "child a2" |]
              ; block_json "parent b"
                  ~children:
                    [| block_json "child b1"; block_json "child b2" |] |] |]
    in
    let* () = Pw.click_l (Util.get_by_text env "child b2" true) in
    let* () = Block.select_blocks env 6 in
    let* () = Keyboard.press env ~delay:100. "ControlOrMeta+x" in
    let rec wait_cut remaining =
      let* blocks : 'a array =
        Api.ls_api_call env "editor.getPageBlocksTree"
          [| Js.Json.string page_name |]
      in
      let non_blank_present =
        Array.exists
          (fun b ->
            match Api.get_string b "content" with
            | Some c -> String.trim c <> ""
            | None -> false)
          blocks
      in
      if not non_blank_present then Js.Promise.resolve ()
      else if remaining <= 0 then
        failwith "Cut did not remove the selected block trees"
      else
        let* () = Util.wait_timeout env 100. in
        wait_cut (remaining - 1)
    in
    let* () = wait_cut 50 in
    let* () =
      Pw.click env (Printf.sprintf "#ls-block-%s .block-content" target_uuid)
    in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let rec wait_tree remaining =
      let* blocks : 'a array =
        Api.ls_api_call env "editor.getPageBlocksTree"
          [| Js.Json.string page_name |]
      in
      let blocks =
        Array.to_list
          (Array.of_list
             (List.filter
                (fun b ->
                  match Api.get_string b "content" with
                  | Some c -> String.trim c <> ""
                  | None -> false)
                (Array.to_list blocks)))
      in
      if List.length blocks = 2 || remaining <= 0 then
        Js.Promise.resolve (Array.of_list blocks)
      else
        let* () = Util.wait_timeout env 100. in
        wait_tree (remaining - 1)
    in
    let* tree = wait_tree 50 in
    let children b =
      match Api.get_list b "children" with
      | Some kids -> titles_of kids
      | None -> []
    in
    Fest.deep_equal (titles_of tree) [ "parent a"; "parent b" ] Fest.expect;
    Fest.deep_equal (children tree.(0)) [ "child a1"; "child a2" ] Fest.expect;
    Fest.deep_equal (children tree.(1)) [ "child b1"; "child b2" ] Fest.expect;
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible_l (Util.get_by_text env "parent a" true) in
    let* _ = E2e_assert.is_visible_l (Util.get_by_text env "parent b" true) in
    Fixtures.validate_graph env)

let copy_selection env expected =
  let* () = Block.copy env in
  let rec wait remaining =
    let* clip = Util.clipboard_text env in
    if Util.contains_sub clip expected then Js.Promise.resolve ()
    else if remaining = 0 then failwith "Selection copy did not update the clipboard"
    else
      let* () = Util.wait_timeout env 100. in
      wait (remaining - 1)
  in
  wait 30

let () =
  Fest.Promise.test "selection-mode-paste-preserves-copied-block-trees" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page_name = Ls_page.get_page_name env in
    let* page_block =
      Api.ls_api_call env "editor.getBlock" [| Js.Json.string page_name |]
    in
    let page_uuid =
      match Api.get_string page_block "uuid" with
      | Some u -> u
      | None -> failwith "no page uuid"
    in
    let parent_title = "copy parent [[SelectionPasteTarget]]" in
    let* _ =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Js.Json.string page_uuid
         ; Js.Json.array
             [| block_json parent_title ~children:[| block_json "copy child" |]
              ; block_json "copy sibling" |] |]
    in
    let* () = Pw.click_l (Util.get_by_text env "copy sibling" true) in
    let* () = Block.select_blocks env 3 in
    let* () = copy_selection env "copy parent" in
    (* Unlike Block.paste, this chord is delivered at document level while
       block-selection mode is still active. *)
    let* () = Keyboard.press env ~delay:100. "ControlOrMeta+v" in
    let rec wait_tree remaining =
      let* blocks : 'a array =
        Api.ls_api_call env "editor.getPageBlocksTree"
          [| Js.Json.string page_name |]
      in
      let blocks =
        Array.of_list
          (List.filter
             (fun b ->
               match Api.get_string b "content" with
               | Some c -> String.trim c <> ""
               | None -> false)
             (Array.to_list blocks))
      in
      if Array.length blocks = 4 || remaining <= 0 then Js.Promise.resolve blocks
      else
        let* () = Util.wait_timeout env 100. in
        wait_tree (remaining - 1)
    in
    let* tree = wait_tree 60 in
    let children b =
      match Api.get_list b "children" with
      | Some kids -> titles_of kids
      | None -> []
    in
    Fest.deep_equal (titles_of tree)
      [ parent_title; "copy sibling"; parent_title; "copy sibling" ]
      Fest.expect;
    Fest.deep_equal (children tree.(0)) [ "copy child" ] Fest.expect;
    Fest.deep_equal (children tree.(2)) [ "copy child" ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "selection-mode-paste-into-empty-journal-footer" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* source_page =
      Api.ls_api_call env "editor.createJournalPage"
        [| Api.str "2026-03-02T12:00:00" |]
    in
    let* target_page =
      Api.ls_api_call env "editor.createJournalPage"
        [| Api.str "2026-03-01T12:00:00" |]
    in
    let source_uuid = Option.get (Api.get_string source_page "uuid") in
    let target_uuid = Option.get (Api.get_string target_page "uuid") in
    let target_title = Option.get (Api.get_string target_page "title") in
    let parent_title = Const.text "journal footer copy parent" in
    let* _ =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Js.Json.string source_uuid
         ; Js.Json.array
             [| block_json parent_title ~children:[| block_json "journal footer copy child" |]
              ; block_json "journal footer copy sibling" |] |]
    in
    let* _ = Pw.eval_js env "location.hash = '#/journals'" in
    let* () = Pw.wait_for env "#journals" in
    let* () = Pw.click_l (Util.get_by_text env "journal footer copy sibling" true) in
    let* () = Block.select_blocks env 3 in
    let* () = copy_selection env parent_title in
    let* () = Keyboard.press env ~delay:100. "ArrowDown" in
    let footer_selected =
      Printf.sprintf ".block-add-button.selected[data-parentblockid='%s']" target_uuid
    in
    let* () = Pw.wait_for env footer_selected in
    (* Keep the chord at document level: the footer is a logical selection,
       not an editing surface. *)
    let* () = Keyboard.press env ~delay:100. "ControlOrMeta+v" in
    let rec wait_tree remaining =
      let* blocks : 'a array =
        Api.ls_api_call env "editor.getPageBlocksTree"
          [| Js.Json.string target_title |]
      in
      if Array.length blocks = 2 || remaining <= 0 then Js.Promise.resolve blocks
      else
        let* () = Util.wait_timeout env 100. in
        wait_tree (remaining - 1)
    in
    let* tree = wait_tree 60 in
    let children b =
      match Api.get_list b "children" with
      | Some kids -> titles_of kids
      | None -> []
    in
    Fest.deep_equal (titles_of tree)
      [ parent_title; "journal footer copy sibling" ]
      Fest.expect;
    Fest.deep_equal (children tree.(0)) [ "journal footer copy child" ] Fest.expect;
    Fixtures.validate_graph env)

let journal_paste_navigation kind source_date target_date =
  let name = match kind with
    | `Text -> "text" | `Embed -> "embed" | `Markdown -> "markdown" | `Copy -> "copy" in
  Fest.Promise.test ("selection-mode-paste-journal-" ^ name) (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let journal date =
      Api.ls_api_call env "editor.createJournalPage" [| Api.str (date ^ "T12:00:00") |]
    in
    let* source = journal source_date in
    let* target = journal target_date in
    let uuid page = Option.get (Api.get_string page "uuid") in
    let tree page =
      Api.ls_api_call env "editor.getPageBlocksTree"
        [| Api.str (Option.get (Api.get_string page "title")) |]
    in
    let previous = "before journal " ^ name in
    let linked = "link source " ^ name in
    let* _ =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Api.str (uuid source)
         ; Js.Json.array [| block_json linked; block_json previous |] |]
    in
    let* _ = Pw.eval_js env "location.hash = '#/journals'" in
    let click title = Pw.click_l (Util.get_by_text env title true) in
    let press key = Keyboard.press env ~delay:100. key in
    let* () =
      if kind = `Text then Util.clipboard_write env "Meeting notes"
      else (
        let* () = click linked in
        press "ControlOrMeta+Shift+e")
    in
    let* () = click previous in
    let* () = Block.select_blocks env 1 in
    let* () = press "ArrowDown" in
    let* () = Pw.wait_for env
        (Printf.sprintf ".block-add-button.selected[data-parentblockid='%s']" (uuid target)) in
    let* () = press "ControlOrMeta+v" in
    let* () = Pw.wait_for env
        (if kind = `Text then ".ls-block.selected:has-text('Meeting notes')"
         else ".ls-block.embed-block.selected") in
    let* () = press "ArrowUp" in
    let* _ = E2e_assert.selected_block_text env previous in
    let next = "next note after " ^ name in
    let* () = match kind with
      | `Copy -> copy_selection env previous
      | `Text -> Util.clipboard_write env next
      | `Embed -> Util.clipboard_write env ("Budget\n" ^ next)
      | `Markdown -> Util.clipboard_write env ("- Budget\n- " ^ next)
    in
    let* () = press "ArrowDown" in
    let* () = press "ControlOrMeta+v" in
    let expected = match kind with
      | `Copy -> [""; previous]
      | `Text -> ["Meeting notes"; next]
      | `Embed | `Markdown -> [""; "Budget"; next]
    in
    let rec wait_tree remaining =
      let* blocks = tree target in
      if Array.length blocks = List.length expected || remaining = 0 then Js.Promise.resolve blocks
      else
        let* () = Util.wait_timeout env 100. in
        wait_tree (remaining - 1)
    in
    let* pasted = wait_tree 30 in
    let* original = tree source in
    Fest.deep_equal (titles_of original) [linked; previous] Fest.expect;
    Fest.deep_equal (Option.value ~default:[||] (Api.get_list original.(0) "children")) [||] Fest.expect;
    Fest.deep_equal (titles_of pasted) expected Fest.expect;
    let* _ = match kind with
      | `Copy -> Util.wait_edit_content env previous
      | `Markdown -> Util.wait_edit_content env next
      | `Text | `Embed -> Js.Promise.resolve true
    in
    Fixtures.validate_graph env)

let () =
  journal_paste_navigation `Text "2026-04-02" "2026-04-01";
  journal_paste_navigation `Embed "2026-05-02" "2026-05-01";
  journal_paste_navigation `Markdown "2026-06-02" "2026-06-01";
  journal_paste_navigation `Copy "2026-07-02" "2026-07-01"
