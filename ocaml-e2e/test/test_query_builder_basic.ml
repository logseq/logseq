(** Port of query_builder_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let status_choices =
  [ "Backlog"; "Todo"; "Doing"; "In Review"; "Done"; "Canceled" ]

let priority_choices = [ "Low"; "Medium"; "High"; "Urgent" ]

let start_query_filter env =
  let* () = Block.new_block env "" in
  let* () = Util.input_command env "query" in
  let* () = Pw.wait_for env ".cp__query-builder" in
  let* () =
    Pw.click_l (Util.query_last env ".cp__query-builder .query-add-filter")
  in
  Pw.wait_for env ".query-builder-picker .cp__select-input"

let choose_select_item env label =
  let input = ".query-builder-picker .cp__select-input:visible" in
  let* () = E2e_assert.have_count env input 1 in
  let* () = Pw.click env input in
  let* () = Util.input env label in
  Pw.click_l
    (Ls_locator.filter env ~has_text:label
       ".cp__select-results .ls-view-select-option")

let click_query_option env label =
  Pw.click env (Printf.sprintf ".query-builder-picker .ls-view-select-option[aria-label='%s']" label)

let select_choice_texts env =
  let* texts =
    Playwright.all_text_contents
      (Pw.q env ".query-builder-picker .cp__select-results .ls-view-select-option")
  in
  Js.Promise.resolve
    (texts |> Array.to_list
    |> List.map String.trim
    |> List.filter (fun s -> s <> ""))

let assert_select_choices env expected =
  let* () =
    Pw.wait_for_l
      (Ls_locator.filter env
         ~has_text:(List.hd expected)
         ".query-builder-picker .cp__select-results .ls-view-select-option")
  in
  let* texts = select_choice_texts env in
  List.iter
    (fun choice ->
      Fest.equal (List.mem choice texts) true Fest.expect)
    expected;
  Keyboard.esc env

let () =
  Fest.Promise.test "query-builder-task-filter-shows-all-status-choices-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = start_query_filter env in
    let* () = choose_select_item env "Task" in
    let* () = assert_select_choices env status_choices in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test
    "query-builder-priority-filter-shows-all-priority-choices-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = start_query_filter env in
    let* () = choose_select_item env "Priority" in
    let* () = assert_select_choices env priority_choices in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test
    "query-builder-property-filter-shows-all-status-choices-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = start_query_filter env in
    let* () = choose_select_item env "Property" in
    let* () = Pw.wait_for env ".query-builder-picker" in
    let* () =
      Pw.click_l (Util.get_by_text env "Show built-in properties" true)
    in
    let* () =
      Pw.wait_for_l
        (Ls_locator.filter env ~has_text:"Status"
           ".cp__select-results .ls-view-select-option")
    in
    let* () = Pw.click env ".query-builder-picker .ls-view-select-option[aria-label=Status]" in
    let* () = assert_select_choices env status_choices in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "query-builder-task-tag-shows-title-not-uuid-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = start_query_filter env in
    let* () = choose_select_item env "Tags" in
    let* () = choose_select_item env "Task" in
    let* () = Pw.wait_for env ".cp__query-builder .query-clause" in
    let* clause = Util.get_text env ".cp__query-builder .query-clause" in
    let contains s sub =
      let ls = String.length s and lsub = String.length sub in
      let rec go i =
        if i + lsub > ls then false
        else if String.sub s i lsub = sub then true
        else go (i + 1)
      in
      lsub = 0 || go 0
    in
    Fest.equal (contains clause "Task") true Fest.expect;
    let uuid_re =
      Js.Re.fromStringWithFlags
        ~flags:"i"
        "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    in
    Fest.equal (Js.Re.test ~str:clause uuid_re) false Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "query-settings-open-while-collapsed-after-reload-test" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* source = Api.ls_api_call env "editor.createPage" [| Api.str "Query settings tasks" |] in
      let* _ = Api.ls_api_call env "editor.insertBatchBlock"
          [| Api.str (Option.get (Api.get_string source "uuid"))
           ; Api.arr [| Api.obj [ "content", Api.str "Example #Task" ] |] |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env "(tags [[Task]])" in
      let* host_uuid = Util.wait_editing_uuid env in
      let* () = Util.input_command env "query" in
      let rows = ".custom-query-results .ls-table-row" in
      let* () = E2e_assert.have_count env rows 1 in
      let* _ = Api.ls_api_call env "editor.updateBlock"
          [| Api.str (Option.get host_uuid); Api.str "Tasks I created" |] in
      let* _ = E2e_assert.is_visible env ".ls-block[data-block-title='Tasks I created']" in
      let control = ".ls-block:has(.ls-query-setting) .block-control-wrap .block-control" in
      let* () = Pw.click env control in
      let* () = E2e_assert.have_count env ".custom-query-results" 0 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let clause = ".cp__query-builder .query-clause" in
      let* _ = E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:"#Task" clause) in
      let* () = E2e_assert.have_count env ".custom-query-results" 0 in
      let* () = Pw.click env "button[aria-label='Edit query source']" in
      let* _ = E2e_assert.is_visible env "pre.CodeMirror-line" in
      let* () = Pw.click env "button[aria-label='Show query builder']" in
      let* _ = E2e_assert.is_visible env clause in
      let* () = Pw.click env control in
      let* () = E2e_assert.have_count env rows 1 in
      let* _, builder_y = Util.bounding_xy_l (Pw.q env ".cp__query-builder") in
      let* _, results_y = Util.bounding_xy_l (Pw.q env ".custom-query-results") in
      Fest.equal (builder_y < results_y) true Fest.expect;
      let* () = Pw.click env ".ls-query-setting" in
      let* () = Pw.wait_for_hidden env ".cp__query-builder" in
      let* () = E2e_assert.have_count env rows 1 in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-literal-hash-survives-reload" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Api.ls_api_call env "editor.createPage" [| Api.str "Example" |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = start_query_filter env in
      let* () = choose_select_item env "Full text search" in
      let literal = {|ticket #123 "[[Example]]"|} in
      let* () = Pw.fill env "#query-builder-search" literal in
      let* () = Keyboard.enter env in
      let clause = Ls_locator.filter env ~has_text:literal ".cp__query-builder .query-clause" in
      let* _ = E2e_assert.is_visible_l clause in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let* _ = E2e_assert.is_visible_l clause in
      let* () = Pw.click_l (Util.query_last env ".cp__query-builder .query-add-filter") in
      let* () = click_query_option env "Page reference" in
      let* () = click_query_option env "Example" in
      let matches = Ls_locator.filter env ~has_text:"[[Example]]" ".cp__query-builder .query-clause" in
      let* () = E2e_assert.have_count_l matches 2 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let* () = E2e_assert.have_count_l matches 2 in
      let* _ = E2e_assert.is_visible_l clause in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-unknown-property-ending-in-slash" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env {|(property "foo/" bar)|} in
      let* () = Util.input_command env "query" in
      let* _ = E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"foo/" ".cp__query-builder .query-clause") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-page-limit-applies-after-search" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Picker pages" |] in
      let names = List.init 125 (fun i -> Printf.sprintf "[[Picker control %03d]]" i) in
      let* _ = Api.ls_api_call env "editor.insertBlock"
        [| Api.get_raw page "uuid"; Api.str (String.concat " " names) |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = start_query_filter env in
      let* () = click_query_option env "Page reference" in
      let* () = E2e_assert.have_count env ".query-builder-picker .ls-view-select-option" 100 in
      let* shown = select_choice_texts env in
      let target = List.init 125 (fun i -> Printf.sprintf "Picker control %03d" i)
        |> List.find (fun title -> not (List.mem title shown)) in
      let* () = choose_select_item env target in
      let* _ = E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:target ".cp__query-builder .query-clause") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-number-choice-matches-after-reload" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Scores" |] in
      let* _ = Api.ls_api_call env "editor.upsertProperty"
        [| Api.str "ReviewScore"; Api.obj ["type", Api.str "number"] |] in
      let* block = Api.ls_api_call env "editor.insertBlock"
        [| Api.get_raw page "uuid"; Api.str "Scored row";
           Api.obj ["properties", Api.obj ["ReviewScore", Api.num 5.]] |] in
      let* value = Api.ls_api_call env "editor.getBlockProperty"
        [| Api.get_raw block "uuid"; Api.str "ReviewScore" |] in
      let* _ = Api.ls_api_call env "editor.addPropertyValueChoices"
        [| Api.str "ReviewScore"; Api.arr [| Api.get_raw value "uuid" |] |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = start_query_filter env in
      let* () = click_query_option env "Property" in
      let* () = click_query_option env "ReviewScore" in
      let* () = click_query_option env "5" in
      let check () =
        let rows = ".custom-query-results .ls-table-row" in
        let* () = E2e_assert.have_count env rows 1 in
        E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:"Scored row" rows) in
      let* _ = check () in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = check () in
      Fixtures.validate_graph env))
