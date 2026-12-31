(** Port of reference_basic_test.clj — block references. *)

open Fest.Promise

let b1 = Const.name "b1"
let b2 = Const.name "b2"
let b3 = Const.name "b3"
let ref_to source target = source ^ "[[" ^ target ^ "]]"

let env = Fixtures.shared_open_page ()

let () =
  Fest.Promise.test "self-reference" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_block env b2 in
    let* () = Block.copy env in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* _ = E2e_assert.selected_block_text env b2 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "self-tag-block-reference" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_block env b2 in
    let* () = Util.set_tag env "task" in
    let* () = Block.copy env in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* _ = E2e_assert.selected_block_text env b2 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "mutual-reference" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_blocks env [ b1; b2 ] in
    let* () = Util.set_tag env "task" in
    let* () = Block.copy env in
    let* () = Keyboard.arrow_up env in
    let* () = Block.wait_editor_text env b1 in
    let* () = Block.paste env in
    let* () = Block.copy env in
    let* () = Keyboard.arrow_down env in
    let* () = Block.wait_editor_text env b2 in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* () =
      Block.assert_blocks_visible env [ ref_to b1 b2; ref_to b2 b1 ]
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "parent-reference" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_blocks env [ b1; b2 ] in
    let* () = Util.set_tag env "task" in
    let* () = Block.indent env in
    let* () = Block.copy env in
    let* () = Keyboard.arrow_up env in
    let* () = Block.wait_editor_text env b1 in
    let* () = Block.paste env in
    let* () = Block.copy env in
    let* () = Keyboard.arrow_down env in
    let* () = Block.wait_editor_text env b2 in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* () =
      Block.assert_blocks_visible env [ ref_to b1 b2; ref_to b2 b1 ]
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "cycle-reference" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_blocks env [ b1; b2; b3 ] in
    let* () = Util.set_tag env "task" in
    let* () = Block.jump_to_block env b1 in
    let* () = E2e_assert.editor_mode env in
    let* () = Block.copy env in
    let* () = Keyboard.arrow_down env in
    let* () = Block.wait_editor_text env b2 in
    let* () = Block.paste env in
    let* () = Block.copy env in
    let* () = Keyboard.arrow_down env in
    let* () = Block.wait_editor_text env b3 in
    let* () = Block.paste env in
    let* () = Block.copy env in
    let* () = Block.jump_to_block env b1 in
    let* () = E2e_assert.editor_mode env in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* () =
      Block.assert_blocks_visible env
        [ ref_to b1 (ref_to b3 b2); ref_to b2 (ref_to b1 b3); ref_to b3 (ref_to b2 b1) ]
    in
    Fixtures.validate_graph env)

let inner_text env sel =
  Pw.eval_js env
    (Printf.sprintf
       "(() => { const el = document.querySelector('%s'); return el ? \
        el.innerText : ''; })()"
       sel)

let no_raw_uuid text =
  let re =
    Js.Re.fromString "\\(\\(|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-"
  in
  not (Js.Re.test ~str:text re)

let () =
  Fest.Promise.test "search-displays-referenced-block-title" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let target = Const.name "ref target" in
    let* () = Block.new_block env target in
    let* () = Block.copy env in
    let* () = Block.new_block env "" in
    let* () = Block.paste env in
    let* () = Util.exit_edit env in
    let* () = Block.assert_blocks_visible env [ ref_to "" target ] in
    (* cmdk search *)
    let* () = Util.search env target in
    let* _ =
      E2e_assert.is_visible env (Printf.sprintf ".cp__cmdk .cp__cmdk-item-main-text:has-text('[[%s]]')" target)
    in
    let* cmdk_text = inner_text env ".cp__cmdk" in
    Fest.equal (no_raw_uuid cmdk_text) true Fest.expect;
    (* first esc clears the query, second closes the modal *)
    let* () = Keyboard.esc env in
    let* () = Keyboard.esc env in
    let* () = Pw.wait_for_hidden env ".cp__cmdk" in
    (* [[ node autocomplete *)
    let* () = Block.new_block env "" in
    let* () = Util.press_seq env "[[" in
    let* () = Util.wait_timeout env 300. in
    let* () = Util.press_seq env "ref" in
    let* _ =
      E2e_assert.is_visible env (Printf.sprintf "#ui__ac-inner .ls-ac-node-row:has-text('[[%s]]')" target)
    in
    let* ac_text = inner_text env "#ui__ac-inner" in
    Fest.equal (no_raw_uuid ac_text) true Fest.expect;
    Fixtures.validate_graph env)

(* clj-e2e math-as-block-link-label — display and inline math in page/
   block-ref alias labels typeset inside the link and the link still
   resolves to the target; plain labels stay plain text. *)
let () =
  Fest.Promise.test "math-as-block-link-label" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.new_block env (Const.text "Example target") in
    let* target_uuid = Util.editing_uuid env in
    let target_uuid = Option.get target_uuid in
    let* () = Util.exit_edit env in
    let* page_name = Ls_page.get_page_name env in
    let insert content =
      Api.ls_api_call env "editor.insertBlock"
        [| Api.str page_name; Api.str content |]
    in
    let* _ = insert ("[$$a^2 + b^2 = c^2$$]([[" ^ target_uuid ^ "]])") in
    let* _ = insert "$$a^2 + b^2 = c^2$$" in
    let* _ = insert ("[plain label]([[" ^ target_uuid ^ "]])") in
    let* _ = insert ("[$x^2$]([[" ^ target_uuid ^ "]])") in
    let target = Printf.sprintf "#left-container a.page-ref[data-uuid='%s']" target_uuid in
    let* () = E2e_assert.have_count env target 3 in
    let* () = E2e_assert.have_count env (target ^ ":has(.katex)") 2 in
    let* () = Pw.wait_for env "#left-container .math-block .katex" in
    let* () = Pw.wait_for env (target ^ ":has-text('plain label')") in
    let* inline_label = Pw.eval_js env
        "getComputedStyle(document.querySelector('#left-container a.page-ref .katex-display')).display" in
    Fest.equal inline_label "inline-block" Fest.expect;
    let* snapshot = inner_text env "#left-container" in
    Fest.equal (no_raw_uuid snapshot) true Fest.expect;
    Fest.equal (Util.contains_sub snapshot "Displayed") false Fest.expect;
    Fest.equal (Util.contains_sub snapshot "Inline") false Fest.expect;
    Fixtures.validate_graph env)
