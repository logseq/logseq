(** Port of query_results_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let edit_query env query =
  let editor = ".ui-fenced-code-editor .cm-content" in
  let* has_cm = Pw.visible env editor in
  let* () =
    if not has_cm then Pw.click env ".ls-query-setting"
    else Js.Promise.resolve ()
  in
  let* () = Pw.click_l (Playwright.locator_first (Pw.q env editor)) in
  let* () = Keyboard.press env "ControlOrMeta+a" in
  let* () = Util.input env query in
  Keyboard.esc env

let create_query env query =
  let* () = Block.new_block env "" in
  let* () = Util.input_command env "advanced query" in
  edit_query env query

let journal_query a b =
  Printf.sprintf
    "{:title \"Journals - last 3 days\", :query [:find (pull ?p \
     [:block/journal-day]) :in $ ?start ?end :where [?p :block/journal-day ?d] \
     [(>= ?d ?start)] [(<= ?d ?end)]], :inputs [%s %s]}"
    a b

let journal_dates = [ "2020-01-01"; "2020-01-02"; "2020-01-03" ]

let seed_journals env =
  let rec go acc = function
    | [] -> Js.Promise.resolve (List.rev acc)
    | d :: rest ->
        let* j =
          Api.ls_api_call env "editor.createJournalPage"
            [| Api.str (d ^ "T12:00:00") |]
        in
        go (j :: acc) rest
  in
  go [] journal_dates

let journal_title j = Option.value ~default:"" (Api.get_string j "title")

let select_view env view =
  let* () = Pw.click env ".custom-query-results button[aria-label='View Type']" in
  Pw.click_l (Pw.get_by_role env ~name:view "button")

let assert_query_count env n =
  (* live queries recompute on the worker; give the count a window *)
  Js.Promise.catch
    (fun e ->
       let* dump =
         Pw.eval_js env
           "(() => { const r = document.querySelector('.custom-query-results'); const b = document.querySelector('.cp__query-builder'); return JSON.stringify({results: r ? r.textContent.slice(0,200) : 'no-results', builder: b ? b.textContent.replace(/\\s+/g,' ').slice(0,200) : 'no-builder', clauses: [...document.querySelectorAll('.cp__query-builder .query-clause')].map(c => c.textContent.slice(0,60))}) })()"
       in
       let* () = Js.Promise.resolve (Js.log2 "query-results-dump" dump) in
       Playwright.throw_error e)
    (E2e_assert.is_visible_l ~timeout:60000.
       (Ls_locator.filter env
          ~has_text:(Printf.sprintf "Live query (%d)" n)
          ".custom-query-results"))

let row_with env text =
  Ls_locator.filter env ~has_text:text
    ".custom-query-results .ls-table-row"

let block_with env text =
  Ls_locator.filter env ~has_text:text
    ".custom-query-results .ls-block"

let header_with env text =
  Ls_locator.filter env ~has_text:text
    ".custom-query-results .ls-table-header-cell"

let scalar_with env text =
  Ls_locator.filter env ~has_text:text
    ".custom-query-results"

let () =
  Fest.Promise.test "partial-journal-query-table-list-and-reload-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* journals = seed_journals env in
    let* () = create_query env (journal_query "20200101" "20200103") in
    let* _ = assert_query_count env 3 in
    let* () = select_view env "Table View" in
    let* () =
      List.fold_left
        (fun p j ->
          let* () = p in
          let* _ = E2e_assert.is_visible_l (row_with env (journal_title j)) in
          Js.Promise.resolve ())
        (Js.Promise.resolve ()) journals
    in
    let* () = select_view env "List View" in
    let* _ =
      E2e_assert.is_visible env
        ".custom-query-results button[aria-label='View Type'] [data-name='app:list']"
    in
    let* () =
      List.fold_left
        (fun p j ->
          let* () = p in
          let* _ =
            E2e_assert.is_visible_l (block_with env (journal_title j))
          in
          Js.Promise.resolve ())
        (Js.Promise.resolve ()) journals
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible ~timeout:30000. env
        ".custom-query-results button[aria-label='View Type'] [data-name='app:list']"
    in
    let* () =
      List.fold_left
        (fun p j ->
          let* () = p in
          let* _ =
            E2e_assert.is_visible_l (block_with env (journal_title j))
          in
          Js.Promise.resolve ())
        (Js.Promise.resolve ()) journals
    in
    let* () = select_view env "Table View" in
    let* _ = assert_query_count env 3 in
    let* () =
      List.fold_left
        (fun p j ->
          let* () = p in
          let* _ = E2e_assert.is_visible_l (row_with env (journal_title j)) in
          Js.Promise.resolve ())
        (Js.Promise.resolve ()) journals
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "partial-query-edit-empty-and-live-update-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _journals = seed_journals env in
    let* () = create_query env (journal_query "20200101" "20200103") in
    let* _ = assert_query_count env 3 in
    (* editing the query updates its result set *)
    let* () = edit_query env (journal_query "20200102" "20200103") in
    let* _ = assert_query_count env 2 in
    (* empty results recover when matching data is added *)
    let* () = edit_query env (journal_query "20200104" "20200104") in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"No matched result"
           ".custom-query-results")
    in
    let* journal =
      Api.ls_api_call env "editor.createJournalPage"
        [| Api.str "2020-01-04T12:00:00" |]
    in
    let* _ = assert_query_count env 1 in
    let* () = select_view env "Table View" in
    let* _ =
      E2e_assert.is_visible_l (row_with env (journal_title journal))
    in
    let* _ =
      Api.ls_api_call env "editor.deletePage"
        [| Api.str
             (Option.value ~default:"" (Api.get_string journal "name")) |]
    in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"No matched result"
           ".custom-query-results")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "scalar-and-multiple-column-query-results-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _journals = seed_journals env in
    let* () =
      create_query env
        "{:query [:find ?day :where [?p :block/journal-day ?day] [(= ?day \
         20200101)]]}"
    in
    let* _ = E2e_assert.is_visible_l (scalar_with env "20200101") in
    let* () =
      E2e_assert.have_count env ".custom-query-results [id^='vtype-']" 0
    in
    let* () =
      edit_query env
        "{:query [:find ?day (pull ?p [:block/journal-day]) :where [?p \
         :block/journal-day ?day] [(= ?day 20200101)]]}"
    in
    let* _ =
      E2e_assert.is_visible_l (scalar_with env ":block/journal-day")
    in
    let* () =
      E2e_assert.have_count env ".custom-query-results [id^='vtype-']" 0
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "partial-query-result-transform-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* journals = seed_journals env in
    let* () =
      create_query env
        "{:query [:find (pull ?p [:block/journal-day]) :where [?p \
         :block/journal-day ?day] [(<= 20200101 ?day 20200103)]] \
         :result-transform (fn [rows] (letfn [(keep-day? [row] \
         (= 20200102 (:block/journal-day row)))] \
         (into [] (filter keep-day?) rows)))}"
    in
    let* _ = assert_query_count env 1 in
    let* () = select_view env "Table View" in
    let* () =
      E2e_assert.have_count env ".custom-query-results .ls-table-row" 1
    in
    let* _ = E2e_assert.is_visible_l (row_with env (journal_title (List.nth journals 1))) in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "query-set-literals-do-not-create-tags-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _journals = seed_journals env in
    let is_nullish : 'a -> bool = [%raw "v => v == null"] in
    let* tag0 =
      Api.ls_api_call env "editor.getTag" [| Api.str "{" |]
    in
    Fest.equal (is_nullish tag0) true Fest.expect;
    let* () =
      create_query env
        "{:query [:find (pull ?p [:block/journal-day]) :where [?p \
         :block/journal-day ?day] [(contains? #{ 20200101 20200102} ?day)]]}"
    in
    let* tag1 =
      Api.ls_api_call env "editor.getTag" [| Api.str "{" |]
    in
    Fest.equal (is_nullish tag1) true Fest.expect;
    let* _ = E2e_assert.is_visible env ".CodeMirror" in
    let* _ = assert_query_count env 2 in
    let* () =
      edit_query env
        "{:query [:find (pull ?p [:block/journal-day]) :where [?p \
         :block/journal-day ?day] [(contains? #{20200103} ?day)]]}"
    in
    let* _ = assert_query_count env 1 in
    let* tag2 =
      Api.ls_api_call env "editor.getTag" [| Api.str "{" |]
    in
    let* tag3 =
      Api.ls_api_call env "editor.getTag" [| Api.str "{20200103" |]
    in
    Fest.equal (is_nullish tag2) true Fest.expect;
    Fest.equal (is_nullish tag3) true Fest.expect;
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = assert_query_count env 1 in
    let* tag4 =
      Api.ls_api_call env "editor.getTag" [| Api.str "{" |]
    in
    let* tag5 =
      Api.ls_api_call env "editor.getTag" [| Api.str "{20200103" |]
    in
    Fest.equal (is_nullish tag4) true Fest.expect;
    Fest.equal (is_nullish tag5) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "partial-query-uses-requested-columns-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _journals = seed_journals env in
    let* () =
      create_query env
        "{:query [:find (pull ?p [:block/title :block/created-at]) :where [?p \
         :block/journal-day 20200101]]}"
    in
    let* _ = assert_query_count env 1 in
    let* () = select_view env "Table View" in
    let* _ =
      E2e_assert.is_visible_l (header_with env "Created At")
    in
    let* () =
      E2e_assert.have_count_l (header_with env "Updated At") 0
    in
    let* () =
      edit_query env
        "{:query [:find (pull ?p [:block/title :block/updated-at]) :where [?p \
         :block/journal-day 20200101]]}"
    in
    let* _ =
      E2e_assert.is_visible_l (header_with env "Updated At")
    in
    let* () =
      E2e_assert.have_count_l (header_with env "Created At") 0
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "simple-query-builder-views-and-live-results-test"
    (fun () ->
    let* env = env in
    let reference = Const.name "simple-query-ux-reference" in
    let empty_reference = Const.name "simple-query-ux-empty-reference" in
    let* _ =
      Api.ls_api_call env "editor.createPage"
        [| Api.str empty_reference |]
    in
    let* _ = E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:empty_reference "[data-testid='page title']") in
    let* () = Fixtures.new_logseq_page env in
    let seed_title = "[[" ^ reference ^ "]] query seed" in
    let candidate_title = Const.name "Simple query candidate" in
    let* () =
      Block.new_blocks env [ seed_title; candidate_title; "" ]
    in
    let* candidate_uuid =
      Playwright.get_attribute
        (Pw.q env
           (Printf.sprintf ".ls-block[data-block-title='%s']" candidate_title))
        "data-blockid"
    in
    let candidate_uuid = Option.value ~default:"" candidate_uuid in
    let* () = Util.input_command env "query" in
    let add_reference name =
      let* () = Pw.click env ".cp__query-builder .query-add-filter" in
      let* () = Pw.click env ".query-builder-picker .ls-view-select-option[aria-label='Page reference']" in
      Pw.click_l (Ls_locator.filter env ~has_text:name ".query-builder-picker .ls-view-select-option")
    in
    let* () = add_reference reference in
    let* _ = assert_query_count env 1 in
    let* () = select_view env "Table View" in
    let* _ =
      E2e_assert.is_visible_l (row_with env "query seed")
    in
    let* _ =
      Api.ls_api_call env "editor.updateBlock"
        [| Api.str candidate_uuid;
           Api.str ("[[" ^ reference ^ "]] " ^ candidate_title) |]
    in
    let* _ = assert_query_count env 2 in
    let* _ =
      E2e_assert.is_visible_l (row_with env candidate_title)
    in
    let* () = select_view env "List View" in
    let* _ =
      E2e_assert.is_visible_l (block_with env candidate_title)
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible ~timeout:30000. env
        ".custom-query-results button[aria-label='View Type'] [data-name='app:list']"
    in
    let* _ =
      E2e_assert.is_visible_l (block_with env candidate_title)
    in
    let* _ =
      Api.ls_api_call env "editor.updateBlock"
        [| Api.str candidate_uuid; Api.str candidate_title |]
    in
    let* () =
      E2e_assert.have_count_l (block_with env candidate_title) 0
    in
    let* () = select_view env "Table View" in
    let* _ = assert_query_count env 1 in
    (* editing a simple query can produce an empty result and recover live *)
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:reference
           ".cp__query-builder .query-clause")
    in
    let* () = Pw.click_l
        (Ls_locator.filter env ~has_text:empty_reference
           ".query-builder-picker .ls-view-select-option") in
    let* () = E2e_assert.have_count env ".cp__query-builder .query-clause" 1 in
    let* _ = assert_query_count env 0 in
    let* () =
      E2e_assert.have_count env ".custom-query-results .ls-table-row" 0
    in
    let* _ =
      Api.ls_api_call env "editor.updateBlock"
        [| Api.str candidate_uuid;
           Api.str ("[[" ^ empty_reference ^ "]] " ^ candidate_title) |]
    in
    let* _ = assert_query_count env 1 in
    let* _ =
      E2e_assert.is_visible_l (row_with env candidate_title)
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:empty_reference
           ".cp__query-builder .query-clause")
    in
    let* _ = assert_query_count env 1 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "advanced-query-relative-journal-inputs-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* (dates : string array) =
      Pw.eval_js env
        "(() => { const f = n => new Date(Date.now() - n * 864e5).toISOString().slice(0,10); return [f(0), f(1), f(2)]; })()"
    in
    let* journals =
      let rec go acc = function
        | [] -> Js.Promise.resolve (List.rev acc)
        | d :: rest ->
            let* j =
              Api.ls_api_call env "editor.createJournalPage"
                [| Api.str (d ^ "T12:00:00") |]
            in
            go (j :: acc) rest
      in
      go [] (Array.to_list dates)
    in
    let* () = create_query env (journal_query ":-2d" ":today") in
    let* _ = assert_query_count env 3 in
    let* () = select_view env "Table View" in
    let* () =
      List.fold_left
        (fun p j ->
          let* () = p in
          let* _ = E2e_assert.is_visible_l (row_with env (journal_title j)) in
          Js.Promise.resolve ())
        (Js.Promise.resolve ()) journals
    in
    Fixtures.validate_graph env)

(* Reject an intermediate empty table or a second displacement of the
   references below the query, even when the final geometry is correct. *)
let check_query_fold env ~expand =
  let* _ = Pw.eval_js env {|
    (() => {
      const samples = window.queryFoldSamples = [];
      const sample = () => {
        const query = document.querySelector('.custom-query-results');
        const refs = document.querySelector('.references');
        samples.push([query?.getBoundingClientRect().height ?? null,
                      query?.querySelectorAll('.ls-table-row').length ?? 0,
                      refs?.getBoundingClientRect().top ?? null]);
        if (window.queryFoldSamples === samples) requestAnimationFrame(sample);
      };
      sample();
    })()
  |} in
  let* () = Pw.click env ".ls-block:has(.ls-query-setting) .block-control-wrap .block-control" in
  let* () = E2e_assert.have_count env ".custom-query-results .ls-table-row" (if expand then 28 else 0) in
  let* _ = Pw.eval_js env {|
    (async () => {
      for (let i = 0; i < 4; i++) await new Promise(requestAnimationFrame);
      const samples = window.queryFoldSamples;
      delete window.queryFoldSamples;
      const positions = new Set(samples.map(([, , y]) => y));
      if (positions.size !== 2 || positions.has(null) ||
          samples.some(([height, rows]) => height !== null && (!height || rows !== 28)))
        throw new Error('Unstable query layout ' + JSON.stringify(samples));
    })()
  |} in
  Js.Promise.resolve ()

let () =
  Fest.Promise.test "query-fold-expand-keeps-cached-layout-stable-test" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* journal = Api.ls_api_call env "editor.getTodayPage" [||] in
      let uuid = Option.get (Api.get_string journal "uuid") in
      let title = Option.get (Api.get_string journal "title") in
      let* source = Api.ls_api_call env "editor.createPage" [| Api.str "Query tasks" |] in
      let task i = Api.obj ["content", Api.str (Printf.sprintf "Example %d #Task [[%s]]" i title)] in
      let* _ = Api.ls_api_call env "editor.insertBatchBlock"
          [| Api.str (Option.get (Api.get_string source "uuid")); Api.arr (Array.init 28 task) |] in
      let* () = Pw.eval_js_arg env "uuid => { location.hash = '#/page/' + uuid; }" uuid in
      let* _ = E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:title "[data-testid='page title']") in
      let* () = Block.new_block env "(tags [[Task]])" in
      let* () = Util.input_command env "query" in
      let* _ = assert_query_count env 28 in
      let* _ = E2e_assert.is_visible env ".references" in
      let* () = check_query_fold env ~expand:false in
      let* () = check_query_fold env ~expand:true in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "advanced-query-uuid-survives-reload" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Query source" |] in
      let* block = Api.ls_api_call env "editor.insertBlock"
        [| Api.get_raw page "uuid"; Api.str "Known UUID result" |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = create_query env (Printf.sprintf
        {|{:query [:find (pull ?b [*]) :where [?b :block/uuid #uuid "%s"]]}|}
        (Option.get (Api.get_string block "uuid"))) in
      let* _ = assert_query_count env 1 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = E2e_assert.is_visible_l (scalar_with env "Live query (1)") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "query-view-menus-open-in-their-pane" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* page = Api.ls_api_call env "editor.getCurrentPage" [||] in
      let* () = Block.new_blocks env ["Review #Task"; "(tags [[Task]])"] in
      let* () = Util.input_command env "query" in
      let* () = assert_query_count env 1 in
      let* { Panes.side; main = _ } =
        Panes.open_beside env (Option.get (Api.get_uuid page ())) in
      let open_menu label item =
        let button = Pw.q env (Printf.sprintf
          "%s.custom-query-results button[aria-label='%s']" side label) in
        let* () = Pw.click_l button in
        let* () = E2e_assert.is_visible_l item in
        let bounds loc =
          let* box = Playwright.bounding_box loc in
          let box = Option.get (Js.Nullable.toOption box) in
          let x = Playwright.box_x box in
          Js.Promise.resolve (x, x +. Playwright.box_width box)
        in
        let* left, right = bounds button in
        let* start, finish = bounds item in
        Fest.equal (start < right && finish > left) true Fest.expect;
        Js.Promise.resolve ()
      in
      let check_fields label =
        let item = Pw.get_by_role env ~name:label "menuitem" in
        let* () = open_menu "Show more" item in
        let* () = Pw.hover_l item in
        let* () = E2e_assert.is_visible_l (Pw.get_by_role env ~name:"Created At" "menuitemcheckbox") in
        Util.double_esc env
      in
      let* () = check_fields "Columns visibility" in
      let gallery = Pw.get_by_role env ~name:"Gallery View" "button" in
      let* () = open_menu "View Type" gallery in
      let* () = Pw.click_l gallery in
      let* _ = E2e_assert.is_visible env (side ^ ".ls-card-item") in
      check_fields "Display properties"))

let () =
  Fest.Promise.test "query-view-tags-use-all-unfiltered-query-rows" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Tasks" |] in
      let* _ = Api.ls_api_call env "editor.insertBatchBlock"
        [| Api.get_raw page "uuid"; Api.arr (Array.map (fun content ->
             Api.obj ["content", Api.str content])
             [| "Morning #Task #Sunrise"; "Evening #Task #Sunset"; "Other #Unrelated" |]) |] in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env "(tags [[Task]])" in
      let* () = Util.input_command env "query" in
      let* () = E2e_assert.have_count env ".custom-query-results .ls-table-row" 2 in
      let* () = Pw.click env ".custom-query-results button[aria-label='Filter']" in
      let option label = Pw.q env (Printf.sprintf ".ls-view-select-option[aria-label='%s']" label) in
      let* () = Pw.click_l (option "Tags") in
      let* _ = E2e_assert.is_visible_l (option "Sunset") in
      let* () = E2e_assert.have_count_l (option "Unrelated") 0 in
      let* () = Pw.click_l (option "Sunrise") in
      let* () = Util.double_esc env in
      let* () = E2e_assert.have_count_l (row_with env "Evening") 0 in
      let* _ = E2e_assert.is_visible_l (row_with env "Morning") in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = E2e_assert.is_visible_l (row_with env "Morning") in
      let* () = E2e_assert.have_count_l (row_with env "Evening") 0 in
      let* () = Pw.click env ".filters-row button:has-text('Sunrise')" in
      let* _ = E2e_assert.is_visible_l (option "Sunset") in
      Fixtures.validate_graph env))
