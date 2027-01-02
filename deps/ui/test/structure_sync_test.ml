module U = Unicode_samples

(* Focused regression checks for same-flush structural mirroring across
   independently mounted copies of one logical outline. These tests keep
   their Runtime/Editor_state substitutions local and synchronous. *)

open Test_check
module S = Editor_state
module A = Editor_actions

let uuid_titles blocks =
  List.map (fun (b : Model.block) -> Option.get b.Model.block_uuid, b.Model.block_title) blocks

let rec find_block uuid blocks =
  match blocks with
  | [] -> None
  | (b : Model.block) :: rest ->
      if b.block_uuid = Some uuid then Some b
      else match find_block uuid b.block_children with
        | Some _ as found -> found
        | None -> find_block uuid rest

let child_uuids (b : Model.block) =
  List.map (fun (child : Model.block) -> child.block_uuid) b.block_children

let with_runtime f =
  let old_page = !Runtime.current_page
  and old_journals = !Runtime.current_journals
  and old_send = !Runtime.app_send
  and old_flush = !Runtime.app_flush
  and old_sources = !S.extra_sources in
  let flushes = ref 0 in
  Runtime.app_flush := (fun () -> incr flushes);
  Runtime.app_send := (fun action ->
    match action with
    | Action.Page_loaded page -> Runtime.current_page := Some page; true
    | Action.Journals_spliced journals -> Runtime.current_journals := journals; true
    | _ -> true);
  S.extra_sources := [];
  Fun.protect
    ~finally:(fun () ->
      Runtime.current_page := old_page;
      Runtime.current_journals := old_journals;
      Runtime.app_send := old_send;
      Runtime.app_flush := old_flush;
      S.extra_sources := old_sources)
    (fun () -> f flushes)

let test_split_mirrors_sources_one_flush () =
  with_runtime (fun flushes ->
    let main_child = block "child" "child" in
    let main_root = block ~children:[ main_child ] "root" "root title" in
    let main_other = block "other" "other" in
    Runtime.current_page := Some (page [ main_root; main_other ]);
    Runtime.current_journals := [];

    let side_root = block ~children:[ block "child" "child" ] "root" "root title" in
    let side_other = block "other" "other" in
    let side_blocks = ref [ side_root; side_other ] in
    let unregister_page =
      S.register_block_source ~scope:"sidebar-page" ~kind:S.Outliner
        ~publish_blocks:(fun next -> side_blocks := next)
        (fun () -> !side_blocks)
    in

    let focus_root = block ~children:[ block "child" "child" ] "root" "root title" in
    let focus_blocks = ref [ focus_root ] in
    let unregister_focus =
      S.register_block_source ~scope:"sidebar-focus" ~kind:S.Outliner
        ~focused_root:"root"
        ~publish_blocks:(fun next -> focus_blocks := next)
        (fun () -> !focus_blocks)
    in

    let new_block = block "new" "" in
    A.optimistic_structure_edit (fun blocks ->
      Model.split_insert_blocks blocks ~uuid:"root" ~before:"root"
        ~new_block ~sibling:true);

    (match !Runtime.current_page with
     | Some published ->
         check "split mirrors the main page in the same structural pass"
           (uuid_titles published.Model.page_blocks
            = [ "root", "root"; "new", ""; "other", "other" ]);
         check "split keeps unrelated main rows physically intact"
           (List.nth published.Model.page_blocks 2 == main_other)
     | None -> check "split publishes the main page" false);
    check "split mirrors a page-like sidebar copy"
      (uuid_titles !side_blocks
       = [ "root", "root"; "new", ""; "other", "other" ]);
    check "split keeps unrelated sidebar rows physically intact"
      (List.nth !side_blocks 2 == side_other);
    check "a focused copy receives the root edit but not its page sibling"
      (List.length !focus_blocks = 1
       && (match !focus_blocks with
           | [root] ->
               root.Model.block_title = "root"
               && find_block "new" [ root ] = None
               && child_uuids root = [ Some "child" ]
           | _ -> false));
    check "structural fanout coalesces publication into one flush" (!flushes = 1);
    unregister_page ();
    unregister_focus ())

let test_indent_mirrors_inside_focused_root () =
  with_runtime (fun flushes ->
    let main_a = block "a" "a" and main_b = block "b" "b" in
    let main_root = block ~children:[ main_a; main_b ] "root" "root" in
    Runtime.current_page := Some (page [ main_root ]);
    Runtime.current_journals := [];

    let focus_a = block "a" "a" and focus_b = block "b" "b" in
    let focus_root = block ~children:[ focus_a; focus_b ] "root" "root" in
    let focus_blocks = ref [ focus_root ] in
    let unregister_focus =
      S.register_block_source ~scope:"focused-view" ~kind:S.Outliner
        ~focused_root:"root"
        ~publish_blocks:(fun next -> focus_blocks := next)
        (fun () -> !focus_blocks)
    in

    A.optimistic_structure_edit (fun blocks -> Model.indent_in_blocks blocks [ "b" ]);

    let indented root =
      match find_block "root" [ root ] with
      | Some parent -> (
          match parent.Model.block_children with
          | [a] -> child_uuids a = [ Some "b" ]
          | _ -> false)
      | None -> false
    in
    (match !Runtime.current_page with
     | Some published ->
         check "indent mirrors inside the main copy"
           (match published.Model.page_blocks with
            | [root] -> indented root
            | _ -> false)
     | None -> check "indent publishes the main page" false);
    check "indent mirrors inside a focused copy"
      (match !focus_blocks with
       | [root] -> indented root
       | _ -> false);
    check "indent fanout coalesces publication into one flush" (!flushes = 1);
    unregister_focus ())

let test_delete_mirrors_sources () =
  with_runtime (fun flushes ->
    let main_child = block "child" "child" in
    let main_root = block ~children:[ main_child ] "root" "root" in
    Runtime.current_page := Some (page [ main_root ]);
    Runtime.current_journals := [];

    let focus_root = block ~children:[ block "child" "child" ] "root" "root" in
    let focus_blocks = ref [ focus_root ] in
    let unregister_focus =
      S.register_block_source ~scope:"reference-row" ~kind:S.Outliner
        ~focused_root:"root"
        ~publish_blocks:(fun next -> focus_blocks := next)
        (fun () -> !focus_blocks)
    in

    A.optimistic_structure_edit (fun blocks -> Model.delete_in_blocks blocks "child");

    (match !Runtime.current_page with
     | Some published ->
         check "delete mirrors inside the main copy"
           (find_block "child" published.Model.page_blocks = None)
     | None -> check "delete publishes the main page" false);
    check "delete mirrors inside a focused reference copy"
      (find_block "child" !focus_blocks = None
       && List.length !focus_blocks = 1);
    check "delete fanout coalesces publication into one flush" (!flushes = 1);
    unregister_focus ())

let test_embed_splices (left, right) =
  with_runtime (fun flushes ->
    let root = block ~children:[block "leaf" (left ^ right)] "root" "Root" in
    let link id = {(block id "") with Model.block_link = Some 42;
      block_embed_children = [root]} in
    let unrelated = block "other" "Other" in
    Runtime.current_page := Some (page [link "a"; unrelated; root; link "b"]);
    let copies expected =
      match (Option.get !Runtime.current_page).Model.page_blocks with
      | [a; other; source; b] ->
          other == unrelated && List.for_all (fun row ->
            uuid_titles row.Model.block_children = expected)
            [S.rendered_block ~scope:"main" a; source; S.rendered_block ~scope:"main" b]
      | _ -> false in
    A.optimistic_structure_edit (fun blocks -> Model.split_insert_blocks blocks
      ~uuid:"leaf" ~before:left ~new_block:(block "split" right) ~sibling:true);
    check "A split appears in both embeds and the source before worker refresh"
      (!flushes = 1 && copies ["leaf",left; "split",right]);
    A.optimistic_structure_edit (fun blocks -> Model.delete_in_blocks blocks "split");
    check "A deletion appears in both embeds and the source before worker refresh"
      (!flushes = 2 && copies ["leaf",left]);
    A.optimistic_structure_edit (fun blocks -> Model.split_insert_blocks blocks
      ~uuid:"root" ~before:"Root" ~new_block:(block "outside" "") ~sibling:true);
    check "A sibling of the source never becomes an extra embed root"
      (match (Option.get !Runtime.current_page).Model.page_blocks with
       | [a; _; _; sibling; b] ->
           Model.block_has_uuid "outside" sibling &&
           List.for_all (fun link -> List.length link.Model.block_embed_children = 1) [a;b]
       | _ -> false))

let run () =
  test_embed_splices ("Le", "af");
  List.iter (fun left -> test_embed_splices (left, (U.rare_nfd ^ U.woman_technologist))) unicode_texts;
  test_split_mirrors_sources_one_flush ();
  test_indent_mirrors_inside_focused_root ();
  test_delete_mirrors_sources ()
