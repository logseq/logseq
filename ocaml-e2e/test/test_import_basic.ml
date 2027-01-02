(** Port of import_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

external process_cwd : Node.Process.t -> string = "cwd" [@@mel.send]

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]

let submit_import env =
  Pw.click env {|.ls-dialog-prompt button:has(:text-is("Import"))|}

let open_import env =
  let* () = Util.double_esc env in
  let* () = Pw.click env ".toolbar-dots-btn" in
  let* () =
    Pw.click_l
      (Ls_locator.filter env ~has_text:"Import"
         "[role='menuitem']")
  in
  Pw.wait_for env "#import-options"

let open_picker env id =
  let chooser = Playwright.wait_for_event (Env.page env) "filechooser" in
  let* () = Pw.click env (Printf.sprintf "#%s" id) in
  chooser

let choose_file env id path =
  let* chooser = open_picker env id in
  Playwright.file_chooser_set_files chooser [| path |]

let () =
  Fest.Promise.test "late-file-selection-preserves-current-import-name" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = open_import env in
    let* older = open_picker env "import-db-edn" in
    let* () = choose_file env "import-db-edn" "resources/invalid-db-export.edn" in
    let* () = Pw.fill env ".form-input" "Research notes" in
    let* () = Playwright.file_chooser_set_files older [| "resources/invalid-db-export.edn" |] in
    let* name = Pw.input_value env ".form-input" in
    Fest.equal name "Research notes" Fest.expect;
    Util.double_esc env)

let () =
  Fest.Promise.test
    "import-options-and-invalid-edn-preserve-current-graph-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* current_graph =
      Api.ls_api_call env "app.getCurrentGraph" [||]
    in
    let invalid_file =
      Node.Path.join2 (process_cwd Node.Process.process)
        "resources/invalid-db-export.edn"
      |> Node.Path.normalize
    in
    let graph_name = Const.name ("invalid-import-" ^ Js.String.make (Js.Date.now ())) in
    let* () = open_import env in
    let rec go = function
      | [] -> Js.Promise.resolve ()
      | selector :: rest ->
          let* () = E2e_assert.have_count env selector 1 in
          go rest
    in
    let* () =
      go [ "#import-roam"; "#import-sqlite-db"; "#import-sqlite-zip"; "#import-file-graph"
         ; "#import-debug-transit"; "#import-db-edn" ]
    in
    let* () = set_viewport_size (Env.page env) [%mel.obj {width = 390; height = 715}] in
    let* (fits : bool) = Pw.eval_js env
      {|(() => {
        const choices = document.querySelectorAll('#import-choices button');
        return choices.length > 0 && [...choices].every(el => {
          const box = el.getBoundingClientRect();
          return box.left >= 0 && box.right <= innerWidth && box.top >= 0 &&
            box.bottom <= innerHeight && el.scrollWidth <= el.clientWidth;
        });
      })()|} in
    Fest.equal fits true Fest.expect;
    let* () = choose_file env "import-db-edn" invalid_file in
    let* () = Pw.wait_for env ".ls-prompt-headline" in
    let* proposed = Pw.input_value env ".form-input" in
    Fest.equal proposed "invalid-db-export" Fest.expect;
    let* () = Pw.fill env ".form-input" "" in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Empty graph name." true) in
    let* _ = E2e_assert.is_visible env ".ls-prompt-headline" in
    let* () = Pw.fill env ".form-input" graph_name in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "The given EDN file is not valid EDN." false) in
    let* _ = E2e_assert.is_hidden env ".ui__loading, .loading-graph" in
    let* g2 = Api.ls_api_call env "app.getCurrentGraph" [||] in
    Fest.deep_equal g2 current_graph Fest.expect;
    let* () = set_viewport_size (Env.page env) [%mel.obj {width = 1140; height = 760}] in
    let* () = Graph.goto_all_graphs env in
    let* _ =
      E2e_assert.is_hidden_l
        (Ls_locator.filter env ~has_text:graph_name
           "#main-content-container")
    in
    Fixtures.validate_graph env)

let imported_favorites env =
  let* open_ = Pw.visible env "#left-sidebar.is-open" in
  let* () = if open_ then Js.Promise.resolve () else Pw.click env "#left-menu" in
  let selector = "#left-sidebar .favorites .favorite-item" in
  let* () = E2e_assert.have_count ~timeout:15000. env selector 5 in
  let* titles = Pw.all_text env selector in
  let actual = Array.to_list titles |> List.map String.trim |> List.sort String.compare in
  Fest.deep_equal actual ["Alpha"; "Dec 10th, 2026"; "Instant Nudeln"; "Projects"; "bar"] Fest.expect;
  Js.Promise.resolve ()

let () =
  Fest.Promise.test "imported-favorites-appear-before-and-after-reload" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = open_import env in
    let folder = Node.Path.join2 (process_cwd Node.Process.process)
        "resources/og-favorites-graph" in
    let* () = choose_file env "import-file-graph" folder in
    let* () = E2e_assert.is_visible_l
        (Util.get_by_text env {js|Pages 7 · Blocks 11 · Journals 1|js} true) in
    let* proposed = Pw.input_value env ".form-input" in
    Fest.equal proposed "og-favorites-graph" Fest.expect;
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Cancel" "button") in
    let* _ = E2e_assert.is_hidden env ".ls-dialog-prompt" in
    let* () = choose_file env "import-file-graph" folder in
    let name = Const.name ("og-favorites-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" name in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l ~timeout:60000. (Util.get_by_text env "Import finished in " false) in
    let* () = imported_favorites env in
    let* _ = Util.refresh_until_graph_loaded env in
    imported_favorites env)

let () =
  Fest.Promise.test "directory-import-cancel-during-import-preserves-current-graph" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let graph () = Api.ls_api_call env "app.getCurrentGraph" [||] in
    let* original = graph () in
    let* () = open_import env in
    let folder = Node.Path.join2 (process_cwd Node.Process.process)
        "resources/og-favorites-graph" in
    let* choice_count = Pw.count env "#import-choices button" in
    let* () = choose_file env "import-file-graph" folder in
    let* () = E2e_assert.is_visible_l
        (Util.get_by_text env {js|Pages 7 · Blocks 11 · Journals 1|js} true) in
    let name = Const.name ("cancel-md-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" name in
    (* Hold the first Markdown lazy read until cancellation has been requested. *)
    let* _ = Pw.eval_js env
      {|(() => {
        const read = File.prototype.text;
        File.prototype.text = function () {
          if (!this.name.endsWith('.md')) return read.call(this);
          delete File.prototype.text;
          return new Promise(resolve => {
            window.resumeImportFile = () => resolve(read.call(this));
          });
        };
      })()|} in
    let* () = submit_import env in
    let* _ = Playwright.wait_for_function (Env.page env)
        "typeof window.resumeImportFile === 'function'" in
    let* () = E2e_assert.have_count env "#import-choices button:disabled" choice_count in
    let* () = Pw.click env "#import-active button" in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Cancelling import" false) in
    let* () = E2e_assert.have_count env "#import-active button:disabled" 1 in
    let* _ = Pw.eval_js env
        "window.resumeImportFile(); delete window.resumeImportFile" in
    let* _ = E2e_assert.is_hidden env "#import-active" in
    let* () = E2e_assert.have_count env "#import-choices button:enabled" choice_count in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = Graph.goto_all_graphs env in
    let* _ = E2e_assert.is_hidden_l
        (Ls_locator.filter env ~has_text:name "#main-content-container") in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "import-notion-validates-and-persists" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let graph () = Api.ls_api_call env "app.getCurrentGraph" [||] in
    let* original = graph () in
    let* () = open_import env in
    let* () = E2e_assert.have_count env "#import-notion" 1 in
    let* choice_count = Pw.count env "#import-choices button" in
    let pick file =
      let path = Node.Path.join2 (process_cwd Node.Process.process) ("resources/" ^ file) in
      let* () = choose_file env "import-notion" path in
      Pw.wait_for env ".ls-prompt-headline"
    in
    let* () = pick "notion.zip" in
    let* suggested = Pw.input_value env ".form-input" in
    Fest.equal suggested "notion" Fest.expect;
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Import from Notion" true) in
    let* () = E2e_assert.have_count env ".ls-dialog-prompt img[src*='img/import/notion.png']" 1 in
    let replace file =
      let path = Node.Path.join2 (process_cwd Node.Process.process) ("resources/" ^ file) in
      let chooser = Playwright.wait_for_event (Env.page env) "filechooser" in
      let* () = Pw.click_l (Pw.get_by_role env ~name:"Change file" "button") in
      let* chooser = chooser in
      let* () = Playwright.file_chooser_set_files chooser [| path |] in
      E2e_assert.is_visible_l (Util.get_by_text env file true)
    in
    let* () = replace "notion-invalid.zip" in
    let* suggested = Pw.input_value env ".form-input" in
    Fest.equal suggested "notion-invalid" Fest.expect;
    (* A manual name stays manual even when it matches an intermediate file. *)
    let* () = Pw.fill env ".form-input" "notion" in
    let* () = replace "notion.zip" in
    let* () = replace "notion-invalid.zip" in
    let* after_collision = Pw.input_value env ".form-input" in
    Fest.equal after_collision "notion" Fest.expect;
    let* () = Pw.fill env ".form-input" "My notes" in
    let* () = replace "notion.zip" in
    let* preserved = Pw.input_value env ".form-input" in
    Fest.equal preserved "My notes" Fest.expect;
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Cancel" "button") in
    let* _ = E2e_assert.is_hidden env ".ls-dialog-prompt" in
    (* Hold the first ZIP read until the user cancels. *)
    let* _ = Pw.eval_js env
      {|(() => {
        const read = File.prototype.arrayBuffer;
        File.prototype.arrayBuffer = function () {
          if (this.name !== 'notion.zip') return read.call(this);
          delete File.prototype.arrayBuffer;
          return new Promise(resolve => { window.resumeZip = () => resolve(read.call(this)); });
        };
      })()|} in
    let* () = pick "notion.zip" in
    let* () = submit_import env in
    let* _ = Playwright.wait_for_function (Env.page env) "typeof window.resumeZip === 'function'" in
    let* () = E2e_assert.have_count env "#import-choices button:disabled" choice_count in
    let* () = Pw.click env "#import-active button" in
    let* () = E2e_assert.have_count env "#import-active button:disabled" 1 in
    let* _ = Pw.eval_js env "window.resumeZip(); delete window.resumeZip" in
    let* _ = E2e_assert.is_hidden env "#import-active" in
    let* _ = E2e_assert.is_hidden env ".ls-dialog-prompt" in
    let* () = E2e_assert.have_count env "#import-choices button:enabled" choice_count in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = pick "notion-invalid.zip" in
    let invalid = Const.name ("bad-notion-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" invalid in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Choose a Notion ZIP exported as Markdown & CSV." true) in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = Graph.goto_all_graphs env in
    let* _ = E2e_assert.is_hidden_l
        (Ls_locator.filter env ~has_text:invalid "#main-content-container") in
    let* () = open_import env in
    let* () = pick "notion-invalid.zip" in
    let* () = replace "notion.zip" in
    let name = Const.name ("notion-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" name in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l ~timeout:60000. (Util.get_by_text env "Import finished!" true) in
    let rec wait_for_graph attempts =
      let* current = graph () in
      if Api.get_string current "name" = Some ("logseq_db_" ^ name) then Js.Promise.resolve ()
      else if attempts = 0 then failwith ("Imported graph did not open: " ^ name)
      else
        let* () = Pw.wait_timeout env 100. in
        wait_for_graph (attempts - 1)
    in
    let* () = wait_for_graph 300 in
    let verify () =
      let* current = graph () in
      Fest.equal (Api.get_string current "name") (Some ("logseq_db_" ^ name)) Fest.expect;
      let tree title = Api.ls_api_call env "editor.getPageBlocksTree" [| Api.str title |] in
      let* planning = tree "Planning" in
      let content block = Option.get (Api.get_string block "content") in
      let children block = Option.get (Api.get_list block "children") in
      let* contacts = tree "Contacts" in
      let* roadmap = tree "Roadmap 1.2" in
      Fest.equal (Array.length planning) 5 Fest.expect;
      Fest.equal (content planning.(1)) ("Launch " ^ Unicode_samples.han_grin) Fest.expect;
      Fest.deep_equal (Array.map content (children planning.(1))) [|"Set the date"|] Fest.expect;
      Fest.equal (content planning.(2)) "[[Roadmap 1.2]]" Fest.expect;
      Fest.equal (content roadmap.(1)) "Milestones" Fest.expect;
      let refs = Option.get (Api.get_list planning.(3) "refs") in
      Fest.equal (Api.get_string refs.(0) ":logseq.property.asset/type") (Some "png") Fest.expect;
      let files = Option.get (Api.get_list planning.(4) "refs") in
      Fest.equal (Api.get_string files.(0) ":logseq.property.asset/type") (Some "csv") Fest.expect;
      let* first = tree {js|Équipe|js} in
      let* second = tree {js|équipe (2)|js} in
      let* ideas = tree "Ideas" in
      Fest.deep_equal (Array.map content first) [|"First"|] Fest.expect;
      Fest.deep_equal (Array.map content second) [|"Second"|] Fest.expect;
      Fest.deep_equal (Array.map content ideas) [|"Name";"Date"|] Fest.expect;
      Fest.equal (content contacts.(0)) "Ada" Fest.expect;
      Fest.deep_equal (Array.map content (children contacts.(0)))
        [|"Office: London, UK"; "Notes: Uses \"quotes\"\nSecond line"|] Fest.expect;
      Fixtures.validate_graph env
    in
    let* () = verify () in
    let* _ = Util.refresh_until_graph_loaded env in
    let* () = verify () in
    let* _ = Pw.eval_js env
        {|location.hash = '#/page/Planning' + (location.hash.match(/\?.*/)?.[0] || '')|} in
    let* _ = Playwright.wait_for_function (Env.page env)
        {|document.querySelector('.asset-container img')?.naturalWidth === 512|} in
    Js.Promise.resolve ())

let () =
  Fest.Promise.test "import-roam-validates-and-persists" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let graph () = Api.ls_api_call env "app.getCurrentGraph" [||] in
    let* original = graph () in
    let* () = open_import env in
    let pick file =
      let path = Node.Path.join2 (process_cwd Node.Process.process) ("resources/" ^ file) in
      let* () = choose_file env "import-roam" path in
      Pw.wait_for env ".ls-prompt-headline"
    in
    let* () = pick "roam.json" in
    let* suggested = Pw.input_value env ".form-input" in
    Fest.equal suggested "roam" Fest.expect;
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Cancel" "button") in
    let* _ = E2e_assert.is_hidden env ".ls-dialog-prompt" in
    let* () = pick "roam-invalid.json" in
    let invalid = Const.name ("bad-roam-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" invalid in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Choose a valid Roam Research JSON export." true) in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = Graph.goto_all_graphs env in
    let* _ = E2e_assert.is_hidden_l
        (Ls_locator.filter env ~has_text:invalid "#main-content-container") in
    let* () = open_import env in
    let* () = pick "roam.json" in
    let name = Const.name ("roam-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" name in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l ~timeout:60000. (Util.get_by_text env "Import finished!" true) in
    let rec wait_for_graph attempts =
      let* current = graph () in
      if Api.get_string current "name" = Some ("logseq_db_" ^ name) then Js.Promise.resolve ()
      else if attempts = 0 then failwith ("Imported graph did not open: " ^ name)
      else
        let* () = Pw.wait_timeout env 100. in
        wait_for_graph (attempts - 1)
    in
    let* () = wait_for_graph 300 in
    let verify () =
      let* current = graph () in
      Fest.equal (Api.get_string current "name") (Some ("logseq_db_" ^ name)) Fest.expect;
      let tree title = Api.ls_api_call env "editor.getPageBlocksTree" [| Api.str title |] in
      let* planning = tree "Planning" in
      let content block = Option.get (Api.get_string block "content") in
      let children block = Option.get (Api.get_list block "children") in
      let status block = Api.get_string (Api.get_raw block ":logseq.property/status") "ident" in
      let* daily = tree "Jan 2nd, 2024" in
      Fest.deep_equal (Array.map content daily) [|"Example `{{[[TODO]]}} ((ref000003))`"|] Fest.expect;
      let* roadmap = tree "Roadmap" in
      Fest.equal (Array.length planning) 6 Fest.expect;
      Fest.equal (content planning.(0)) ("Launch " ^ Unicode_samples.han_grin) Fest.expect;
      Fest.equal (Api.get_float planning.(0) "createdAt") (Some 1700000000000.) Fest.expect;
      Fest.equal (Api.get_float planning.(0) "updatedAt") (Some 1700000001000.) Fest.expect;
      Fest.deep_equal (Array.map content (children planning.(0))) [|"Set the date"|] Fest.expect;
      Fest.deep_equal (Array.map content roadmap) [|"Milestones"; "Write notes"; "Plan"|] Fest.expect;
      Fest.equal (status roadmap.(1)) (Some ":logseq.property/status.todo") Fest.expect;
      Fest.equal (status roadmap.(2)) (Some ":logseq.property/status.done") Fest.expect;
      let target = Option.get (Api.get_string roadmap.(0) "uuid") in
      let refs = Option.get (Api.get_list planning.(1) "refs") in
      Fest.equal (content planning.(1)) ("Read [[Roadmap]] and [[" ^ target ^ "]]") Fest.expect;
      Fest.equal (Array.exists (fun r -> Api.get_string r "uuid" = Some target) refs) true Fest.expect;
      Fest.equal (Array.exists (fun r -> Api.get_string r "name" = Some "roadmap") refs) true Fest.expect;
      let linked_titles block =
        Array.map content (Option.get (Api.get_list block "refs")) in
      Fest.deep_equal (linked_titles planning.(2)) [|"Roadmap"|] Fest.expect;
      Fest.deep_equal (linked_titles planning.(3)) [|"Task"|] Fest.expect;
      Fest.deep_equal (linked_titles planning.(4)) [|"Milestones"|] Fest.expect;
      Fest.equal (content planning.(5)) "```js\nconst x = \"```\";\n[[Roadmap]]\n```" Fest.expect;
      let* task = tree "Task" in
      Fest.deep_equal (Array.map content task) [|"Builtin name"|] Fest.expect;
      Fixtures.validate_graph env
    in
    let* () = verify () in
    let* _ = Util.refresh_until_graph_loaded env in
    verify ())

let () =
  Fest.Promise.test "import-workflowy-validates-and-persists" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let graph () = Api.ls_api_call env "app.getCurrentGraph" [||] in
    let* original = graph () in
    let* () = open_import env in
    let* () = E2e_assert.have_count env "#import-workflowy" 1 in
    let pick file =
      let path = Node.Path.join2 (process_cwd Node.Process.process) ("resources/" ^ file) in
      let* () = choose_file env "import-workflowy" path in
      Pw.wait_for env ".ls-prompt-headline"
    in
    let* () = pick "workflowy.opml" in
    let* suggested = Pw.input_value env ".form-input" in
    Fest.equal suggested "workflowy" Fest.expect;
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Cancel" "button") in
    let* _ = E2e_assert.is_hidden env ".ls-dialog-prompt" in
    let* () = pick "workflowy-invalid.opml" in
    let invalid = Const.name ("bad-workflowy-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" invalid in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Choose a valid Workflowy OPML outline." true) in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = Graph.goto_all_graphs env in
    let* _ = E2e_assert.is_hidden_l
        (Ls_locator.filter env ~has_text:invalid "#main-content-container") in
    let* () = open_import env in
    let* () = pick "workflowy.opml" in
    let name = Const.name ("workflowy-" ^ Js.String.make (Js.Date.now ())) in
    let* () = Pw.fill env ".form-input" name in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l ~timeout:60000. (Util.get_by_text env "Import finished!" true) in
    let repo = "logseq_db_" ^ name in
    let* (metadata_recorded : bool) =
      Pw.eval_js env
        (Printf.sprintf
           "localStorage.getItem('ls-graphs-metadata')?.includes('%s') === true"
           repo)
    in
    Fest.equal metadata_recorded true Fest.expect;
    let rec wait_for_graph attempts =
      let* current = graph () in
      if Api.get_string current "name" = Some ("logseq_db_" ^ name) then Js.Promise.resolve ()
      else if attempts = 0 then failwith ("Imported graph did not open: " ^ name)
      else
        let* () = Pw.wait_timeout env 100. in
        wait_for_graph (attempts - 1)
    in
    let* () = wait_for_graph 300 in
    let verify () =
      let* current = graph () in
      Fest.equal (Api.get_string current "name") (Some ("logseq_db_" ^ name)) Fest.expect;
      let tree title = Api.ls_api_call env "editor.getPageBlocksTree" [| Api.str title |] in
      let* planning = tree "Planning" in
      let content block = Option.get (Api.get_string block "content") in
      let children block = Option.get (Api.get_list block "children") in
      let status block = Api.get_string (Api.get_raw block ":logseq.property/status") "ident" in
      Fest.equal (Array.length planning) 5 Fest.expect;
      Fest.equal (content planning.(0)) ("Launch " ^ Unicode_samples.han_grin ^ "\nTeam & guests\nRoom 1") Fest.expect;
      let tasks = children planning.(0) in
      Fest.deep_equal (Array.map content tasks)
        [|"Set the date"; "Send \"reminders\""|] Fest.expect;
      Fest.equal (status tasks.(0)) (Some ":logseq.property/status.done") Fest.expect;
      Fest.deep_equal (Array.map content (children tasks.(0))) [|"Invite Ada"|] Fest.expect;
      Fest.equal (content planning.(1)) "Roadmap" Fest.expect;
      Fest.equal (content planning.(2)) "<b><i>Draft</i></b>" Fest.expect;
      Fest.equal (content planning.(3)) "[Agenda](https://example.com/)" Fest.expect;
      Fest.equal (status planning.(4)) (Some ":logseq.property/status.done") Fest.expect;
      Fixtures.validate_graph env
    in
    let* () = verify () in
    let* _ = Util.refresh_until_graph_loaded env in
    verify ())
