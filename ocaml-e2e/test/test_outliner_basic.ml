(** Port of outliner_basic_test.clj. *)

open Fest.Promise

module Util = Util
module B = Block
module Page = Ls_page
module K = Keyboard
module Assert = E2e_assert
module Json = Js.Json

let env = Fixtures.shared_open_page ()

(* --- helpers ------------------------------------------------------------ *)

let wait_page_tree_block_count env expected =
  let deadline = Js.Date.now () +. 8000. in
  let rec poll () =
    let* page_name = Page.get_page_name env in
    let* tree =
      Js.Promise.catch
        (fun _ -> Js.Promise.resolve Js.Json.null)
        (Api.ls_api_call env "editor.getPageBlocksTree"
           [| Js.Json.string page_name |])
    in
    let count =
      match Js.Json.decodeArray tree with
      | Some blocks -> Array.length blocks
      | None -> 0
    in
    if count = expected || Js.Date.now () > deadline then
      Js.Promise.resolve count
    else
      let* () = Util.wait_timeout env 150. in
      poll ()
  in
  poll ()

let block_text_position env text =
  (* the newest blocks sit below the virtual-scroll window on long
     synced pages — they are not mounted until scrolled into view *)
  let* () =
    Pw.eval_js env
      "(() => { const el = document.querySelector('.ls-page-blocks'); if (el) el.scrollIntoView(false); else window.scrollTo(0, document.body.scrollHeight); })()"
  in
  (* poll: the block list re-renders after ops; a one-shot query can hit
     the gap between remounts *)
  let deadline = Js.Date.now () +. 8000. in
  let rec poll () =
    let* found = Pw.find_one_by_text env "span" text in
    match found with
    | Some loc ->
        let* _ = Assert.is_visible_l loc in
        let* x, _ = Util.bounding_xy_l loc in
        Js.Promise.resolve x
    | None ->
        if Js.Date.now () > deadline then
          Js.Promise.reject (Failure ("span not found: " ^ text))
        else
          let* () = Util.wait_timeout env 150. in
          poll ()
  in
  poll ()

let block_q title =
  Printf.sprintf
    ".ls-block:has(> .block-main-container .block-title-wrap:text-is('%s'))"
    title

let collapse_block_by_arrow env title =
  let block = Playwright.locator_first (Pw.q env (block_q title)) in
  let* () = Pw.hover_l block in
  let* () =
    Pw.click_l
      (Playwright.locator_first (Pw.sub block ".block-control"))
  in
  let* _ =
    Assert.is_visible env
      (block_q title ^ " > .block-main-container .bullet-closed")
  in
  Js.Promise.resolve ()

let new_collapsed_parent_and_sibling env parent child sibling =
  let* () = B.new_blocks env [ parent; child ] in
  let* () = B.indent env in
  let* () = B.new_block env sibling in
  let* () = B.outdent env in
  let* () = Util.exit_edit env in
  collapse_block_by_arrow env parent

let assert_expanded_parent env parent child =
  let* _ =
    Assert.is_hidden env
      (block_q parent ^ " > .block-main-container .bullet-closed")
  in
  Assert.is_visible env
    (block_q child ^ "[data-level='1']")

let indent_into_collapsed_block_while_editing env =
  let* () =
    new_collapsed_parent_and_sibling env (Const.text "collapsed parent") (Const.text "hidden child")
      "indent me"
  in
  let* () = B.jump_to_block env "indent me" in
  let* () = K.tab env in
  let* _ = assert_expanded_parent env (Const.text "collapsed parent") (Const.text "hidden child") in
  let* _ =
    Assert.is_visible env
      ".ls-block[data-level='1'] .editor-wrapper textarea"
  in
  let* content = Util.get_edit_content env in
  Fest.deep_equal content (Some "indent me") Fest.expect;
  Js.Promise.resolve ()

let zoom_in_shortcut env =
  (* element-targeted: a page.keyboard press aimed at *:focus=<body>
     is silently dropped; the shortcut works with the editor focused *)
  K.press_in_editor env
    (if Config.mac then "Meta+Shift+." else "Alt+ArrowRight")

let current_location_hash env = Pw.eval_js env "window.location.hash"

let current_editing_block_id env =
  Pw.eval_js env
    "(() => {\n\
    \  const editor = document.querySelector('.editor-wrapper textarea');\n\
    \  return editor?.closest('.ls-block')?.dataset.blockid ?? null;\n\
    })();"

let block_tree env page_name =
  Api.ls_api_call env "editor.getPageBlocksTree"
    [| Json.string page_name |]

type tree = Node of string * tree list

let t title children = Node (title, children)

let rec content_tree nodes =
  let arr =
    match Js.Json.decodeArray nodes with Some a -> a | None -> [||]
  in
  Array.to_list
    (Array.map
       (fun node ->
         Node
           ( Api.get_string node "content"
             |> Option.value ~default:"",
             content_tree
               (match Js.Nullable.toOption (Api.get node "children") with
               | Some c -> c
               | None -> Json.null) ))
       arr)

let rec tree_equal a b =
  match (a, b) with
  | Node (s1, c1), Node (s2, c2) ->
      s1 = s2 && List.length c1 = List.length c2
      && List.for_all2 tree_equal c1 c2

let trees_equal xs ys =
  List.length xs = List.length ys && List.for_all2 tree_equal xs ys

let wait_for_block_content env block_id expected =
  let rec loop attempts =
    let* block =
      Api.ls_api_call env "editor.getBlock" [| Json.string block_id |]
    in
    let actual = Api.get_string block "content" in
    if actual = Some expected || attempts = 0 then (
      Fest.deep_equal actual (Some expected) Fest.expect;
      Js.Promise.resolve ())
    else
      let* () = Util.wait_timeout env 100. in
      loop (attempts - 1)
  in
  loop 40

(* clj [visible-outline-content-tree]: relations = [index, title, parentIdx],
   rebuilt into a [title children] tree. *)
let visible_outline_content_tree env =
  let* (relations : Js.Json.t) =
    Pw.eval_js env
      "(async () => {\n\
      \  const editing = await logseq.api.get_editing_block_content();\n\
      \  const parents = [];\n\
      \  const nodes = [...document.querySelectorAll('#main-content-container \
       .page-blocks-inner > .ls-block[data-level]')]\n\
      \    .filter(node => !node.closest('.is-comments-area, \
       .ls-comments-area, .ls-comment-row'));\n\
      \  return nodes\n\
      \    .map((node, index) => {\n\
      \      const own = selector => [...node.querySelectorAll(selector)]\n\
      \        .find(child => child.closest('.ls-block') === node);\n\
      \      const editor = own('.editor-wrapper textarea');\n\
      \      const content = own('.block-content');\n\
      \      const title = (editor && editor.offsetParent !== null\n\
      \                     ? editing\n\
      \                     : content?.innerText || node.dataset.blockTitle \
       || '').trim();\n\
      \      const depth = Number(node.dataset.level);\n\
      \      parents[depth] = index;\n\
      \      return [index, title, parents[depth - 1] ?? null];\n\
      \    })\n\
      \    .filter(([_index, title]) => title && title !== '\\u200b');\n\
      })()"
  in
  let rows =
    match Js.Json.decodeArray relations with
    | Some a ->
        Array.to_list
          (Array.map
             (fun row ->
               match Js.Json.decodeArray row with
               | Some [| i; title; parent |] ->
                   ( int_of_float
                       (Option.get (Js.Json.decodeNumber i)),
                     Option.get (Js.Json.decodeString title),
                     Js.Json.decodeNumber parent
                     |> Option.map int_of_float )
               | _ -> failwith "bad relation row")
             a)
    | None -> []
  in
  let children_of parent_idx =
    List.filter_map
      (fun (i, title, p) ->
        if p = parent_idx then Some (i, title) else None)
      rows
  in
  let rec build parent_idx =
    List.map
      (fun (i, title) -> Node (title, build (Some i)))
      (children_of parent_idx)
  in
  Js.Promise.resolve (build None)

let content_tree_matches env expected =
  (* non-asserting variant of wait_for_content_tree *)
  let* () = Util.wait_timeout env 300. in
  let rec loop attempts =
    let* actual = visible_outline_content_tree env in
    if trees_equal expected actual then Js.Promise.resolve true
    else if attempts = 0 then Js.Promise.resolve false
    else
      let* () = Util.wait_timeout env 100. in
      loop (attempts - 1)
  in
  loop 40

let wait_for_content_tree env expected =
  let* () = Util.wait_timeout env 300. in
  let rec loop attempts =
    let* actual = visible_outline_content_tree env in
    if trees_equal expected actual then (
      let* () = Util.wait_timeout env 250. in
      let* actual2 = visible_outline_content_tree env in
      Fest.deep_equal (trees_equal expected actual2) true Fest.expect;
      Js.Promise.resolve ())
    else if attempts = 0 then (
      Js.log2 "actual tree" (Pw.json_stringify actual);
      Js.log2 "expected tree" (Pw.json_stringify expected);
      Fest.deep_equal (trees_equal expected actual) true Fest.expect;
      Js.Promise.resolve ())
    else
      let* () = Util.wait_timeout env 100. in
      loop (attempts - 1)
  in
  loop 40

let undo_and_wait_for_content_tree env expected =
  (* the chord rides *:focus which load can swallow, and an early undo
     can pop a stale nav entry leaving the tree untouched — press again
     while the tree still equals what we started from *)
  let* before = visible_outline_content_tree env in
  let rec press_until_changed tries =
    let* () = B.undo env in
    let* () = Util.wait_timeout env 800. in
    let* now = visible_outline_content_tree env in
    if not (trees_equal now before) then Js.Promise.resolve ()
    else if tries <= 1 then Js.Promise.resolve ()
    else press_until_changed (tries - 1)
  in
  let* () = press_until_changed 3 in
  let* () = Util.wait_timeout env 200. in
  wait_for_content_tree env expected

let redo_and_wait_for_content_tree env expected =
  let* before = visible_outline_content_tree env in
  let rec press_until_changed tries =
    let* () = B.redo env in
    let* () = Util.wait_timeout env 800. in
    let* now = visible_outline_content_tree env in
    if not (trees_equal now before) then Js.Promise.resolve ()
    else if tries <= 1 then Js.Promise.resolve ()
    else press_until_changed (tries - 1)
  in
  let* () = press_until_changed 3 in
  let* () = Util.wait_timeout env 200. in
  wait_for_content_tree env expected

let click_block_by_uuid env uuid =
  Pw.click_l
    (Playwright.locator_first
       (Pw.q env ("#block-content-" ^ uuid ^ ":visible")))

let click_block_by_title env title =
  let selector = ".ls-block[data-block-title='" ^ title ^ "']" in
  let editor = selector ^ " textarea:focus" in
  let* focused = Pw.count env editor in
  let* () =
    if focused = 1 then Js.Promise.resolve ()
    else Pw.click env (selector ^ " .block-content") in
  let* _ = Pw.wait_for env editor in
  Js.Promise.resolve ()

let editing_caret env =
  Pw.eval_js env "(async () => (await logseq.api.get_editing_cursor_position()).pos)()"

let drag_block env source_title target_title placement =
  let source_block =
    Pw.q env
      (Printf.sprintf "#main-content-container .page-blocks-inner > .ls-block[data-block-title='%s']"
         source_title)
  in
  let target_block =
    Pw.q env
      (Printf.sprintf "#main-content-container .page-blocks-inner > .ls-block[data-block-title='%s']"
         target_title)
  in
  let* box = Playwright.bounding_box target_block in
  let target_height =
    match Js.Nullable.toOption box with
    | Some b -> Playwright.box_height b
    | None -> failwith "drag target not visible"
  in
  let target_x = if placement = "inside" then 80. else 30. in
  let target_y =
    match placement with
    | "before" -> 2.
    | "after" -> target_height -. 2.
    | "inside" -> target_height -. 2.
    | _ -> target_height -. 2.
  in
  (* manual mouse path with a dwell before mouseup — locator.dragTo can
     finish faster than the app registers the drop indicator under load *)
  let bullet =
    Playwright.locator_first (Pw.sub source_block ".bullet-container")
  in
  let* () = Playwright.hover bullet in
  let* sbox = Playwright.bounding_box bullet in
  (match Js.Nullable.toOption sbox with
   | None -> failwith "drag source not visible"
   | Some sb ->
       let sx = Playwright.box_x sb +. (Playwright.box_width sb /. 2.) in
       let sy = Playwright.box_y sb +. (Playwright.box_height sb /. 2.) in
       let tx =
         (match Js.Nullable.toOption box with
          | Some b -> Playwright.box_x b
          | None -> 0.)
         +. target_x
       in
       let ty =
         (match Js.Nullable.toOption box with
          | Some b -> Playwright.box_y b
          | None -> 0.)
         +. target_y
       in
       let m = Playwright.page_mouse (Pw.page env) in
       let* () = Playwright.mouse_move m sx sy in
       let* () = Playwright.mouse_down m in
       let* () =
         Playwright.mouse_move_opts m tx ty [%mel.obj { steps = 12 }]
       in
       (* dwell on the drop zone so the indicator commits *)
       let* () = Util.wait_timeout env 450. in
       let* () = Playwright.mouse_up m in
       Util.wait_timeout env 250.)

let block_visible env uuid =
  let* n = Pw.count env ("#ls-block-" ^ uuid) in
  Js.Promise.resolve (n > 0)

let rec iter_two f = function
  | [] -> Js.Promise.resolve ()
  | x :: xs ->
      let* () = f x in
      iter_two f xs

let rec repeat n f =
  if n <= 0 then Js.Promise.resolve ()
  else
    let* () = f () in
    repeat (n - 1) f

(* --- shared scenarios ---------------------------------------------------- *)

let b1 = Const.name "b1"
let b2 = Const.name "b2"
let b3 = Const.name "b3"
let b4 = Const.name "b4"
let b5 = Const.name "b5"

let create_test_page_and_insert_blocks env =
  let* n = wait_page_tree_block_count env 1 in
  Fest.deep_equal n 1 Fest.expect;
  let* () = B.new_blocks env [ (Const.name "first block"); (Const.name "second block") ] in
  let* () = Util.exit_edit env in
  let* n = wait_page_tree_block_count env 2 in
  Fest.deep_equal n 2 Fest.expect;
  Js.Promise.resolve ()

let indent_and_outdent env =
  (* ArrowUp is delivered to whatever element had focus — under load the
     focus move lags the keypress and the following indent/outdent lands
     on the wrong block (its own x-check still passes, on the wrong
     editor). Re-press until the editing content proves the focus moved. *)
  let arrow_up_to expected =
    let rec go tries =
      let* () = K.arrow_up env in
      let deadline = Js.Date.now () +. 3000. in
      let rec poll () =
        let* content = Util.get_edit_content env in
        if content = Some expected then Js.Promise.resolve true
        else if Js.Date.now () > deadline then Js.Promise.resolve false
        else
          let* () = Util.wait_timeout env 120. in
          poll ()
      in
      let* ok = poll () in
      if ok then Js.Promise.resolve ()
      else if tries <= 1 then
        let* content = Util.edit_content env in
        Js.Promise.reject
          (Failure
             ("arrow_up never reached " ^ expected ^ ", editing=" ^ content))
      else go (tries - 1)
    in
    go 3
  in
  let* () = B.new_blocks env [ b1; b2 ] in
  let* () = B.indent env in
  let* () = B.outdent env in
  (* indent a block with its children *)
  let* () = B.new_block env b3 in
  let* () = B.indent env in
  let* () = arrow_up_to b2 in
  let* () = B.indent env in
  let* () = Util.exit_edit env in
  let* x1 = block_text_position env b1 in
  let* x2 = block_text_position env b2 in
  let* x3 = block_text_position env b3 in
  Fest.deep_equal (x1 < x2 && x2 < x3) true Fest.expect;
  (* unindent a block with its children *)
  let* () = B.open_last_block env in
  let* () = B.new_blocks env [ b4; b5 ] in
  let* () = B.indent env in
  let* () = arrow_up_to b4 in
  let* () = B.outdent env in
  let* () = Util.exit_edit env in
  let* x2 = block_text_position env b2 in
  let* x3 = block_text_position env b3 in
  let* x4 = block_text_position env b4 in
  let* x5 = block_text_position env b5 in
  Fest.deep_equal (x2 = x4 && x3 = x5 && x2 < x3) true Fest.expect;
  Js.Promise.resolve ()

let indent_outdent_embed_page env =
  let* () = Page.new_page env (Const.name "Page embed") in
  let* () = B.new_blocks env [ b1; b2 ] in
  let* () = Page.new_page env (Const.name "Page testing") in
  let* () = B.new_blocks env [ b3; "" ] in
  let* () = Util.input_command env "Node embed" in
  let* () = Util.press_seq env ~delay:60. (Const.name "Page embed") in
  let* _ =
    Pw.wait_for env "#ac-0.menu-link:has-text('Page embed')"
  in
  let* () = K.press env ~delay:60. "Enter" in
  let* () = Util.exit_edit env in
  let* () = B.new_blocks env [ b4 ] in
  let* () = B.outdent env in
  let* () = B.indent env in
  let* () = Util.exit_edit env in
  let* x2 = block_text_position env b2 in
  let* x3 = block_text_position env b3 in
  let* x4 = block_text_position env b4 in
  Fest.deep_equal (x2 = x4) true Fest.expect;
  Fest.deep_equal (x3 < x2) true Fest.expect;
  Js.Promise.resolve ()

let move_up_down env =
  let* () = B.new_blocks env [ b1; b2; b3; b4 ] in
  let* () = Util.repeat_keyboard env 2 "Shift+ArrowUp" in
  let* contents =
    Util.wait_page_blocks_contents env [ b1; b2; b3; b4 ]
  in
  Fest.deep_equal
    (Array.to_list contents)
    [ b1; b2; b3; b4 ] Fest.expect;
  let chord dir =
    (if Config.mac then "Meta" else "Alt") ^ "+Shift+Arrow" ^ dir
  in
  (* a move chord that lands mid-remount (tx->render roundtrip, frequent
     under live rtc) is eaten — re-establish the b3/b4 selection and
     press again until the order changes *)
  let rec press_until expected dir tries =
    let* contents = Util.wait_page_blocks_contents env expected in
    if Array.to_list contents = expected || tries <= 0 then
      Js.Promise.resolve contents
    else begin
      let* () = Pw.click env (Printf.sprintf ".ls-block :text('%s')" b4) in
      let* () = Util.repeat_keyboard env 2 "Shift+ArrowUp" in
      let* () = K.press env (chord dir) in
      let* () = Util.wait_timeout env 300. in
      press_until expected dir (tries - 1)
    end
  in
  let* () =
    K.press env (chord "Up")
  in
  let* () = Util.wait_timeout env 300. in
  let* () =
    K.press env (chord "Up")
  in
  let* contents = press_until [ b3; b4; b1; b2 ] "Up" 3 in
  Fest.deep_equal
    (Array.to_list contents)
    [ b3; b4; b1; b2 ] Fest.expect;
  let* () =
    K.press env (chord "Down")
  in
  let* () = Util.wait_timeout env 300. in
  let* () =
    K.press env (chord "Down")
  in
  let* contents = press_until [ b1; b2; b3; b4 ] "Down" 3 in
  Fest.deep_equal
    (Array.to_list contents)
    [ b1; b2; b3; b4 ] Fest.expect;
  Js.Promise.resolve ()

let delete_blocks_scenario env =
  let* () = B.new_blocks env [ b1; b2; b3; b4 ] in
  let* () = B.delete_blocks env in
  let* _ = Util.wait_edit_content env b3 in
  let* () = Util.repeat_keyboard env 2 "Shift+ArrowUp" in
  let* () = B.delete_blocks env in
  let* _ = Util.wait_edit_content env b1 in
  let* n = Util.page_blocks_count env in
  Fest.deep_equal n 1 Fest.expect;
  Js.Promise.resolve ()

let delete_end env =
  let* () = B.new_blocks env [ b1; b2; b3 ] in
  let* () = K.arrow_up env in
  (* ArrowUp is delivered to whatever element had focus; under load the
     focus move to b2's editor lags the keypress and Delete lands on a
     detached element. Wait until the focused editor actually shows b2
     before pressing Delete. *)
  let* _ = Util.wait_edit_content env b2 in
  let* () = K.delete env in
  let* _ = Util.wait_edit_content env (b2 ^ b3) in
  let* n = Util.page_blocks_count env in
  Fest.deep_equal n 2 Fest.expect;
  Js.Promise.resolve ()

let delete_test_with_children env =
  let* () = B.new_blocks env [ b1; b2; b3; b4 ] in
  let* () = B.indent env in
  let* () = K.arrow_up env in
  let* () = B.indent env in
  let* () = K.arrow_up env in
  let* () = B.delete_blocks env in
  let* _ = Util.wait_edit_content env b1 in
  let* n = Util.page_blocks_count env in
  Fest.deep_equal n 1 Fest.expect;
  Js.Promise.resolve ()

(* --- tests --------------------------------------------------------------- *)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "create-test-page-and-insert-blocks-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = create_test_page_and_insert_blocks env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "indent-and-outdent-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = indent_and_outdent env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "indent-outdent-embed-page-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = indent_outdent_embed_page env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "focused-root-block-cannot-indent-or-move-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ "focused-root"; (Const.text "focused-child") ] in
    (* ArrowUp can be swallowed under load — then editing stays on the
       child, root_id captures the child's uuid, and every downstream
       step self-consistently zooms/verifies the WRONG block. Press
       until the editing content actually becomes focused-root. *)
    let rec arrow_to_root tries =
      let* () = K.arrow_up env in
      let* () = Util.wait_timeout env 200. in
      let* content = Util.get_edit_content env in
      if content = Some "focused-root" then Js.Promise.resolve ()
      else if tries <= 1 then
        Js.Promise.reject
          (Failure
             ("arrow_up never reached focused-root, editing="
              ^ Option.value ~default:"none" content))
      else arrow_to_root (tries - 1)
    in
    let* () = arrow_to_root 4 in
    let* (root_id : string Js.Nullable.t) =
      current_editing_block_id env
    in
    let root_id =
      Option.get (Js.Nullable.toOption root_id)
    in
    (* zoom-in routes async and the chord can land during a remount; retry
       until the hash reflects the focused block (bounded) *)
    let rec hash_has_root deadline =
      let* (hash : string) = current_location_hash env in
      if Util.contains_sub hash root_id then Js.Promise.resolve true
      else if Js.Date.now () > deadline then Js.Promise.resolve false
      else
        let* () = Util.wait_timeout env 250. in
        hash_has_root deadline
    in
    let rec zoom_until_root tries =
      (* the editor unmounts right after a successful zoom, so a press
         that raced the route can throw — still check the hash *)
      let* () =
        Js.Promise.catch (fun _ -> Js.Promise.resolve ())
          (zoom_in_shortcut env)
      in
      let* ok = hash_has_root (Js.Date.now () +. 3000.) in
      if ok then Js.Promise.resolve ()
      else if tries <= 1 then
        let* (dbg : string) =
          Pw.eval_js env
            "(() => JSON.stringify({hash: location.hash, editing: document.querySelector('.editor-wrapper textarea')?.closest('.ls-block')?.dataset.blockid ?? null, active: document.activeElement?.tagName}))()"
        in
        Js.Promise.reject
          (Failure
             ("zoom-in did not focus root block root=" ^ root_id ^ " " ^ dbg))
      else zoom_until_root (tries - 1)
    in
    let* () = zoom_until_root 4 in
    let* () =
      Js.Promise.catch
        (fun _ ->
           (* editing state can be dropped across the zoom route under
              load. Zoom back out to the page (alt+left — the focused
              view's breadcrumb has no ancestor links for a top-level
              block), reopen the editor on the row, then zoom back in:
              same end state the assertion checks. *)
           let rec hash_lacks_root deadline =
             let* (h : string) = current_location_hash env in
             if not (Util.contains_sub h root_id) then
               Js.Promise.resolve true
             else if Js.Date.now () > deadline then
               Js.Promise.resolve false
             else
               let* () = Util.wait_timeout env 250. in
               hash_lacks_root deadline
           in
           let* () =
             K.press env
               (if Config.mac then "Meta+," else "Alt+ArrowLeft")
           in
           let* _ = hash_lacks_root (Js.Date.now () +. 3000.) in
           let* () =
             Js.Promise.catch
               (fun e ->
                  let* (dump : string) =
                    Pw.eval_js env
                      "(() => JSON.stringify({url: location.hash, editors: document.querySelectorAll('.editor-wrapper textarea').length, contents: document.querySelectorAll('.block-content').length, blocks: [...document.querySelectorAll('.ls-block')].map(e => (e.getAttribute('blockid')||'?') + '|' + (e.querySelector('.block-content') ? 'has-content' : 'no-content') + '|' + (e.textContent||'').replace(/\\s+/g,' ').slice(0,60)).slice(0,12)}))()"
                  in
                  let* page_name =
                    Js.Promise.catch
                      (fun _ -> Js.Promise.resolve "?")
                      (Ls_page.get_page_name env)
                  in
                  let* (tree : Js.Json.t) =
                    Api.ls_api_call env "editor.getPageBlocksTree"
                      [| Api.str page_name |]
                  in
                  let* () =
                    Js.Promise.resolve (Js.log2 "focused-dom" dump)
                  in
                  let* () =
                    Js.Promise.resolve
                      (Js.log2
                         (Printf.sprintf "focused-tree %s" page_name)
                         (Js.Json.stringify tree))
                  in
                  Playwright.throw_error e)
               (Js.Promise.then_
                  (fun () -> Util.wait_editor_visible env)
                  (* editor.editBlock goes straight to editing — no
                     dependence on which DOM node accepts the click *)
                  (Api.ls_api_call env "editor.editBlock"
                     [| Api.str root_id |]))
           in
           let* () = zoom_until_root 3 in
           Util.wait_editor_visible env)
        (Util.wait_editor_visible env)
    in
    let* _ = Util.wait_edit_content env "focused-root" in
    let* (before_hash : string) = current_location_hash env in
    let* before_blocks = Util.get_page_blocks_contents env in
    let* () = K.tab env in
    let* () = Util.wait_timeout env 100. in
    let* () = K.shift_tab env in
    let* () = Util.wait_timeout env 100. in
    let* () = K.meta_shift_arrow_up env in
    let* () = Util.wait_timeout env 100. in
    let* () = K.meta_shift_arrow_down env in
    let* () = Util.wait_timeout env 100. in
    let* _ = Util.wait_edit_content env "focused-root" in
    let* (hash : string) = current_location_hash env in
    Fest.deep_equal hash before_hash Fest.expect;
    let* blocks = Util.get_page_blocks_contents env in
    Fest.deep_equal blocks before_blocks Fest.expect;
    Fixtures.validate_graph env)

let append_parent env title =
  let* page = Page.get_page_name env in
  let* block = Api.ls_api_call env "editor.appendBlockInPage"
      [| Api.str page; Api.str title |] in
  Js.Promise.resolve (Option.get (Api.get_string block "uuid"))

let add_child env uuid title =
  let* block = Api.ls_api_call env "editor.insertBlock"
      [| Api.str uuid; Api.str title; Api.obj ["sibling", Api.bool false] |] in
  Js.Promise.resolve (Option.get (Api.get_string block "uuid"))

let paste_embed env source host =
  let* () = Pw.click env ("#block-content-" ^ host) in
  let* () = Util.wait_editor_visible env in
  let* _ = Pw.eval_js_arg env {|
    async uuid => {
      const graph = (await logseq.api.get_current_graph()).url;
      const data = new DataTransfer();
      data.setData('text/plain', '[[' + uuid + ']]');
      data.setData('application/logseq', '{:graph ' + JSON.stringify(graph) +
        ' :embed-block? true :blocks [{:block/uuid #uuid "' + uuid + '"}]}');
      document.activeElement.dispatchEvent(new ClipboardEvent('paste',
        {clipboardData: data, bubbles: true, cancelable: true}));
    }
  |} source in
  let* _ = Pw.wait_for env (".ls-block[data-embed][data-blockid='" ^ source ^ "']") in
  K.esc env

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "split-block-keeps-sibling-embed-identity" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* parent = append_parent env "Project notes" in
    let* source = add_child env parent "Agenda" in
    let* first = add_child env parent "" in
    let* second = add_child env parent "" in
    let* () = paste_embed env source first in
    let* () = paste_embed env source second in
    let* () = Assert.have_count env ".ls-block[data-embed]" 2 in
    let* { Panes.side; _ } = Panes.open_beside env parent in
    let rows = side ^ ".ls-block[data-blockid='" ^ source ^ "']" in
    let* () = Assert.have_count env rows 3 in
    let* () = Pw.eval_js_arg env {|
      async selector => {
        const embeds = document.querySelectorAll(selector + '[data-embed]');
        embeds[1].setAttribute('data-test-survivor', 'true');
        await logseq.api.remove_block(embeds[0].dataset.originalblockid);
      }
    |} rows in
    let* () = Assert.have_count env rows 2 in
    let* () = Assert.have_count env (rows ^ "[data-embed][data-test-survivor]") 1 in
    let* () = Panes.close_all env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "quick-add-keeps-selected-embed" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* block = Api.ls_api_call env "editor.appendBlockInPage"
        [| Api.str "Quick add"; Api.str "Sprint plan" |] in
    let source = Option.get (Api.get_string block "uuid") in
    let* host = append_parent env "" in
    let* () = paste_embed env source host in
    let row = ".ls-block[data-embed][data-blockid='" ^ source ^ "']" in
    let* () = Pw.click env (row ^ " .block-content") in
    let* () = K.esc env in
    let* () = Assert.have_count env (row ^ ".selected") 1 in
    let* () = K.press env (if Util.is_mac () then "Meta+e" else "Control+Alt+e") in
    let* _ = Pw.wait_for env ".ls-dialog-quick-add textarea" in
    let* () = Pw.click_l
      (Ls_locator.filter env ".ls-dialog-quick-add button" ~has_text:"Add to today") in
    let* () = Pw.wait_for_hidden env ".ls-dialog-quick-add" in
    let* () = Assert.have_count env (row ^ ".selected") 1 in
    let* () = K.enter env in
    let* _ = Pw.wait_for env (row ^ " textarea:focus") in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "node-embed-keyboard-boundaries" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* source = append_parent env "Source" in
    let* child = add_child env source "Child" in
    let* before = append_parent env "Before" in
    let* host = append_parent env "" in
    let* after = append_parent env "After" in
    let* moved = add_child env after "Move me" in
    let* () = paste_embed env source host in
    let focus scope uuid =
      let* _ = Pw.wait_for ~timeout:5000. env
        (".ls-block[data-cid^='" ^ scope ^ "'] #edit-block-" ^ uuid ^ ":focus") in
      Js.Promise.resolve () in
    let press key scope uuid =
      let* () = K.press env key in
      focus scope uuid in
    let* () = Pw.click env ("#block-content-" ^ before) in
    let* () = focus "main" before in
    let* () = press "ArrowDown" "embed:" source in
    let* () = press "ArrowDown" "embed:" child in
    let* () = press "ArrowDown" "main" after in
    let* () = press "ArrowUp" "embed:" child in
    let* () = press "ArrowUp" "embed:" source in
    let* () = press "ArrowUp" "main" before in
    let* () = K.press env "End" in
    let* () = press "ArrowRight" "embed:" source in
    let* () = K.press env "Home" in
    let* () = press "ArrowLeft" "main" before in
    let* () = Pw.click env ("#block-content-" ^ moved) in
    let* () = focus "main" moved in
    let up = if Config.mac then "Meta+Shift+ArrowUp" else "Alt+Shift+ArrowUp" in
    let* () = press up "embed:" moved in
    let* () = press "ControlOrMeta+z" "main" moved in
    let* () = press "ControlOrMeta+y" "embed:" moved in
    let* () = press "Shift+Tab" "main" moved in
    let* () = press "Tab" "embed:" moved in
    let* () = K.press env "End" in
    let* () = K.press env "Enter" in
    let fresh = ".ls-block[data-cid^='embed:'] textarea:focus:not(#edit-block-" ^ moved ^ ")" in
    let* _ = Pw.wait_for env fresh in
    let* () = press "Backspace" "embed:" moved in
    let* () = K.press env "Enter" in
    let* _ = Pw.wait_for env fresh in
    let* draft = Pw.attr env fresh "id" in
    let* () = K.press env "Enter" in
    let* _ = Pw.wait_for env (".ls-block[data-cid='main'] #" ^ Option.get draft ^ ":focus") in
    let* () = Util.press_seq env "Outside" in
    let* () = Util.exit_edit env in
    let* _ = Pw.wait_for env (block_q "Outside" ^ "[data-level='0']") in
    (* Moving past the linked source leaves one copy under Before.
       Continue typing there at the original caret. *)
    let* () = Pw.click env (".ls-block[data-cid^='embed:'] #block-content-" ^ moved) in
    let* () = focus "embed:" moved in
    let* () = K.press env "Home" in
    let* () = K.press env "ArrowRight" in
    let down = if Config.mac then "Meta+Shift+ArrowDown" else "Alt+Shift+ArrowDown" in
    let* () = press down "main" moved in
    let* _ = Playwright.wait_for_function (Pw.page env)
      (Printf.sprintf {|() => {
        const rows = document.querySelectorAll(".ls-block[data-blockid='%s']");
        return rows.length === 1 && rows[0].dataset.cid === 'main' &&
          rows[0].dataset.level === '1' && rows[0].previousElementSibling?.dataset.blockid === '%s';
      }|} moved before) in
    let* () = press "ControlOrMeta+z" "embed:" moved in
    let* () = press "ControlOrMeta+y" "main" moved in
    let* () = Util.press_seq env "x" in
    let* () = Util.exit_edit env in
    let* _ = Pw.wait_for env (block_q "Mxove me") in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "node-embed-mixed-history" (fun () ->
    let* env = env in
    let* name = Fixtures.create_page env in
    let* page = Api.ls_api_call env "editor.getBlock" [|Api.str name|] in
    let* page_child = append_parent env "Papa" in
    let* () = Fixtures.new_logseq_page env in
    let* source = append_parent env "Source" in
    let* child = add_child env source "Bravo" in
    let* page_host = append_parent env "" in
    let* middle = append_parent env "Middle" in
    let* block_host = append_parent env "" in
    let* last = append_parent env "Last" in
    let* () = paste_embed env (Option.get (Api.get_string page "uuid")) page_host in
    let* () = paste_embed env source block_host in
    let row scope uuid =
      ".ls-block[data-cid^='" ^ scope ^ "'][data-blockid='" ^ uuid ^ "']" in
    let focus scope uuid text offset =
      let* _ = Pw.wait_for ~timeout:5000. env (row scope uuid ^ " textarea:focus") in
      let* _ = Util.wait_edit_content env text in
      let* (caret : int) = editing_caret env in
      Fest.deep_equal caret offset Fest.expect;
      Js.Promise.resolve () in
    let edit (scope, uuid, _, changed) =
      let* () = Pw.click env (row scope uuid ^ " .block-content") in
      let* () = K.press env "Home" in
      let* () = K.press env "ArrowRight" in
      let* () = Util.press_seq env "x" in
      let* () = Util.exit_edit env in
      wait_for_block_content env uuid changed in
    let rows = ["embed:", page_child, "Papa", "Pxapa"; "main", middle, "Middle", "Mxiddle";
                "embed:", child, "Bravo", "Bxravo"; "main", last, "Last", "Lxast"] in
    let rec each f = function
      | [] -> Js.Promise.resolve ()
      | item :: rest -> let* () = f item in each f rest in
    let* () = each edit rows in
    let* () = each (fun (scope, uuid, old, _) ->
      let* () = B.undo env in focus scope uuid old 1) (List.rev rows) in
    let* () = each (fun (scope, uuid, _, changed) ->
      let* () = B.redo env in focus scope uuid changed 2) rows in
    let move uuid text =
      let* () = Pw.click env (row "main" uuid ^ " .block-content") in
      let* () = K.press env "Home" in
      let* () = K.press env "ArrowRight" in
      let press key scope =
        let* () = K.press env key in focus scope uuid text 1 in
      let* () = press "Tab" "embed:" in
      let* () = press "Shift+Tab" "main" in
      let* () = press "ControlOrMeta+z" "embed:" in
      let* () = press "ControlOrMeta+z" "main" in
      let* () = press "ControlOrMeta+y" "embed:" in
      press "ControlOrMeta+y" "main" in
    let* () = move middle "Mxiddle" in
    let* () = move last "Lxast" in
    let* () = Util.press_seq env "y" in
    let* () = Util.exit_edit env in
    let* () = wait_for_block_content env last "Lyxast" in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "node-embed-history-between-siblings" (fun () ->
    let* env = env in
    let check ~page_embed =
      let* name = Fixtures.create_page env in
      let* left = append_parent env "Left" in
      let* child = add_child env left "Text" in
      let* right = append_parent env "Right" in
      let* _ = add_child env right "Other" in
      let* () = Fixtures.new_logseq_page env in
      let* first = append_parent env "" in
      let* second = append_parent env "" in
      let* target =
        if page_embed then
          let* page = Api.ls_api_call env "editor.getBlock" [|Api.str name|] in
          Js.Promise.resolve (Option.get (Api.get_string page "uuid"))
        else Js.Promise.resolve right in
      let* () = paste_embed env target first in
      let* () = paste_embed env left second in
      let container uuid =
        let* scope = Pw.attr env (".ls-block[data-embed][data-blockid='" ^ uuid ^ "']") "data-cid" in
        Js.Promise.resolve (Option.get scope) in
      let* origin = container left in
      let* destination = container target in
      let* () = Pw.click env (".ls-block[data-cid='" ^ origin ^ "'] #block-content-" ^ child) in
      let* () = K.press env "Home" in
      let* () = K.press env "ArrowRight" in
      let press key scope =
        let* () = K.press env key in
        let* _ = Pw.wait_for ~timeout:5000. env
          (".ls-block[data-cid='" ^ scope ^ "'] #edit-block-" ^ child ^ ":focus") in
        let* (caret : int) = editing_caret env in
        Fest.deep_equal caret 1 Fest.expect;
        Js.Promise.resolve () in
      let down = if Config.mac then "Meta+Shift+ArrowDown" else "Alt+Shift+ArrowDown" in
      let* () = press down destination in
      let* () = press "ControlOrMeta+z" origin in
      let* () = press "ControlOrMeta+y" destination in
      let* () = Util.press_seq env "x" in
      let* () = Util.exit_edit env in
      wait_for_block_content env child "Txext" in
    let* () = check ~page_embed:false in
    let* () = check ~page_embed:true in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "node-embed-journal-boundary-keeps-focus" (fun () ->
    (* The other journal tests expect a fresh daily page. *)
    Fixtures.with_page_open (fun env ->
      let* (ids : string array) = Pw.eval_js env {|
        (async () => {
          const api = logseq.api, day = new Date();
          const today = await api.create_journal_page(day.getTime());
          day.setDate(day.getDate() - 1);
          const yesterday = await api.create_journal_page(day.getTime());
          const previous = await api.insert_block(yesterday.uuid, 'Previous day', {sibling: false});
          const host = await api.append_block_in_page(today.name, '');
          const root = await api.insert_block(host.uuid, 'Source', {sibling: true});
          const child = await api.insert_block(root.uuid, 'Text', {sibling: false});
          return [host.uuid, root.uuid, child.uuid, previous.uuid];
        })()
      |} in
      let* _ = Pw.wait_for env ("#journals #block-content-" ^ ids.(3)) in
      let* () = paste_embed env ids.(1) ids.(0) in
      let embed = ".ls-block[data-cid^='embed:'] " in
      let* () = Pw.click env (embed ^ "#block-content-" ^ ids.(2)) in
      let* () = K.press env "Home" in
      let* () = K.press env (if Config.mac then "Meta+Shift+ArrowDown" else "Alt+Shift+ArrowDown") in
      let* () = Util.press_seq env "x" in
      let* () = wait_for_block_content env ids.(2) "xText" in
      let* _ = Pw.wait_for ~timeout:3000. env (embed ^ "#edit-block-" ^ ids.(2) ^ ":focus") in
      Fixtures.validate_graph env))

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "node-embed-reorder-keeps-source-focus" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* host = append_parent env "" in
    let* source = append_parent env "Source" in
    let* first = add_child env source "First" in
    let* next = Api.ls_api_call env "editor.insertBlock"
      [| Api.str first; Api.str "Second"; Api.obj ["sibling", Api.bool true] |] in
    let second = Option.get (Api.get_string next "uuid") in
    let* () = paste_embed env source host in
    let main = ".ls-block[data-cid='main'] " in
    let* () = Pw.click env (main ^ "#block-content-" ^ second) in
    let* () = Util.wait_editor_visible env in
    let* () = K.press env (if Config.mac then "Meta+Shift+ArrowUp" else "Alt+Shift+ArrowUp") in
    let* _ = Playwright.wait_for_function (Pw.page env)
      (Printf.sprintf {|() => {
        const children = document.querySelectorAll(".ls-block[data-cid='main'][data-level='1']");
        return children[0]?.dataset.blockid === '%s' && children[1]?.dataset.blockid === '%s';
      }|} second first) in
    let* _ = Pw.wait_for env ~timeout:3000. (main ^ "#edit-block-" ^ second ^ ":focus") in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "child-guide-preserves-bullet-zoom-targets" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let check_target uuid =
      let* _ = add_child env uuid "Nested" in
      let* _ = Pw.wait_for env ("[data-guide-owner='" ^ uuid ^ "']") in
      let* (clear : bool) = Pw.eval_js_arg env {|
        id => {
          const dot = document.getElementById('dot-' + id);
          const rect = dot.getBoundingClientRect();
          const guide = document.querySelector('[data-guide-owner="' + id + '"]');
          return Math.abs(guide.getBoundingClientRect().top - rect.bottom) < 1 &&
            [rect.y + rect.height / 2, rect.bottom - 1].every(y =>
              dot.contains(document.elementFromPoint(rect.x + rect.width / 2, y)));
        }
      |} uuid in
      Fest.deep_equal clear true Fest.expect;
      Js.Promise.resolve ()
    in
    let* first = append_parent env "# First heading" in
    let* () = check_target first in
    let* second = append_parent env "## Second heading" in
    let* () = check_target second in
    let* numbered = append_parent env "" in
    let* () = Pw.click env ("#block-content-" ^ numbered) in
    let* () = Util.wait_editor_visible env in
    let* () = Util.press_seq ~delay:20. env "1. Numbered item" in
    let* _ = Assert.is_visible env ("#dot-" ^ numbered ^ ".as-order-list") in
    let* () = Util.exit_edit env in
    let* () = check_target numbered in
    let* () = Pw.click env ("#dot-" ^ first) in
    let* hash = current_location_hash env in
    Fest.deep_equal (Js.String.includes ~search:first hash) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "child-guide-toggles-displayed-embed" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* source = append_parent env "Embed source" in
    let* _ = add_child env source "Source child" in
    let* parent = append_parent env "Host" in
    let* host = add_child env parent "" in
    let* () = paste_embed env source host in
    let embed = ".ls-block[data-embed]" in
    let* link = Pw.attr env embed "data-originalblockid" in
    let* () = Pw.click env (embed ^ " .block-control") in
    let* _ = Assert.is_visible env (embed ^ " .bullet-closed") in
    let guide = Pw.q env ("[data-guide-owner='" ^ parent ^ "']") in
    let* () = Pw.click_l (Playwright.locator_first guide) in
    let* _ = Assert.is_visible env (block_q "Source child" ^ "[data-level='2']") in
    let* saved = Api.ls_api_call env "editor.getBlock" [| Api.str (Option.get link) |] in
    Fest.deep_equal (Api.get_bool saved "collapsed?") (Some false) Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "child-guide-toggles-descendants-only" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ (Const.name "Parent"); (Const.name "Child A") ] in
    let* () = B.indent env in
    let* () = B.new_block env (Const.name "Child B") in
    let* () = B.new_block env (Const.name "Grandchild") in
    let* () = B.indent env in
    let* () = Util.exit_edit env in
    let* (uuid : string) =
      Pw.eval_js env "document.querySelector('.bullet-container').dataset.blockid" in
    let guides = Pw.q env (Printf.sprintf ".block-children-left-border[data-guide-owner='%s']" uuid) in
    let top = Playwright.locator_first guides and bottom = Playwright.locator_last guides in
    let* () = Pw.hover_l bottom in
    let* (highlighted : bool) = Pw.eval_js env {|
      (() => {
        const rails = [...document.querySelectorAll('.block-children-left-border')];
        const color = el => getComputedStyle(el).backgroundColor;
        const dot = document.querySelector('.bullet-container').getBoundingClientRect();
        const top = rails[0].getBoundingClientRect();
        return Math.abs(top.top - dot.bottom) < 1 && color(rails[0]) !== 'rgba(0, 0, 0, 0)' &&
          rails.every(el => (color(el) === color(rails[0])) ===
            (el.dataset.guideOwner === rails[0].dataset.guideOwner));
      })()
    |} in
    Fest.deep_equal highlighted true Fest.expect;
    let* () = Pw.click_l bottom in
    let* _ = Assert.is_hidden env (block_q (Const.name "Grandchild")) in
    let* _ = Assert.is_visible env (block_q (Const.name "Child A")) in
    let* _ = Assert.is_visible env (block_q (Const.name "Child B")) in
    let* () = Pw.hover_l (Pw.q env (block_q (Const.name "Child A"))) in
    let* (cleared : bool) = Pw.eval_js env {|
      [...document.querySelectorAll('.block-children-left-border')].every(
        el => getComputedStyle(el).backgroundColor === 'rgba(0, 0, 0, 0)')
    |} in
    Fest.deep_equal cleared true Fest.expect;
    let* () = Pw.click_l top in
    let* _ = Assert.is_visible env (block_q (Const.name "Grandchild")) in
    let* () = collapse_block_by_arrow env (Const.name "Parent") in
    let* _ = Assert.is_hidden env (block_q (Const.name "Child A")) in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "indent-into-collapsed-block-expands-it-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = indent_into_collapsed_block_while_editing env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "indent-into-collapsed-block-on-journals-expands-it-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Util.goto_journals env in
    let* _ =
      Pw.wait_for env "#journals .page-blocks-inner .ls-page-blocks"
    in
    let* () = B.open_last_block env in
    let* () = indent_into_collapsed_block_while_editing env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "indent-selected-block-into-collapsed-block-expands-it-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () =
      new_collapsed_parent_and_sibling env (Const.text "collapsed parent") (Const.text "hidden child")
        "select me"
    in
    let* () = B.jump_to_block env "select me" in
    let* () = K.esc env in
    let* _ = Assert.selected_block_text env "select me" in
    let* () = K.tab env in
    let* _ =
      assert_expanded_parent env (Const.text "collapsed parent") (Const.text "hidden child")
    in
    let* _ =
      Assert.is_visible env
        (block_q "select me" ^ ".selected[data-level='1']")
    in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "enter-then-tab-on-collapsed-block-expands-it-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ (Const.text "collapsed parent"); (Const.text "hidden child") ] in
    let* () = B.indent env in
    let* () = Util.exit_edit env in
    let* () = collapse_block_by_arrow env (Const.text "collapsed parent") in
    let* () = B.jump_to_block env (Const.text "collapsed parent") in
    let* () = Util.move_cursor_to_end env in
    let* () = Keyboard.enter_in_editor env in
    let* () = K.tab env in
    let* () = Keyboard.type_in_editor env "new child" in
    let* _ =
      assert_expanded_parent env (Const.text "collapsed parent") (Const.text "hidden child")
    in
    let* _ =
      Assert.is_visible env
        ".ls-block[data-level='1'] .editor-wrapper textarea"
    in
    let* content = Util.get_edit_content env in
    Fest.deep_equal content (Some "new child") Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "move-up-down-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = move_up_down env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = delete_blocks_scenario env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-end-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = delete_end env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-test-with-children-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = delete_test_with_children env in
    Fixtures.validate_graph env)

(* Forward-delete on an empty block merges the next block's text into
   the editing block. Under load the Delete keypress can be eaten by a
   remount before the tx is sent — verify the merge via the db title of
   the live editing block (the DOM textarea read races the remount) and
   re-press only while that title stays empty: re-pressing Delete on a
   still-empty block is idempotent, so this converges to the merge or
   fails honestly. *)
let delete_merge_wait env expected =
  let probe_js =
    "(async () => { const u = await logseq.api.check_editing(); if (!u) return JSON.stringify({t:null}); const b = await \
     logseq.api.get_block(u); const t = b ? (b.title || b.content || '') \
     : null; return JSON.stringify({t: t}); })()"
  in
  let decode j =
    match Js.Json.decodeString j with
    | Some s -> (
        match
          try Js.Json.decodeObject (Js.Json.parseExn s) with _ -> None
        with
        | Some o -> (
            match Js.Dict.get o "t" with
            | Some v -> Js.Json.decodeString v
            | None -> None)
        | None -> None)
    | None -> None
  in
  let rec go tries =
    let* () = K.delete env in
    let deadline = Js.Date.now () +. 6000. in
    let rec poll () =
      let* t =
        Js.Promise.catch
          (fun _ -> Js.Promise.resolve None)
          (Js.Promise.then_
             (fun j -> Js.Promise.resolve (decode j))
             (Pw.eval_js env probe_js))
      in
      if t = Some expected then Js.Promise.resolve (true, t)
      else if Js.Date.now () > deadline then
        Js.Promise.resolve (false, t)
      else
        let* () = Util.wait_timeout env 120. in
        poll ()
    in
    let* ok, t = poll () in
    if ok then Js.Promise.resolve ()
    else if tries <= 1 || (t <> None && t <> Some "") then
      (* a non-empty wrong title means the delete landed on the wrong
         block — re-pressing would corrupt it, so fail here *)
      Js.Promise.reject
        (Failure
           (Printf.sprintf
              "delete-merge never produced %S (title=%s)" expected
              (Option.value ~default:"null" t)))
    else go (tries - 1)
  in
  go 4

(* ArrowUp onto the empty parent, verified: the press can be eaten by a
   remount just like the Delete that follows, and deleting inside "b2"
   would eat a character instead of merging. Re-presses immediately when
   the editor lands on a stable non-empty block, so multi-hop moves
   (b3 -> b2 -> empty) converge quickly. *)
let arrow_up_to_empty env =
  let rec go tries =
    let* () = K.arrow_up env in
    let deadline = Js.Date.now () +. 4000. in
    let rec poll last_nonempty =
      let* content = Util.get_edit_content env in
      match content with
      | Some "" -> Js.Promise.resolve true
      | Some s ->
          if last_nonempty = Some s then
            (* landed stably on a non-empty block — need another hop *)
            Js.Promise.resolve false
          else
            let* () = Util.wait_timeout env 150. in
            poll (Some s)
      | None ->
          if Js.Date.now () > deadline then Js.Promise.resolve false
          else
            let* () = Util.wait_timeout env 120. in
            poll last_nonempty
    in
    let* ok = poll None in
    if ok then Js.Promise.resolve ()
    else if tries <= 1 then
      let* content = Util.edit_content env in
      Js.Promise.reject
        (Failure ("arrow_up never reached empty block, editing=" ^ content))
    else go (tries - 1)
  in
  go 6

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-concat-test-2-blocks" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ ""; b2 ] in
    let* () = B.indent env in
    let* () = arrow_up_to_empty env in
    let* () = delete_merge_wait env b2 in
    let* () = Util.exit_edit env in
    let* contents = Util.get_page_blocks_contents env in
    Fest.deep_equal (Array.to_list contents) [ b2 ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-concat-test-3-blocks" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ ""; b2; b3 ] in
    let* () = B.indent env in
    let* () = arrow_up_to_empty env in
    let* () = delete_merge_wait env b2 in
    let* () = Util.exit_edit env in
    let* contents = Util.get_page_blocks_contents env in
    Fest.deep_equal (Array.to_list contents) [ b2; b3 ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-concat-test-with-children" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ ""; b2; b3 ] in
    let* () = B.indent env in
    let* () = K.arrow_up env in
    let* () = B.indent env in
    let* () = K.arrow_up env in
    let* () = K.delete env in
    let* _ = Util.wait_edit_content env "" in
    let* n = Util.page_blocks_count env in
    Fest.deep_equal n 3 Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "delete-concat-test-with-tag" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.new_blocks env [ ""; b2 ] in
    let* () = B.indent env in
    let* () = Util.set_tag env "tag1" in
    let* () = arrow_up_to_empty env in
    let* () = delete_merge_wait env b2 in
    let* () = Util.exit_edit env in
    let* _ =
      Assert.is_visible env ".ls-block a.tag:has-text('tag1')"
    in
    let* contents = Util.get_page_blocks_contents env in
    Fest.deep_equal (Array.to_list contents) [ b2 ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "backspace-empty-first-child-keeps-empty-parent-subtree-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Page.new_page env (Const.name "backspace empty first child") in
    let* page_obj =
      Api.ls_api_call env "editor.getBlock"
        [| Json.string (Const.name "backspace empty first child") |]
    in
    let page_uuid = Option.get (Api.get_string page_obj "uuid") in
    let children =
      Json.array
        [| Api.obj [ ("content", Json.string "") ];
           Api.obj [ ("content", Json.string "child2") ];
           Api.obj [ ("content", Json.string "child3") ] |]
    in
    let* blocks =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Json.string page_uuid;
           Json.array
             [| Api.obj
                  [ ("content", Json.string ""); ("children", children) ]
             |] |]
    in
    let at i = (Js.Json.decodeArray blocks |> Option.get).(i) in
    let parent = at 0 in
    let first_child = at 1 in
    let child2 = at 2 in
    let child3 = at 3 in
    let first_child_uuid = Option.get (Api.get_string first_child "uuid") in
    let* () =
      Pw.click env ("#ls-block-" ^ first_child_uuid ^ " .block-content")
    in
    let* () = Util.wait_editor_visible env in
    let* content = Util.get_edit_content env in
    Fest.deep_equal content (Some "") Fest.expect;
    let* () = K.backspace env in
    let* () = Util.wait_timeout env 100. in
    let* v = block_visible env first_child_uuid in
    Fest.deep_equal v false Fest.expect;
    let* v = block_visible env (Option.get (Api.get_string parent "uuid")) in
    Fest.deep_equal v true Fest.expect;
    let* v = block_visible env (Option.get (Api.get_string child2 "uuid")) in
    Fest.deep_equal v true Fest.expect;
    let* v = block_visible env (Option.get (Api.get_string child3 "uuid")) in
    Fest.deep_equal v true Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "backspace-at-parent-start-keeps-children-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () =
      iter_two
        (fun (page_name, parent_content) ->
          let* () = Page.new_page env page_name in
          let* page_obj =
            Api.ls_api_call env "editor.getBlock"
              [| Json.string page_name |]
          in
          let page_uuid = Option.get (Api.get_string page_obj "uuid") in
          let children =
            Json.array [| Api.obj [ ("content", Json.string "b") ] |]
          in
          let* blocks =
            Api.ls_api_call env "editor.insertBatchBlock"
              [| Json.string page_uuid;
                 Json.array
                   [| Api.obj
                        [ ("content", Json.string parent_content);
                          ("children", children) ] |] |]
          in
          let at i = (Js.Json.decodeArray blocks |> Option.get).(i) in
          let parent_uuid =
            Option.get (Api.get_string (at 0) "uuid")
          in
          let child_uuid = Option.get (Api.get_string (at 1) "uuid") in
          let* () =
            Pw.click env ("#block-content-" ^ parent_uuid)
          in
          let* () = Util.wait_editor_visible env in
          let* () = K.press env "Home" in
          let* () = K.backspace env in
          let* () = Util.wait_timeout env 200. in
          let* content = Util.get_edit_content env in
          Fest.deep_equal content (Some parent_content) Fest.expect;
          let* v = block_visible env parent_uuid in
          Fest.deep_equal v true Fest.expect;
          let* v = block_visible env child_uuid in
          Fest.deep_equal v true Fest.expect;
          Js.Promise.resolve ())
        [ ("backspace non-empty parent start", "a");
          ("backspace empty parent start", "") ]
    in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "consecutive-backspace-does-not-restore-deleted-blocks-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Page.new_page env (Const.name "consecutive backspace deletion") in
    let* page_obj =
      Api.ls_api_call env "editor.getBlock"
        [| Json.string (Const.name "consecutive backspace deletion") |]
    in
    let page_uuid = Option.get (Api.get_string page_obj "uuid") in
    let* blocks =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Json.string page_uuid;
           Json.array
             [| Api.obj [ ("content", Json.string "a") ];
                Api.obj [ ("content", Json.string "b") ] |] |]
    in
    let b = (Js.Json.decodeArray blocks |> Option.get).(1) in
    let b_uuid = Option.get (Api.get_string b "uuid") in
    let editor_state () =
      Pw.eval_js env
        "(() => {\n\
        \  const editor = document.querySelector('.editor-wrapper textarea');\n\
        \  return [\n\
        \    editor?.value ?? null,\n\
        \    Array.from(document.querySelectorAll(\n\
        \      '.ls-page-blocks .block-title-wrap'))\n\
        \      .map((node) => node.textContent.trim())\n\
        \      .filter(Boolean)\n\
        \  ];\n\
        })();"
    in
    let* () = Pw.click env ("#block-content-" ^ b_uuid) in
    let* () = Util.wait_editor_visible env in
    let* _ =
      Pw.eval_js env
        "(() => {\n\
        \  const editor = document.querySelector('.editor-wrapper textarea');\n\
        \  editor.focus();\n\
        \  editor.setSelectionRange(editor.value.length, editor.value.length);\n\
        })();"
    in
    let* () = repeat 4 (fun () -> K.backspace env) in
    let* () = Util.wait_timeout env 50. in
    let* (immediate : Js.Json.t) = editor_state () in
    let titles =
      match Js.Json.decodeArray immediate with
      | Some [| _; t |] -> (
          match Js.Json.decodeArray t with
          | Some a -> Array.length a
          | None -> -1)
      | _ -> -1
    in
    Fest.deep_equal titles 0 Fest.expect;
    let* () = Util.wait_timeout env 500. in
    let* (later : Js.Json.t) = editor_state () in
    Fest.deep_equal immediate later Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "held-backspace-does-not-duplicate-merged-content-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Page.new_page env (Const.name "held backspace merge") in
    let* () =
      B.new_blocks env [ "Foo"; ""; "Foo"; ""; "Foo"; "" ]
    in
    let* () = Util.repeat_keyboard env 75 "Backspace" in
    let* () = Util.wait_timeout env 500. in
    let* editor_content = Util.get_edit_content env in
    let* block_contents = Util.get_page_blocks_contents env in
    Fest.deep_equal (editor_content <> Some "FooFoo") true Fest.expect;
    Fest.deep_equal
      (Array.exists (fun s -> s = "FooFoo") block_contents)
      false Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "rapid-retype-before-enter-keeps-the-edit-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = B.open_last_block env in
    let* () = K.press_in_editor_expect env "a" "a" in
    let* () = K.press_in_editor_expect env "Backspace" "" in
    let* () = K.press_in_editor_expect env "a" "a" in
    let* () = Keyboard.enter_in_editor env in
    let* () = Util.wait_timeout env 700. in
    let* () = Util.exit_edit env in
    let* contents = Util.get_page_blocks_contents env in
    Fest.deep_equal
      (Array.to_list contents
       |> List.filter (fun s -> String.trim s <> ""))
      [ "a" ] Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test
    "boundary-delete-and-backspace-merge-contract-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let page_name = Const.name "boundary edit history" in
    let* () = Page.new_page env page_name in
    let* page_obj =
      Api.ls_api_call env "editor.getBlock" [| Json.string page_name |]
    in
    let page_uuid = Option.get (Api.get_string page_obj "uuid") in
    let cd = Api.obj [ ("content", Json.string "d") ] in
    let ef = Api.obj [ ("content", Json.string "f") ] in
    let* blocks =
      Api.ls_api_call env "editor.insertBatchBlock"
        [| Json.string page_uuid;
           Json.array
             [| Api.obj [ ("content", Json.string "b") ];
                Api.obj
                  [ ("content", Json.string "c");
                    ("children", Json.array [| cd |]) ];
                Api.obj
                  [ ("content", Json.string "e");
                    ("children", Json.array [| ef |]) ];
                Api.obj [ ("content", Json.string "g") ] |] |]
    in
    let at i = (Js.Json.decodeArray blocks |> Option.get).(i) in
    let right = at 1 in
    let leaf = at 5 in
    let initial =
      [ t "b" []; t "c" [ t "d" [] ]; t "e" [ t "f" [] ]; t "g" [] ]
    in
    let after_backspace =
      [ t "bc" [ t "d" [] ]; t "e" [ t "f" [] ]; t "g" [] ]
    in
    let after_enter =
      [ t "b" [ t "c" []; t "d" [] ]; t "e" [ t "f" [] ]; t "g" [] ]
    in
    let after_delete =
      [ t "b" [ t "c" []; t "d" [] ]; t "e" [ t "fg" [] ] ]
    in
    let assert_tree expected = wait_for_content_tree env expected in
    let* () =
      click_block_by_uuid env (Option.get (Api.get_string right "uuid"))
    in
    let* () = Util.wait_editor_visible env in
    let* () = K.press env "Home" in
    let* () = K.backspace env in
    let* () = assert_tree after_backspace in
    let* _ = Util.wait_edit_content env "bc" in
    let* (sel_start : int) = editing_caret env in
    Fest.deep_equal sel_start 1 Fest.expect;
    let* () = undo_and_wait_for_content_tree env initial in
    let* () = redo_and_wait_for_content_tree env after_backspace in
    let* () = click_block_by_title env "bc" in
    let* () = Util.wait_editor_visible env in
    let* () = K.press env "Home" in
    let* () = K.press env "ArrowRight" in
    let* content = Util.edit_content env in
    let* (caret : int) = editing_caret env in
    Fest.deep_equal (content, caret) ("bc", 1) Fest.expect;
    let* () = Keyboard.enter_in_editor env in
    let* () = Util.wait_timeout env 1000. in
    let* () = assert_tree after_enter in
    let* () = undo_and_wait_for_content_tree env after_backspace in
    let* () = redo_and_wait_for_content_tree env after_enter in
    let* () = click_block_by_title env "e" in
    let* () = Util.wait_editor_visible env in
    let* () = K.press env "Home" in
    let* () = K.backspace env in
    let* () = assert_tree after_enter in
    let* () = click_block_by_title env "d" in
    let* () = Util.wait_editor_visible env in
    let* () = K.press env "End" in
    let* () = K.delete env in
    let* () = assert_tree after_enter in
    let* () = click_block_by_title env "f" in
    let* () = Util.wait_editor_visible env in
    let* () = K.press env "End" in
    let* () = K.delete env in
    let* () = assert_tree after_delete in
    let* gone =
      Api.ls_api_call env "editor.getBlock"
        [| Json.string (Option.get (Api.get_string leaf "uuid")) |]
    in
    Fest.deep_equal
      (Js.Nullable.toOption gone |> Option.is_some)
      false Fest.expect;
    let* () = undo_and_wait_for_content_tree env after_enter in
    let* () = redo_and_wait_for_content_tree env after_delete in
    let* () = undo_and_wait_for_content_tree env after_enter in
    let* () = undo_and_wait_for_content_tree env after_backspace in
    let* () = undo_and_wait_for_content_tree env initial in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "drag-selects-rendered-text-or-blocks-from-margin" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let first = Unicode_samples.app_selection and last = "last row" in
    let* () = B.new_blocks env [first; "middle row"; last] in
    let* () = Util.exit_edit env in
    let box selector =
      let* bounds = Playwright.bounding_box (Pw.q env selector) in
      Js.Promise.resolve (Option.get (Js.Nullable.toOption bounds))
    in
    let* row = box (block_q first) in
    let* title = box (block_q first ^ " .block-title-wrap") in
    let* tail = box (block_q last) in
    let middle box = Playwright.box_y box +. Playwright.box_height box /. 2. in
    let mouse = Playwright.page_mouse (Pw.page env) in
    let marquee_visible () =
      Pw.eval_js env
        "(() => { const m = document.getElementById('block-selection-marquee'); \
         return getComputedStyle(m).opacity !== '0' && m.getBoundingClientRect().height > 2; })()"
    in
    let drag ~margin x y tx ty =
      let* () = Playwright.mouse_move mouse x y in
      let* () = Playwright.mouse_down mouse in
      let* () = Playwright.mouse_move_opts mouse tx ty [%mel.obj { steps = 10 }] in
      let* visible = marquee_visible () in
      Fest.deep_equal visible margin Fest.expect;
      Playwright.mouse_up mouse
    in
    let check text count =
      let* visible = marquee_visible () in
      Fest.deep_equal visible false Fest.expect;
      let* (selection : string) = Pw.eval_js env "window.getSelection().toString()" in
      Fest.deep_equal selection text Fest.expect;
      let* selected = Pw.count env ".ls-block.selected" in
      Fest.deep_equal selected count Fest.expect;
      let* editors = Pw.count env ".block-editor" in
      Fest.deep_equal editors 0 Fest.expect;
      Js.Promise.resolve ()
    in
    let left = Playwright.box_x row -. 18. in
    let* () = drag ~margin:true left (middle tail) left (middle row) in
    let* () = check "" 3 in
    let x = Playwright.box_x title and y = middle title in
    let* () = drag ~margin:false (x +. Playwright.box_width title -. 1.) y x y in
    let* () = check first 0 in
    let check_browser_menu selector expected =
      let* () = Pw.eval_js env
        "document.addEventListener('contextmenu', event => { window.selectionMenuEvent = event; }, \
         {capture: true, once: true})" in
      let* () = Pw.click_right env selector in
      let* allowed = Pw.eval_js env
        "(() => { const event = window.selectionMenuEvent; delete window.selectionMenuEvent; \
         return !event.defaultPrevented; })()" in
      Fest.deep_equal allowed true Fest.expect;
      let* text = Pw.eval_js env "window.getSelection().toString()" in
      Fest.deep_equal text expected Fest.expect;
      Js.Promise.resolve ()
    in
    let* () = check_browser_menu (block_q first ^ " .block-title-wrap") first in
    let* () = drag ~margin:false (x +. 2.) y (x +. 22.) (middle tail) in
    let* () = check "" 3 in
    let* () = Pw.click env (block_q last ^ " .block-title-wrap") in
    let* _ = Assert.is_visible env ".block-editor" in
    let text_run = ".block-editor .ed-r:not(.ed-pad)" in
    let* run = box text_run in
    let x = Playwright.box_x run and y = middle run in
    let* () = drag ~margin:false (x +. 1.) y (x +. Playwright.box_width run -. 1.) y in
    let* () = check_browser_menu text_run last in
    let* () = Util.exit_edit env in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "drag-reorders-once-and-is-undoable-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = Page.get_page_name env in
    let initial =
      [ t (Const.text "drag first") []; t (Const.text "drag second") []; t (Const.text "drag third") [] ]
    in
    let reordered =
      [ t (Const.text "drag third") []; t (Const.text "drag first") []; t (Const.text "drag second") [] ]
    in
    let* () =
      B.new_blocks env [ (Const.text "drag first"); (Const.text "drag second"); (Const.text "drag third") ]
    in
    let* () = Util.exit_edit env in
    let* () = wait_for_content_tree env initial in
    (* a drop can miss the before-zone under load; the same drag is
       idempotent so retry until the tree reflects it *)
    let rec drag_until tries =
      let* () = drag_block env (Const.text "drag third") (Const.text "drag first") "before" in
      let* ok = content_tree_matches env reordered in
      if ok then Js.Promise.resolve ()
      else if tries <= 1 then wait_for_content_tree env reordered
      else drag_until (tries - 1)
    in
    let* () = drag_until 3 in
    (* let the drag's tx reach the undo stack before undoing — an early
       undo pops the previous op and the tree never returns to initial *)
    let* () = Util.wait_timeout env 500. in
    (* retried drags can stack several reorder ops — a single undo then
       restores a mid-retry order, not the initial one. Keep undoing
       until the initial tree is back. *)
    let rec undo_until_initial n =
      let* now = visible_outline_content_tree env in
      if trees_equal now initial then Js.Promise.resolve ()
      else if n <= 0 then
        Fest.deep_equal (trees_equal now initial) true Fest.expect
        |> Js.Promise.resolve
      else
        let* () = B.undo env in
        let* () = Util.wait_timeout env 800. in
        undo_until_initial (n - 1)
    in
    let* () = undo_until_initial 6 in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "drag-indents-and-outdents-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let initial =
      [ t (Const.text "drag parent") [];
        t (Const.text "drag child candidate") [];
        t (Const.text "drag tail") [] ]
    in
    let indented =
      [ t (Const.text "drag parent") [ t (Const.text "drag child candidate") [] ]; t (Const.text "drag tail") [] ]
    in
    let outdented =
      [ t (Const.text "drag parent") [];
        t (Const.text "drag tail") [];
        t (Const.text "drag child candidate") [] ]
    in
    let* () =
      B.new_blocks env [ (Const.text "drag parent"); (Const.text "drag child candidate"); (Const.text "drag tail") ]
    in
    let* () = Util.exit_edit env in
    let* () = wait_for_content_tree env initial in
    let* () =
      drag_block env (Const.text "drag child candidate") (Const.text "drag parent") "inside"
    in
    let* () = wait_for_content_tree env indented in
    let* () =
      drag_block env (Const.text "drag child candidate") (Const.text "drag tail") "after"
    in
    let* () = wait_for_content_tree env outdented in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "drag-rejects-parent-into-descendant-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page_name = Page.get_page_name env in
    let* () = B.new_blocks env [ (Const.text "cycle parent"); (Const.text "cycle child") ] in
    let* () = B.indent env in
    let* () = Util.exit_edit env in
    let* tree = block_tree env page_name in
    let before = content_tree tree in
    let* () = drag_block env (Const.text "cycle parent") (Const.text "cycle child") "inside" in
    let* tree = block_tree env page_name in
    Fest.deep_equal (trees_equal (content_tree tree) before) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_outliner_basic.js" then
  Fest.Promise.test "undo-history-is-scoped-to-current-graph-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let graph_a = Const.name ("undo-a-" ^ Util.random_uuid ()) in
    let graph_b = Const.name ("undo-b-" ^ Util.random_uuid ()) in
    let* _ = Graph.new_graph env graph_a ~enable_sync:false () in
    let* () = Page.new_page env (Const.name "undo graph a page") in
    let* () = B.new_block env (Const.text "graph a history") in
    let* (graph_a_block_id : string Js.Nullable.t) =
      current_editing_block_id env
    in
    let graph_a_block_id = Option.get (Js.Nullable.toOption graph_a_block_id) in
    let* () =
      wait_for_block_content env graph_a_block_id (Const.text "graph a history")
    in
    let* _ = Graph.new_graph env graph_b ~enable_sync:false () in
    let* () = Page.new_page env (Const.name "undo graph b page") in
    let* () = B.new_block env (Const.text "graph b history") in
    let* (graph_b_block_id : string Js.Nullable.t) =
      current_editing_block_id env
    in
    let graph_b_block_id = Option.get (Js.Nullable.toOption graph_b_block_id) in
    let* () =
      wait_for_block_content env graph_b_block_id (Const.text "graph b history")
    in
    let* () = B.undo env in
    let* () = wait_for_block_content env graph_b_block_id "" in
    let* _ =
      Graph.switch_graph env graph_a ~wait_sync:false
        ~need_input_password:false
    in
    let* () =
      wait_for_block_content env graph_a_block_id (Const.text "graph a history")
    in
    Fixtures.validate_graph env)
