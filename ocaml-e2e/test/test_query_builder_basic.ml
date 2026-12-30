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
           ; Api.arr [| Api.obj [ "content", Api.str (Const.text "Example" ^ " #Task") ] |] |] in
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
  Fest.Promise.test "query-builder-add-to-nested-or-keeps-outer-filter" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Trees" |] in
      let blocks =
        Array.map (fun title -> Api.obj [ "content", Api.str title ])
          [| "Oak #Task"; "Elm #Task"; "Pine #Task"; "Birch #Task"; "Pine" |] in
      let* _ = Api.ls_api_call env "editor.insertBatchBlock"
          [| Api.get_raw page "uuid"; Api.arr blocks |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env {|(and (tags [[Task]]) (or "Oak" "Elm"))|} in
      let* () = Util.input_command env "query" in
      let rows = ".custom-query-results .ls-table-row" in
      let* () = E2e_assert.have_count env rows 2 in
      let actions = ".cp__query-builder .query-add-filter:has-text('Filter')" in
      let* () = E2e_assert.have_count env actions 2 in
      let nested = Playwright.locator_first (Pw.q env actions) in
      let* () = Playwright.locator_press nested "Space" in
      let* () = Pw.wait_for env ".query-builder-picker .cp__select-input:focus" in
      let* () = Keyboard.esc env in
      let* () = Pw.wait_for env (actions ^ ":focus") in
      let* () = Pw.wait_for_hidden env ".query-builder-picker" in
      let* () = Keyboard.enter env in
      let* () = click_query_option env "Full text search" in
      let* () = Pw.fill env "#query-builder-search" "Pine" in
      let* () = Keyboard.enter env in
      let check () =
        let* () = E2e_assert.have_count env rows 3 in
        E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:"Pine #Task" rows) in
      let* () = check () in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = check () in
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

let () =
  Fest.Promise.test "query-builder-displays-embedded-references-in-full-text" (fun () ->
    Fixtures.with_page_open (fun env ->
      let name = Const.name "Alex Chen" in
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str name |] in
      let ref_text = "@[[" ^ Option.get (Api.get_string page "uuid") ^ "]]" in
      let display = "@[[" ^ name ^ "]]" in
      let stored = ref_text ^ " " ^ display in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env "" in
      let* host = Util.wait_editing_uuid env in
      let* () = Util.input_command env "query" in
      let* () = Pw.click env ".cp__query-builder button[aria-label='Full text search']" in
      let input = "#query-builder-search:focus" in
      let* () = Pw.fill env input stored in
      let* () = Keyboard.enter env in
      let clause = ".cp__query-builder .query-clause" in
      let* () = Pw.wait_for env clause in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let* text = Util.get_text env clause in
      let repeated = display ^ " " ^ display in
      Fest.equal text repeated Fest.expect;
      let* label = Pw.attr env clause "aria-label" in
      Fest.equal label (Some ("Search: " ^ repeated)) Fest.expect;
      let* () = Pw.click env clause in
      let* value = Pw.input_value env input in
      Fest.equal value stored Fest.expect;
      let* () = Pw.fill env input ("from " ^ stored) in
      let* () = Keyboard.enter env in
      let check_saved text raw =
        let* _ = E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:text clause) in
        let* block = Api.ls_api_call env "editor.getBlock" [| Api.str (Option.get host) |] in
        let query = Api.get_raw (Api.get_raw block "properties") ":logseq.property/query" in
        Fest.equal (Api.get_string query "rawTitle") (Some (Js.Json.stringify (Js.Json.string raw))) Fest.expect;
        Js.Promise.resolve ()
      in
      let* () = check_saved ("from " ^ repeated) ("from " ^ stored) in
      let* () = Pw.click env clause in
      let* () = Pw.fill env input display in
      let* () = Keyboard.enter env in
      let* () = check_saved display display in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-edits-full-text-in-place" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env "" in
      let* () = Util.input_command env "query" in
      let* () =
        Pw.click env ".cp__query-builder button[aria-label='Full text search']"
      in
      let input = "#query-builder-search:focus" in
      let* () = Pw.fill env input "release" in
      let* () = Keyboard.enter env in
      let clause = ".cp__query-builder .query-clause" in
      let* () = Pw.click env clause in
      let* value = Pw.input_value env input in
      Fest.equal value "release" Fest.expect;
      let* () = Pw.fill env input "release draft" in
      let* () = Keyboard.esc env in
      let unchanged =
        Ls_locator.filter env ~has_text:"release" ~has_not_text:"release draft" clause
      in
      let* _ = E2e_assert.is_visible_l unchanged in
      let* () = Pw.click env clause in
      let* () = Pw.fill env input "release final" in
      let* () = Keyboard.enter env in
      let modified = Ls_locator.filter env ~has_text:"release final" clause in
      let* () = E2e_assert.have_count_l modified 1 in
      let* () = E2e_assert.have_count env clause 1 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let* () = E2e_assert.have_count_l modified 1 in
      let* () = E2e_assert.have_count env clause 1 in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-search-values-switch-group-and-remove" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = start_query_filter env in
      let search value =
        let* () = Pw.fill env ".query-builder-picker .cp__select-input:focus" value in
        let* () = Pw.wait_for env
            (Printf.sprintf ".query-builder-picker button[aria-label='%s']" value) in
        Keyboard.enter env in
      let* () = search "Todo" in
      let* () = Pw.click env ".query-clause[aria-label='Task: Todo']" in
      let* () = Pw.wait_for env ".query-builder-picker input[aria-label='Todo'][aria-checked=true]" in
      let* () = Keyboard.esc env in
      let* () = Pw.wait_for_hidden env ".query-builder-picker" in
      let* () = Pw.click env ".cp__query-builder .query-add-filter" in
      let* () = search "Urgent" in
      let* () = Pw.click env ".query-clause[aria-label=AND]" in
      let* () = Pw.click_l (Util.get_by_text env {js|OR · Match any|js} true) in
      let* () = Pw.wait_for env ".query-clause[aria-label=OR]" in
      let* () = Pw.click env ".cp__query-builder button[aria-label='Remove Task: Todo']" in
      let* () = E2e_assert.have_count env ".query-clause[aria-label='Task: Todo']" 0 in
      let* () = Pw.wait_for env ".query-clause[aria-label='Priority: Urgent']" in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-can-deselect-an-unavailable-status" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env {|(task "Retired")|} in
      let* () = Util.input_command env "query" in
      let* () = Pw.click env ".query-clause[aria-label='Task: Retired']" in
      let* () = click_query_option env "Retired" in
      let* () = click_query_option env "Doing" in
      let* () = Pw.click env ".cp__select-apply button" in
      let* () = Pw.wait_for env ".query-clause[aria-label='Task: Doing']" in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-sample-and-date-range-quick-presets" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = start_query_filter env in
      let* () = click_query_option env "Sample" in
      let input = "#query-builder-sample:focus" in
      let* () = Pw.wait_for env input in
      let* () = Pw.fill env input "0" in
      let* () = Keyboard.enter env in
      let* () = Pw.wait_for env input in
      let* () = E2e_assert.have_count env ".cp__query-builder .query-clause" 0 in
      let* () = Pw.fill env input "17" in
      let* () = Keyboard.enter env in
      let clause17 = ".cp__query-builder .query-clause[aria-label='Sample: 17']" in
      let* () = Pw.wait_for env clause17 in
      let* () = Pw.wait_for_hidden env ".query-builder-picker" in
      let* () = Pw.click env clause17 in
      let* () = Pw.wait_for env input in
      let* value = Pw.input_value env input in
      Fest.equal value "17" Fest.expect;
      let* () = Pw.click_l (Util.get_by_text env "50" true) in
      let clause50 = ".cp__query-builder .query-clause[aria-label='Sample: 50']" in
      let* () = Pw.wait_for env clause50 in
      let* () = E2e_assert.have_count env ".cp__query-builder .query-clause" 1 in
      let* () = Pw.click env ".cp__query-builder .query-add-filter" in
      let* () = click_query_option env "Date range" in
      let* () = Pw.click_l (Util.get_by_text env "Last 7 days" true) in
      let last_week =
        Ls_locator.filter env ~has_text:"Last 7 days" ".cp__query-builder .query-clause"
      in
      let* () = E2e_assert.have_count_l last_week 1 in
      let* () = E2e_assert.have_count env clause50 1 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let* () = E2e_assert.have_count_l last_week 1 in
      let* () = E2e_assert.have_count env clause50 1 in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-edits-empty-result-property-without-reselecting-field" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = start_query_filter env in
      let* () = click_query_option env "Property" in
      let* () = Pw.click_l (Util.get_by_text env "Show built-in properties" true) in
      let* () = click_query_option env "Status" in
      let* () = click_query_option env "Doing" in
      let clause = ".cp__query-builder .query-clause" in
      let* () = Pw.wait_for env (clause ^ "[aria-label='Status: Doing']") in
      let* () = Pw.wait_for_hidden env ".query-builder-picker" in
      let* () = Pw.click env clause in
      let* () = click_query_option env "Any value" in
      let* () = Pw.wait_for env (clause ^ "[aria-label='Status: Any value']") in
      let* () = E2e_assert.have_count env clause 1 in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-builder-edits-multi-value-clause-selections" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env {|(and (task ["Todo" "Doing"]) (priority [high urgent]))|} in
      let* () = Util.input_command env "query" in
      let clause label = Printf.sprintf ".query-clause[aria-label='%s']" label in
      let edit initial keep remove =
        let checked value =
          Pw.wait_for env (Printf.sprintf
            ".query-builder-picker input[aria-label='%s'][aria-checked=true]" value) in
        let* () = Pw.click env (clause initial) in
        let* () = checked keep in
        let* () = checked remove in
        let* () = click_query_option env remove in
        let* () = Pw.click env ".cp__select-apply button" in
        Pw.wait_for_hidden env ".query-builder-picker" in
      let check () =
        let* () = Pw.wait_for env (clause "Task: Todo") in
        Pw.wait_for env (clause "Priority: Urgent") in
      let* () = edit "Task: Todo | Doing" "Todo" "Doing" in
      let* () = edit "Priority: High | Urgent" "Urgent" "High" in
      let* () = check () in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click env ".ls-query-setting" in
      let* () = check () in
      Fixtures.validate_graph env))
