(** Port of export_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

external stat_sync : string -> 'a = "statSync" [@@mel.module "node:fs"]
external stat_size : 'a -> float = "size" [@@mel.get]

let file_size path = stat_size (stat_sync path)

let open_export env =
  let* () = Util.double_esc env in
  let* () = Pw.click env ".toolbar-dots-btn" in
  let* () =
    Pw.click_l
      (Ls_locator.filter env ~has_text:"Export graph"
         "[role='menuitem']")
  in
  Pw.wait_for env ".export"

let download env ?timeout label =
  let dl_p = Playwright.wait_for_event ?timeout (Env.page env) "download" in
  let* () =
    Pw.click_l
      (Util.get_by_text env label true)
  in
  dl_p

let nonempty_download (dl : Playwright.download) =
  let name = Playwright.download_suggested_filename dl in
  if String.trim name = "" then Js.Promise.resolve false
  else
    let* path = Playwright.download_path dl in
    Js.Promise.resolve (file_size path > 0.)

let open_block_export env =
  let* () = Util.exit_edit env in
  let* () =
    Pw.click_right env
      ".page-blocks-inner .ls-block:not(.block-add-button) .bullet-container"
  in
  let* () = Pw.wait_for env ".ls-context-menu-content" in
  let* () =
    Pw.click_l
      (Ls_locator.filter env ~has_text:"Copy / Export as" "[role='menuitem']")
  in
  Pw.wait_for env ".export textarea"

let export_option_checkbox env label =
  Pw.q env
    (Printf.sprintf
       ".export label.lui-checkbox:has-text('%s') input[type='checkbox']"
       label)

let export_preview env = Pw.input_value env ".export textarea"

let wait_preview env predicate message =
  let deadline = Js.Date.now () +. 8000. in
  let rec loop () =
    let* preview = export_preview env in
    if predicate preview then Js.Promise.resolve preview
    else if Js.Date.now () > deadline then
      Js.Promise.reject
        (Failure (message ^ "; preview was: " ^ preview))
    else
      let* () = Util.wait_timeout env 50. in
      loop ()
  in
  loop ()

let click_checkbox_pos env checkbox x_ratio y_ratio =
  let* box = Playwright.bounding_box checkbox in
  match Js.Nullable.toOption box with
  | None -> Js.Promise.reject (Failure "export option checkbox is not visible")
  | Some box ->
      let x =
        Playwright.box_x box +. (Playwright.box_width box *. x_ratio)
      in
      let y =
        Playwright.box_y box +. (Playwright.box_height box *. y_ratio)
      in
      let mouse = Playwright.page_mouse (Env.page env) in
      let* () = Playwright.mouse_move mouse x y in
      let* () = Playwright.mouse_down mouse in
      Playwright.mouse_up mouse

let checkbox_checked env checkbox =
  ignore env;
  let* aria = Pw.attr_l checkbox "aria-checked" in
  match aria with
  | Some value -> Js.Promise.resolve (value = "true")
  | None ->
      let* box = Playwright.bounding_box checkbox in
      (match Js.Nullable.toOption box with
       | Some _ -> Js.Promise.resolve false
       | None -> Js.Promise.resolve false)

let toggle_export_option env checkbox x_ratio y_ratio checked =
  let* () = click_checkbox_pos env checkbox x_ratio y_ratio in
  let* actual = checkbox_checked env checkbox in
  Fest.equal actual checked Fest.expect;
  Js.Promise.resolve ()

let () =
  Fest.Promise.test "export-dialog-option-checkboxes-toggle-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Block.open_last_block env in
    let* () = Block.save_block env "hello [[Foo]] **bold**" in
    let* () = Util.exit_edit env in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ".page-reference .page-ref" ~has_text:"Foo")
    in
    let* () = open_block_export env in
    let page_ref = export_option_checkbox env "Convert page links to text" in
    let emphasis = export_option_checkbox env "Remove emphasis" in
    let newline_after_block = export_option_checkbox env "Blank line after each block" in
    let* c1 = checkbox_checked env page_ref in
    let* c2 = checkbox_checked env emphasis in
    let* c3 = checkbox_checked env newline_after_block in
    Fest.equal c1 false Fest.expect;
    Fest.equal c2 false Fest.expect;
    Fest.equal c3 false Fest.expect;
    let* preview = export_preview env in
    Fest.equal (Util.contains_sub preview "[[Foo]]") true Fest.expect;
    Fest.equal (Util.contains_sub preview "**bold**") true Fest.expect;
    let positions = [ 0.5, 0.5; 0.85, 0.5; 0.15, 0.15 ] in
    let rec check_page_ref = function
      | [] -> Js.Promise.resolve ()
      | (x, y) :: rest ->
          let* () = toggle_export_option env page_ref x y true in
          let* _ =
            wait_preview env
              (fun text ->
                Util.contains_sub text "Foo"
                && not (Util.contains_sub text "[[Foo]]"))
              "checking page-ref should strip brackets"
          in
          let* () = toggle_export_option env page_ref x y false in
          let* _ =
            wait_preview env
              (fun text -> Util.contains_sub text "[[Foo]]")
              "unchecking page-ref should restore brackets"
          in
          check_page_ref rest
    in
    let* () = check_page_ref positions in
    let* () = toggle_export_option env emphasis 0.5 0.5 true in
    let* _ =
      wait_preview env
        (fun text ->
          Util.contains_sub text "bold"
          && not (Util.contains_sub text "**bold**"))
        "checking emphasis should strip markers"
    in
    let* () = toggle_export_option env emphasis 0.5 0.5 false in
    let* _ =
      wait_preview env
        (fun text -> Util.contains_sub text "**bold**")
        "unchecking emphasis should restore markers"
    in
    let* () = toggle_export_option env newline_after_block 0.5 0.5 true in
    let* () = toggle_export_option env newline_after_block 0.5 0.5 false in
    Fixtures.validate_graph env)

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]

external read_text : string -> string -> string = "readFileSync" [@@mel.module "node:fs"]

let () =
  Fest.Promise.test "block-export-narrow-formats-preview-and-save" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = set_viewport_size (Env.page env) [%mel.obj {width = 390; height = 715}] in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.open_last_block env in
      let* () = Block.save_block env "A **small** export" in
      let* () = open_block_export env in
      let selected = ".export button[aria-pressed=true]" in
      let* () = E2e_assert.is_visible_l (Ls_locator.filter env selected ~has_text:"Text") in
      let* _ = E2e_assert.is_visible env ".export textarea[readonly]" in
      let* (fits : bool) = Pw.eval_js env
        {|(() => {
          const card = document.querySelector('.ls-dialog-export-page').getBoundingClientRect();
          return [...document.querySelectorAll('.export button, .export textarea')].every(el => {
            const r = el.getBoundingClientRect();
            return r.left >= card.left && r.right <= card.right && r.bottom <= card.bottom;
          });
        })()|} in
      Fest.equal fits true Fest.expect;
      let* () = Pw.click_l (Pw.get_by_role env ~name:"EDN" "button") in
      let* () = E2e_assert.is_visible_l (Ls_locator.filter env selected ~has_text:"EDN") in
      let* () = E2e_assert.have_count env ".export input[type=checkbox]" 0 in
      let* _ = wait_preview env (fun s -> Util.contains_sub s "small")
          "EDN preview did not load" in
      let* uuid = Pw.attr env ".page-blocks-inner .ls-block:not(.block-add-button)" "data-blockid" in
      let* _ = Api.ls_api_call env "editor.updateBlock"
          [| Api.str (Option.get uuid); Api.str "A **small** revision" |] in
      let* () = Pw.click_l (Pw.get_by_role env ~name:"EDN" "button") in
      let* _ = wait_preview env (fun s -> Util.contains_sub s "revision")
          "Selecting EDN again should request a fresh preview" in
      let* () = Pw.click_l (Pw.get_by_role env ~name:"HTML" "button") in
      let* _ = E2e_assert.is_visible env ".export button[aria-label='Max depth']" in
      let* () = E2e_assert.have_count env ".export button[aria-label='Indentation']" 0 in
      let* preview = wait_preview env (fun s -> Util.contains_sub s "<b>small</b>")
          "HTML preview did not reflect the selected format" in
      let* file = download env "Save to file" in
      let* path = Playwright.download_path file in
      Fest.equal (read_text path "utf8") preview Fest.expect;
      Fest.equal (Filename.check_suffix (Playwright.download_suggested_filename file) ".html") true Fest.expect;
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "graph-export-downloads-browser-artifacts-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () =
      Block.new_blocks env [ (Const.text "export root"); (Const.text "export child") ]
    in
    let* _ = Util.set_tag env "export-tag" in
    let* () = Block.indent env in
    let* () = open_export env in
    let* () = set_viewport_size (Env.page env) [%mel.obj {width = 390; height = 715}] in
    let* _ = E2e_assert.is_visible_l
        (Ls_locator.filter env "#ls-ex-backup" ~has_text:"Demo") in
    let* _ = E2e_assert.is_visible_l (Pw.get_by_role env ~name:"Download ZIP" "button") in
    let* (fits : bool) = Pw.eval_js env
      {|(() => {
        const view = document.querySelector('.ls-dialog-export-graph .export');
        const rows = [...view.querySelectorAll('.ls-ex-list button')];
        return view.scrollWidth === view.clientWidth && rows.length === 4 &&
          rows.every(row => {
            const [format, description] = row.querySelectorAll('.lui-text');
            return description.getBoundingClientRect().top >= format.getBoundingClientRect().bottom;
          });
      })()|} in
    Fest.equal fits true Fest.expect;
    let rec go = function
      | [] -> Js.Promise.resolve ()
      | (label, extension) :: rest ->
          let* dl = download env label in
          Fest.equal (Filename.check_suffix (Playwright.download_suggested_filename dl) extension)
            true Fest.expect;
          let* ok = nonempty_download dl in
          Fest.equal ok true Fest.expect;
          go rest
    in
    let* () =
      go [ "SQLite", ".sqlite"; "EDN", ".edn"; "Markdown", ".zip"; "Transit", ".transit" ]
    in
    let* dl = download env ~timeout:60000. "Download ZIP" in
    let* ok = nonempty_download dl in
    Fest.equal ok true Fest.expect;
    let* path = Playwright.download_path dl in
    let (entries : string) =
      Node.Child_process.execSync
        (Printf.sprintf "unzip -Z1 %s" path)
        (Node.Child_process.option ~encoding:"utf8" ())
    in
    let names =
      entries |> String.split_on_char '\n'
      |> List.filter (fun s -> String.trim s <> "")
    in
    Fest.equal
      (List.exists
         (fun s ->
           let n = String.length s in
           n >= 7 && String.sub s (n - 7) 7 = ".sqlite")
         names)
      true Fest.expect;
    Fest.equal (List.for_all (fun s -> String.trim s <> "") names) true
      Fest.expect;
    let* _ =
      E2e_assert.is_hidden env ".ui__loading, .loading-graph"
    in
    Fixtures.validate_graph env)
