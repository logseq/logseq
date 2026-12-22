(** Port of import_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

external process_cwd : Node.Process.t -> string = "cwd" [@@mel.send]

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]

let submit_import env =
  Pw.click_l (Pw.get_by_role env ~name:"Import" "button")

let open_import env =
  let* () = Util.double_esc env in
  let* () = Pw.click env ".toolbar-dots-btn" in
  let* () =
    Pw.click_l
      (Ls_locator.filter env ~has_text:"Import"
         "[role='menuitem']")
  in
  Pw.wait_for env "#import-options"

let choose_file env id path =
  let chooser = Playwright.wait_for_event (Env.page env) "filechooser" in
  let* () = Pw.click env (Printf.sprintf "#%s" id) in
  let* chooser = chooser in
  Playwright.file_chooser_set_files chooser [| path |]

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
    let graph_name = "invalid-import-" ^ Js.String.make (Js.Date.now ()) in
    let* () = open_import env in
    let rec go = function
      | [] -> Js.Promise.resolve ()
      | selector :: rest ->
          let* () = E2e_assert.have_count env selector 1 in
          go rest
    in
    let* () =
      go [ "#import-notion"; "#import-sqlite-db"; "#import-sqlite-zip"; "#import-file-graph"
         ; "#import-debug-transit"; "#import-db-edn" ]
    in
    let* () = set_viewport_size (Env.page env) [%mel.obj {width = 390; height = 715}] in
    let* (fits : bool) = Pw.eval_js env
      {|(() => {
        const choices = document.querySelectorAll('#import-choices button');
        return choices.length === 6 && [...choices].every(el => {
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
    let name = "og-favorites-" ^ Js.String.make (Js.Date.now ()) in
    let* () = Pw.fill env ".form-input" name in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l ~timeout:60000. (Util.get_by_text env "Import finished!" true) in
    let* () = imported_favorites env in
    let* _ = Util.refresh_until_graph_loaded env in
    imported_favorites env)

let () =
  Fest.Promise.test "import-notion-validates-and-persists" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let graph () = Api.ls_api_call env "app.getCurrentGraph" [||] in
    let* original = graph () in
    let* () = open_import env in
    let pick file =
      let path = Node.Path.join2 (process_cwd Node.Process.process) ("resources/" ^ file) in
      let* () = choose_file env "import-notion" path in
      Pw.wait_for env ".ls-prompt-headline"
    in
    let* () = pick "notion.zip" in
    let* suggested = Pw.input_value env ".form-input" in
    Fest.equal suggested "notion" Fest.expect;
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
    let* () = E2e_assert.have_count env "#import-choices button:disabled" 6 in
    let* () = Pw.click env "#import-active button" in
    let* () = E2e_assert.have_count env "#import-active button:disabled" 1 in
    let* _ = Pw.eval_js env "window.resumeZip(); delete window.resumeZip" in
    let* _ = E2e_assert.is_hidden env "#import-active" in
    let* _ = E2e_assert.is_hidden env ".ls-dialog-prompt" in
    let* () = E2e_assert.have_count env "#import-choices button:enabled" 6 in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = pick "notion-invalid.zip" in
    let invalid = "bad-notion-" ^ Js.String.make (Js.Date.now ()) in
    let* () = Pw.fill env ".form-input" invalid in
    let* () = submit_import env in
    let* () = E2e_assert.is_visible_l (Util.get_by_text env "Choose a Notion ZIP exported as Markdown & CSV." true) in
    let* current = graph () in
    Fest.deep_equal current original Fest.expect;
    let* () = Graph.goto_all_graphs env in
    let* _ = E2e_assert.is_hidden_l
        (Ls_locator.filter env ~has_text:invalid "#main-content-container") in
    let* () = open_import env in
    let* () = pick "notion.zip" in
    let name = "notion-" ^ Js.String.make (Js.Date.now ()) in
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
      Fest.equal (content planning.(1)) {js|Launch 中😀|js} Fest.expect;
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
