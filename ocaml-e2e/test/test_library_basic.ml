(** Port of library_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let () =
  Fest.Promise.test
    "library-hides-normal-blocks-and-collapses-child-pages" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Ls_page.goto_page env "Library" in
    let* () = Block.new_blocks env [ "Outline Parent"; "Outline Child" ] in
    let* () = Block.indent env in
    let* () = Ls_page.goto_page env "Outline Child" in
    let* () = Block.new_blocks env [ "hello"; "world" ] in
    let* () = Ls_page.goto_page env "Library" in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"Outline Parent"
           ".ls-page-blocks .block-title-wrap")
    in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"Outline Child"
           ".ls-page-blocks .block-title-wrap")
    in
    let* contents = Util.get_page_blocks_contents env in
    Fest.equal
      (List.mem "Outline Parent" (Array.to_list contents))
      true Fest.expect;
    Fest.equal
      (List.mem "Outline Child" (Array.to_list contents))
      true Fest.expect;
    Fest.equal
      (List.mem "hello" (Array.to_list contents))
      false Fest.expect;
    Fest.equal
      (List.mem "world" (Array.to_list contents))
      false Fest.expect;
    let* () = Ls_page.goto_page env "Outline Parent" in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"Outline Child"
           ".ls-page-blocks .block-title-wrap")
    in
    let* contents = Util.get_page_blocks_contents env in
    Fest.equal
      (List.mem "Outline Child" (Array.to_list contents))
      true Fest.expect;
    Fest.equal
      (List.mem "hello" (Array.to_list contents))
      false Fest.expect;
    Fest.equal
      (List.mem "world" (Array.to_list contents))
      false Fest.expect;
    let* () =
      E2e_assert.have_count_l
        (Ls_locator.filter env
           ~has_text:"Add property"
           ".ls-page-blocks .page-blocks-inner .ls-new-property")
        0
    in
    let* () = Ls_page.goto_page env "Outline Child" in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:"hello"
           ".ls-page-blocks .block-title-wrap")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "library-enter-on-page-creates-sibling" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Ls_page.goto_page env "Library" in
    let* () = Block.new_blocks env [ "Enter Parent"; "Enter Nested" ] in
    let* () = Block.indent env in
    let* () = Keyboard.arrow_up env in
    let* () = E2e_assert.editor_mode env in
    let* content = Util.get_edit_content env in
    Fest.equal content (Some "Enter Parent") Fest.expect;
    let* () = Util.move_cursor_to_end env in
    let* () = Keyboard.press_in_editor env "Enter" in
    let* () = Playwright.press_sequentially (Pw.q env "[data-testid='block editor']:focus") "Enter Sibling" in
    let* () = Util.exit_edit env in
    let* () = Ls_page.goto_page env "Library" in
    let title sel =
      Ls_locator.filter env ~has_text:sel
        "#left-container .page-blocks-inner .block-title-wrap"
    in
    let* _ = E2e_assert.is_visible_l ~timeout:15000. (title "Enter Parent") in
    let* _ = E2e_assert.is_visible_l ~timeout:15000. (title "Enter Nested") in
    let* _ = E2e_assert.is_visible_l ~timeout:15000. (title "Enter Sibling") in
    let* layout =
      Pw.eval_js env
        "(() => {\n\
        \           const title = (t) => \
         [...document.querySelectorAll('#left-container .page-blocks-inner .block-title-wrap')]\n\
        \             .find(el => el.textContent.trim() === t);\n\
        \           const x = (t) => title(t).getBoundingClientRect().x;\n\
        \           return {\n\
        \             parent: x('Enter Parent'),\n\
        \             nested: x('Enter Nested'),\n\
        \             sibling: x('Enter Sibling')\n\
        \           };\n\
        \         })()"
    in
    let parent = Option.get (Api.get_float layout "parent") in
    let nested = Option.get (Api.get_float layout "nested") in
    let sibling = Option.get (Api.get_float layout "sibling") in
    Fest.equal (nested > parent) true Fest.expect;
    Fest.equal (Float.abs (sibling -. parent) < 8.) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "library-page-picker-keeps-parent-until-applied" (fun () ->
    let* env = env in
    let create title = Api.ls_api_call env "editor.createPage" [| Api.str title |] in
    let* parent = create "Library picker original parent" in
    let* child = create "Library picker candidate" in
    let child_uuid = Option.get (Api.get_uuid child ()) in
    let* _ = Api.ls_api_call env "editor.moveBlock"
        [| Api.str child_uuid;
           Api.str (Option.get (Api.get_uuid parent ()));
           Api.obj ["children", Api.bool true] |] in
    let* () = Ls_page.goto_page env "Library" in
    let* _ = Pw.click env "#library-add-pages" in
    let input = "input[placeholder='Add pages']" in
    let* () = Pw.fill env input "unmatched library picker title" in
    let* _ = E2e_assert.is_visible_l (Util.get_by_text env "No matched result" true) in
    let search_candidate () = Pw.fill env input "Library picker candidate" in
    let checkbox = Pw.get_by_role env ~name:"Library picker candidate" "checkbox" in
    let* () = search_candidate () in
    let* _ = Pw.click_l checkbox in
    let* _ = Pw.click_l checkbox in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.is_hidden env input in
    let parent_id () =
      let* block = Api.ls_api_call env "editor.getBlock" [| Api.str child_uuid |] in
      Js.Promise.resolve (Api.get_int (Api.get_raw block "parent") "id")
    in
    let* before = parent_id () in
    Fest.equal before (Api.get_int parent "id") Fest.expect;
    let* _ = Pw.click env "#library-add-pages" in
    let* () = search_candidate () in
    let* _ = Pw.click_l checkbox in
    let* _ = Pw.click_l (Pw.get_by_role env ~name:"Add pages" "button") in
    let* _ = E2e_assert.is_hidden env input in
    let* _ = E2e_assert.is_visible_l (Util.get_by_text env "Library picker candidate" true) in
    let* library = Api.ls_api_call env "editor.getPage" [| Api.str "Library" |] in
    let* after = parent_id () in
    Fest.equal after (Api.get_int library "id") Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "library-empty-entries-disappear-on-exit" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.getPage" [| Api.str "Library" |] in
      let* () = Pw.eval_js_arg env "uuid => { location.hash = '#/page/' + uuid }"
          (Option.get (Api.get_string page "uuid")) in
      let* () = Pw.wait_for env "#library-add-pages" in
      let draft key =
        let* () = Pw.click env "#left-container .block-add-button" in
        let* () = Pw.wait_for env "[data-testid='block editor']:focus" in
        let* uuid = Util.editing_uuid env in
        let uuid = Option.get uuid in
        let* () = Pw.press_all env [key] in
        let* () = E2e_assert.have_count ~timeout:5000. env
            ("#left-container [blockid='" ^ uuid ^ "']") 0 in
        let* block = Api.ls_api_call env "editor.getBlock" [| Api.str uuid |] in
        Fest.equal (Js.Json.test block Js.Json.Null) true Fest.expect;
        Js.Promise.resolve ()
      in
      let* () = draft "Enter" in
      let* () = draft "Escape" in
      Fixtures.validate_graph env))
