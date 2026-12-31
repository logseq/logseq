(** Port of property_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let property_types =
  [ "Text"; "Number"; "Date"; "DateTime"; "Checkbox"; "URL"; "Node" ]

let text_l env text =
  Ls_locator.filter env ~has_text:text "span"

let add_new_properties env title_prefix =
  let* () =
    Block.new_blocks env
      (List.map (fun t -> title_prefix ^ "-" ^ t) property_types)
  in
  let rec go = function
    | [] -> Js.Promise.resolve ()
    | property_type :: rest ->
        let property_name =
          "p-" ^ title_prefix ^ "-" ^ property_type
        in
        let block_title = title_prefix ^ "-" ^ property_type in
        (* Click the block + Ctrl+e, then verify editing landed on THAT
           block. A missed click (e.g. RTC remount) leaves focus in the
           previous property's value editor and the command keystrokes
           bleed into its title. *)
        let rec open_editor attempt =
          (* if the block's editor is already open the title lives in a
             textarea, not a text node — getByText can never match it *)
          let* current = Util.get_edit_content env in
          if current = Some block_title then Js.Promise.resolve ()
          else
            (* the target row can sit outside the virtuoso window and never
               mount — scroll the page scroller to the bottom before
               clicking so the tail rows are present *)
            let* _ =
              Pw.eval_js env
                "(() => { const s = \
                 document.querySelector('[data-virtuoso-scroller]') || \
                 document.querySelector('#main-content-container'); if (s) \
                 { s.scrollTop = s.scrollHeight; return 'scroller'; } \
                 window.scrollTo(0, document.body.scrollHeight); return \
                 'window'; })()"
            in
            let* () =
              Pw.catch_timeout
                (Pw.click_l ~timeout:15000.
                   (Util.get_by_text env block_title true))
                (fun () ->
                   let* _ =
                     Pw.eval_js env
                       "(() => { const s = \
                        document.querySelector('[data-virtuoso-scroller]') \
                        || \
                        document.querySelector('#main-content-container'); \
                        if (s) { s.scrollTop = s.scrollHeight; return \
                        'scroller'; } window.scrollTo(0, \
                        document.body.scrollHeight); return 'window'; })()"
                   in
                   Pw.catch_timeout
                     (Pw.click_l ~timeout:20000.
                        (Util.get_by_text env block_title true))
                     (fun () ->
                        let* dump =
                          Pw.eval_js env
                            "(() => { const titles = \
                             [...document.querySelectorAll('.block-title')].map(t => t.textContent.trim()).filter(Boolean).slice(0, 40); \
                             const ed = \
                             document.querySelector('.editor-wrapper textarea'); \
                             return JSON.stringify({hash: location.hash, \
                             blockContents: \
                             document.querySelectorAll('.ls-page-blocks .block-content').length, \
                             titles, editing: ed \
                             ? ed.value : null}); })()"
                        in
                        let* () =
                          Js.Promise.resolve (Js.log2 "[prop-dbg]" dump)
                        in
                        (* an empty dump means the whole outliner is
                           unmounted (full-page remount or the page query
                           is queued behind the rtc backlog) — give the
                           block rows a polling window before the final
                           click so a late re-render isn't wasted *)
                        let* _ =
                          Pw.catch_timeout
                            (Pw.wait_for env ~timeout:30000.
                               ".ls-page-blocks .block-title")
                            (fun () -> Js.Promise.resolve ())
                        in
                        Pw.click_l (Util.get_by_text env block_title true)))
            in
          let* () = Keyboard.press env "Control+e" in
          let deadline = Js.Date.now () +. 8000. in
          let rec poll () =
            let* content = Util.get_edit_content env in
            if content = Some block_title then Js.Promise.resolve true
            else if Js.Date.now () > deadline then Js.Promise.resolve false
            else
              let* () = Util.wait_timeout env 200. in
              poll ()
          in
          let* ok = poll () in
          if ok then Js.Promise.resolve ()
          else if attempt >= 2 then
            let* _ = Util.wait_edit_content env block_title in
            Js.Promise.resolve ()
          else open_editor (attempt + 1)
        in
        let* () = open_editor 0 in
        let* () = Util.input_command env "Add property" in
        let* () = Pw.click env "input[placeholder]" in
        let* () = Util.input env property_name in
        let* () = Pw.click_l (Util.get_by_text env "New option:" false) in
        let* _ =
          E2e_assert.is_visible_l
            (Util.get_by_text env "Select a property type" false)
        in
        let* () =
          Pw.click_l
            (Ls_locator.and_l
               (Pw.q env "span")
               (Util.get_by_text env property_type true))
        in
        let* () =
          match property_type with
          | "Text" ->
              let* () =
                Pw.click env
                  (Printf.sprintf
                     ".property-pair:has-text('%s') > .ls-block"
                     property_name)
              in
              Util.input env "Text"
          | "Number" ->
              let* _ =
                E2e_assert.is_visible env
                  (Printf.sprintf "input[placeholder='Set %s']" property_name)
              in
              let* () = Util.input env "111" in
              Pw.click_l (Util.get_by_text env "New option:" false)
          | "DateTime" | "Date" ->
              let* _ =
                E2e_assert.is_visible env ".ls-property-dialog"
              in
              let* () = Keyboard.enter env in
              Util.double_esc env
          | "Checkbox" -> Js.Promise.resolve ()
          | "URL" ->
              let* () = Pw.wait_for env
                (Printf.sprintf ".property-pair:has-text('%s') .ed-input:focus" property_name) in
              Keyboard.esc env
          | "Node" ->
              let* () =
                Pw.click_l (Util.get_by_text env "Skip choosing tag" false)
              in
              let* () =
                (* the value picker's search field sits in a focus-trapped
                   popover; *:focus can resolve to the popover div itself
                   under load — fill the field directly *)
                Pw.fill env ".lui-popup-portal input"
                  (title_prefix ^ "-Node-value")
              in
              Pw.click_l (Util.get_by_text env "New option:" false)
          | _ -> Js.Promise.resolve ()
        in
        go rest
  in
  go property_types

let () =
  if Util.is_main "test_property_basic.js" then
  Fest.Promise.test "new-property-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = add_new_properties env "new-property-test" in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_property_basic.js" then
  Fest.Promise.test
    "property-value-lifecycle-and-object-view-persistence-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = "property-value-lifecycle" in
    let target_title = Const.name "property value target" in
    let* owner_page = Ls_page.get_page_name env in
    let* () = Block.new_block env target_title in
    let* () = Util.input_command env "Add property" in
    let* () = Pw.click env "input[placeholder]" in
    let* () = Util.input env property_name in
    let* () = Pw.click_l (Util.get_by_text env "New option:" false) in
    let* () =
      Pw.click_l
        (Ls_locator.and_l
           (Pw.q env "span")
           (Util.get_by_text env "Text" true))
    in
    let* () =
      Pw.click env
        (Printf.sprintf ".property-pair:has-text('%s') > .ls-block"
           property_name)
    in
    let* () = Util.input env "Initial value" in
    let* () = Keyboard.esc env in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf ".property-pair:has-text('%s'):has-text('Initial value')"
           property_name)
    in
    let* _ = E2e_assert.selected_block_text env "Initial value" in
    let* () = Ls_page.goto_page env property_name in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:target_title
           ".ls-view-body")
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:target_title
           ".ls-view-body")
    in
    let* () = Ls_page.goto_page env owner_page in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf
           ".property-pair:has-text('%s'):has-text('Initial value')"
           property_name)
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:"Initial value"
           ".property-pair .property-value .block-content")
    in
    let* () = Util.wait_editor_visible env in
    let* () = Keyboard.press env "ControlOrMeta+a" in
    let* () = Playwright.press_sequentially (Pw.q env ".ed-input:focus") "Updated value" in
    let* () = Keyboard.esc env in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf ".property-pair:has-text('%s'):has-text('Updated value')"
           property_name)
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env
           ~has_text:property_name
           ".property-k")
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env
           ~has_text:"Delete property from node"
           "[role='menuitem']")
    in
    let* () =
      Pw.click env "[role='alertdialog'] button:has-text('Delete')"
    in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf ".property-pair:has-text('%s')" property_name)
        0
    in
    let* () = Ls_page.goto_page env property_name in
    let* () =
      E2e_assert.have_count_l
        (Ls_locator.filter env
           ~has_text:target_title
           ".ls-view-body")
        0
    in
    Fixtures.validate_graph env)

let picker_chosen_label env =
  let* t =
    Pw.maybe
      (Util.get_text env
         ".ls-property-dialog .lui-list-item[data-highlighted]")
  in
  Js.Promise.resolve (String.trim (Option.value ~default:"" t))

let () =
  if Util.is_main "test_property_basic.js" then
  Fest.Promise.test "keyboard-highlight-selects-property-test" (fun () ->
    (* Recently created properties change the top results and can open
       a calendar or an inline editor instead of the value picker. *)
    Fixtures.with_page_open (fun env ->
      let* _ = E2e_assert.graph_loaded env in
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_blocks env [ (Const.text "picker target") ] in
      let* () =
        Keyboard.press env
          (if Config.mac then "ControlOrMeta+p" else "Control+Alt+p")
      in
      let* () =
        Pw.wait_for env
          ".ls-property-dialog .lui-list-item[data-highlighted]"
      in
      let* first_label = picker_chosen_label env in
      let* () = Keyboard.arrow_down env in
      let* () = Util.wait_timeout env 100. in
      let* highlighted = picker_chosen_label env in
      Fest.equal (first_label <> "") true Fest.expect;
      Fest.equal (first_label <> highlighted) true Fest.expect;
      let* () = Keyboard.enter env in
      let* _ =
        E2e_assert.is_visible_l
          (Playwright.locator_first
             (Ls_locator.or_ env
                (Printf.sprintf ".ls-property-dialog input[placeholder='Set %s']"
                   highlighted)
                ".ls-property-dialog [data-type]"))
      in
      let* () =
        E2e_assert.have_count env
          (Printf.sprintf ".ls-property-dialog input[placeholder='Set %s']"
             first_label)
          0
      in
      Fixtures.validate_graph env))

let () =
  if Util.is_main "test_property_basic.js" then
  Fest.Promise.test "drag-select and delete text property blocks" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Pw.eval_js env {|
      (async () => {
        const api = window.logseq.api
        const page = await api.get_current_page()
        await api.upsert_block_property(page.uuid, 'Highlights', ['Alpha', 'Beta', 'Gamma'],
          {schema: {type: 'default', cardinality: 'many'}})
      })()
    |} in
    let value title = Ls_locator.filter env ~has_text:title ".property-value-panel .block-content" in
    let* () = Pw.drag_to ~steps:16 (value "Beta") (value "Gamma") in
    let* () = E2e_assert.have_count env ".property-value-panel .ls-block.selected" 2 in
    let* () = Keyboard.backspace env in
    let* () = E2e_assert.have_count env ".property-value-panel .ls-block[data-blockid]" 1 in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible_l (value "Alpha") in
    let* () = E2e_assert.have_count env ".property-value-panel .ls-block[data-blockid]" 1 in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_property_basic.js" then
  Fest.Promise.test "text property children edit, move, drag and fold like outline blocks" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Pw.eval_js env {|
      (async () => {
        const api = window.logseq.api
        const page = await api.get_current_page()
        const parent = await api.append_block_in_page(page.uuid, 'Parent')
        await api.upsert_block_property(parent.uuid, 'Description', 'Value')
      })()
    |} in
    let root = ".property-value-panel .ls-block[data-block-title='Value']" in
    let* _ = E2e_assert.is_visible env root in
    let* () = Pw.eval_js_arg env {|
      async selector => {
        const api = window.logseq.api
        const uuid = document.querySelector(selector).dataset.blockid
        const child = await api.insert_block(uuid, 'First')
        await api.insert_block(child.uuid, 'Second', {sibling: true})
      }
    |} root in
    let* _ = E2e_assert.is_visible env
      ".ls-block[data-block-title='Parent'] > .ls-block-content-indent > .block-children-indent-guide" in
    let* _ = E2e_assert.is_visible env (root ^ " .block-children-indent-guide") in
    let child name = root ^ " .ls-block[data-block-title='" ^ name ^ "']" in
    let ordered a b = E2e_assert.is_visible env
      (child a ^ " + .ls-block[data-block-title='" ^ b ^ "']") in
    let* _ = ordered "First" "Second" in
    let* () = Pw.click env (child "First" ^ " .block-title-wrap") in
    let* _ = E2e_assert.is_visible env (child "First" ^ " .ed-input:focus") in
    let* () = E2e_assert.have_count env ".ls-block.selected" 0 in
    let* () = Keyboard.meta_shift_arrow_down env in
    let* _ = ordered "Second" "First" in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.is_visible env (child "First" ^ ".selected") in
    let* () = Keyboard.esc env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = ordered "Second" "First" in
    let bullet name = Pw.q env (child name ^ " .bullet-container") in
    let* () = Pw.drag_to ~steps:16 (bullet "Second") (bullet "First") in
    let* _ = ordered "First" "Second" in
    let* () = Pw.click env (root ^ " .block-control >> nth=0") in
    let* () = E2e_assert.have_count env (child "First") 0 in
    let* () = Pw.click env (root ^ " .block-control >> nth=0") in
    let* _ = ordered "First" "Second" in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = ordered "First" "Second" in
    let* () = Pw.click env (child "Second" ^ " .block-title-wrap") in
    let* () = Util.move_cursor_to_end env in
    let* () = Pw.press_all env ["Enter"; "Enter"; "x"; "y"] in
    let* _ = E2e_assert.is_visible env (root ^ " .ed-input:focus") in
    let* () = Keyboard.esc env in
    let* _ = ordered "" "xy" in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = ordered "" "xy" in
    Fixtures.validate_graph env)

let () =
  if Util.is_main "test_property_basic.js" then
  Fest.Promise.test "drag a text value to the top without leaving its property" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = Pw.eval_js env {|
      (async () => {
        const api = window.logseq.api
        const page = await api.get_current_page()
        const parent = await api.append_block_in_page(page.uuid, 'Parent')
        await api.upsert_block_property(parent.uuid, 'Reading notes', ['Alpha', 'Beta', 'Gamma'],
          {schema: {type: 'default', cardinality: 'many'}})
      })()
    |} in
    let value title = ".property-value-panel .ls-block[data-block-title='" ^ title ^ "']" in
    let* _ = E2e_assert.is_visible env (value "Gamma") in
    let* () = Pw.drag_to ~steps:16 ~target_x:8 ~target_y:3
      (Pw.q env (value "Gamma" ^ " .bullet-container")) (Pw.q env (value "Alpha")) in
    let order = value "Gamma" ^ " + .ls-block[data-block-title='Alpha'] + .ls-block[data-block-title='Beta']" in
    let* _ = E2e_assert.is_visible env order in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ = E2e_assert.is_visible env order in
    Fixtures.validate_graph env)
