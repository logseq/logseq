(** Port of flashcards_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let open_flashcards env =
  let* () = Util.double_esc env in
  let* visible = Pw.visible env ".flashcards-nav" in
  let* () =
    if not visible then
      let* () = Pw.click env "#left-menu" in
      Pw.wait_for env ".flashcards-nav"
    else Js.Promise.resolve ()
  in
  let* (ready : bool) =
    Pw.eval_js env
      {|new Promise(resolve => {
          const observer = new MutationObserver(() => {
            const modal = document.querySelector('#cards-modal');
            if (!modal) return;
            observer.disconnect();
            resolve(modal.querySelector('[role="combobox"]')?.innerText === 'All cards'
              && /\d+\/\d+/.test(modal.innerText) && !!modal.querySelector('#card-answers'));
          });
          observer.observe(document.body, {subtree: true, childList: true});
          document.querySelector('.flashcards-nav button').click();
        })|}
  in
  Fest.equal ready true Fest.expect;
  E2e_assert.is_visible env "#cards-modal"

let select_cards_option env label =
  let* () = Pw.click env "#cards-modal [role='combobox']" in
  Pw.click_l (Pw.get_by_role env ~name:label "option")

let click_flashcards_plus env = Pw.click env "#ls-cards-add"

let page_name_arg = function Some n -> Api.str n | None -> Api.null

let setup_flashcards_data env ~page_name ~tag_a ~tag_b ~card_a ~card_b ~query_a
    ~query_b =
  let* _ =
    Api.ls_api_call env "editor.appendBlockInPage"
      [| page_name_arg page_name; Api.str (card_a ^ " #Card #" ^ tag_a) |]
  in
  let* _ =
    Api.ls_api_call env "editor.appendBlockInPage"
      [| page_name_arg page_name; Api.str (card_b ^ " #Card #" ^ tag_b) |]
  in
  let* cards =
    Api.ls_api_call env "editor.getTag" [| Api.str "logseq.class/Cards" |]
  in
  let cards_id =
    match Api.get_id cards () with
    | Some n -> float_of_int n
    | None -> failwith "cards id missing"
  in
  let* cards_a =
    Api.ls_api_call env "editor.appendBlockInPage"
      [| page_name_arg page_name;
         Api.str "Cards A";
         Api.obj [ ("properties", Api.obj [ ("block/tags", Api.arr [| Api.num cards_id |]) ]) ] |]
  in
  let* cards_b =
    Api.ls_api_call env "editor.appendBlockInPage"
      [| page_name_arg page_name;
         Api.str "Cards B";
         Api.obj [ ("properties", Api.obj [ ("block/tags", Api.arr [| Api.num cards_id |]) ]) ] |]
  in
  let query_a_id : Js.Json.t =
    Option.get (Js.Nullable.toOption (Api.get cards_a ":logseq.property/query"))
  in
  let query_b_id : Js.Json.t =
    Option.get (Js.Nullable.toOption (Api.get cards_b ":logseq.property/query"))
  in
  let* _ =
    Api.ls_api_call env "editor.updateBlock"
      [| query_a_id; Api.str query_a |]
  in
  Api.ls_api_call env "editor.updateBlock"
    [| query_b_id; Api.str query_b |]

let get_page_name env =
  let* page = Api.ls_api_call env "editor.getCurrentPage" [||] in
  Js.Promise.resolve (Api.get_string page "name")

let set_flashcards_enabled env enabled =
  let* _ =
    Api.ls_api_call env "app.setCurrentGraphConfigs"
      [| Api.obj [ "feature/enable-flashcards?", Api.bool enabled ] |]
  in
  let* _ =
    Playwright.wait_for_function (Env.page env)
      (Printf.sprintf
         "async () => (await logseq.api.get_user_configs()).enabledFlashcards === %s"
         (if enabled then "true" else "false"))
  in
  Js.Promise.resolve ()

let press_flashcards_shortcut env first_key second_key =
  let* () = Util.double_esc env in
  let* _ = E2e_assert.in_normal_mode env in
  let* () = Keyboard.press env first_key in
  Keyboard.press env second_key

let exact_menu_option_visible env text =
  Pw.eval_js_arg env
    "text => [...document.querySelectorAll('#ui__ac a.menu-link .ls-ac-node-row')].some(el => el.textContent.trim() === text && el.offsetParent !== null)"
    text

let assert_card_tag_suggestions env query enabled =
  let* () = Util.double_esc env in
  let* journal_name = Ls_page.get_page_name env in
  let* note =
    Api.ls_api_call env "editor.appendBlockInPage"
      [| Api.str journal_name; Api.str "Sample note" |]
  in
  let note_uuid = Option.value ~default:"" (Api.get_uuid note ()) in
  let* () =
    Pw.click env
      (Printf.sprintf "#ls-block-%s .block-content" note_uuid)
  in
  let* () = Util.move_cursor_to_end env in
  let* () = Util.press_seq ~delay:20. env (" #" ^ query) in
  let sample = Ls_locator.filter env "#ui__ac a.menu-link" ~has_text:"Card sample" in
  let* _ = E2e_assert.is_visible_l sample in
  let* card_visible = exact_menu_option_visible env "Card" in
  let* cards_visible = exact_menu_option_visible env "Cards" in
  Fest.equal card_visible enabled Fest.expect;
  Fest.equal cards_visible enabled Fest.expect;
  let* () = Pw.click_l sample in
  Util.double_esc env

let flashcards_feature_flag_body env =
  let* _ = Api.ls_api_call env "editor.createTag" [| Api.str "Card sample" |] in
  let* journal_name = Ls_page.get_page_name env in
  let* cards =
    Api.ls_api_call env "editor.getTag" [| Api.str "logseq.class/Cards" |]
  in
  let cards_id =
    match Api.get_id cards () with
    | Some id -> float_of_int id
    | None -> failwith "cards id missing"
  in
  let* deck =
    Api.ls_api_call env "editor.appendBlockInPage"
      [| Api.str journal_name; Api.str "Sample deck";
         Api.obj [ "properties", Api.obj [ "block/tags", Api.arr [| Api.num cards_id |] ] ] |]
  in
  let deck_uuid = Option.value ~default:"" (Api.get_uuid deck ()) in
  let practice =
    Ls_locator.filter env
      (Printf.sprintf "#ls-block-%s button" deck_uuid)
      ~has_text:"Practice"
  in
  let* _ = E2e_assert.is_visible_l practice in
  let* () = set_flashcards_enabled env false in
  let* _ = E2e_assert.is_hidden_l practice in
  let rec assert_shortcuts_hidden = function
    | [] -> Js.Promise.resolve ()
    | (first_key, second_key) :: rest ->
        let* () = press_flashcards_shortcut env first_key second_key in
        let* _ = E2e_assert.is_hidden env "#cards-modal" in
        assert_shortcuts_hidden rest
  in
  let* () = assert_shortcuts_hidden [ "g", "f"; "t", "c" ] in
  let* () = assert_card_tag_suggestions env "" false in
  let* () = Pw.refresh env in
  let* _ = E2e_assert.graph_loaded env in
  let* () = assert_card_tag_suggestions env "card" false in
  let* () = set_flashcards_enabled env true in
  let* _ = E2e_assert.is_visible_l practice in
  let rec assert_shortcuts_visible = function
    | [] -> Js.Promise.resolve ()
    | (first_key, second_key) :: rest ->
        let* () = press_flashcards_shortcut env first_key second_key in
        let* _ = E2e_assert.is_visible env "#cards-modal" in
        let* () = Keyboard.esc env in
        let* _ = E2e_assert.is_hidden env "#cards-modal" in
        assert_shortcuts_visible rest
  in
  let* () = assert_shortcuts_visible [ "g", "f"; "t", "c" ] in
  assert_card_tag_suggestions env "card" true

let () =
  Fest.Promise.test "flashcards-feature-flag-gates-shortcuts-and-tags-test" (fun () ->
    let* env = env in
    let run () = flashcards_feature_flag_body env in
    run ()
    |> Js.Promise.then_ (fun () ->
        let* () = set_flashcards_enabled env true in
        Fixtures.validate_graph env)
    |> Js.Promise.catch (fun error ->
        let* () = set_flashcards_enabled env true in
        Playwright.throw_error error))

let () =
  Fest.Promise.test "flashcards-plus-and-switching-test" (fun () ->
    let* env = env in
    let* () = Util.goto_journals env in
    let tag_a = Const.name "fc-tag-a" in
    let tag_b = Const.name "fc-tag-b" in
    let card_a = Const.name "Card A" in
    let card_b = Const.name "Card B" in
    let query_a = "[[" ^ tag_a ^ "]]" in
    let query_b = "[[" ^ tag_b ^ "]]" in
    let* page_name = get_page_name env in
    let* _ =
      setup_flashcards_data env ~page_name ~tag_a ~tag_b ~card_a ~card_b
        ~query_a ~query_b
    in
    let* _ = open_flashcards env in
    let* () = click_flashcards_plus env in
    let* () = Pw.wait_for env ".ls-block .tag:has-text('Cards')" in
    let* _ = open_flashcards env in
    let* () = select_cards_option env "Cards A" in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf "#cards-modal .ls-card :text('%s')" card_a)
    in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf "#cards-modal .ls-card :text('%s')" card_b)
        0
    in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"1/1"
           "#cards-modal .ls-desc")
    in
    let* () = select_cards_option env "Cards B" in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf "#cards-modal .ls-card :text('%s')" card_b)
    in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf "#cards-modal .ls-card :text('%s')" card_a)
        0
    in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"1/1"
           "#cards-modal .ls-desc")
    in
    let* () = select_cards_option env "All cards" in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"1/2"
           "#cards-modal .ls-desc")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test
    "flashcards-untitled-cards-block-lists-by-query-page-names-test" (fun () ->
    let* env = env in
    let tag_a = Const.name "fc-tag-a" in
    let card_a = Const.name "Card A" in
    let query_a = "[[" ^ tag_a ^ "]]" in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.is_hidden env "#cards-modal" in
    let* () = Util.goto_journals env in
    let* page_name = get_page_name env in
    let* cards =
      Api.ls_api_call env "editor.getTag" [| Api.str "logseq.class/Cards" |]
    in
    let cards_id =
      match Api.get_id cards () with
      | Some n -> float_of_int n
      | None -> failwith "cards id missing"
    in
    let* untitled_cards =
      Api.ls_api_call env "editor.appendBlockInPage"
        [| page_name_arg page_name;
           Api.str "";
           Api.obj [ ("properties", Api.obj [ ("block/tags", Api.arr [| Api.num cards_id |]) ]) ] |]
    in
    let query_id : Js.Json.t =
      Option.get
        (Js.Nullable.toOption
           (Api.get untitled_cards ":logseq.property/query"))
    in
    let* _ =
      Api.ls_api_call env "editor.updateBlock"
        [| query_id; Api.str query_a |]
    in
    let* _ = open_flashcards env in
    let* () = Pw.click env "#cards-modal [role='combobox']" in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:query_a
           "[role='option']")
    in
    let uuid_re =
      Js.Re.fromString
        "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    in
    let* () =
      E2e_assert.have_count_l
        (Ls_locator.filter env ~has_text:uuid_re "[role='option']")
        0
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:query_a
           "[role='option']")
    in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf "#cards-modal .ls-card :text('%s')" card_a)
    in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"1/1"
           "#cards-modal .ls-desc")
    in
    Fixtures.validate_graph env)
