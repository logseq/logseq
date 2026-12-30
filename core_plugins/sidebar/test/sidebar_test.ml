open Test_check
open Plugin_test

let test_sidebar_favorite_order a b c =
  let original = [a; b; c] in
  check "favorite moves preserve every identity at the target's original index"
    (List.for_all (fun (source, target, expected) ->
       Sidebar_state.favorite_order ~source ~target original = expected)
      [ (a, c, [b; c; a])
      ; (c, a, [c; a; b])
      ; (a, b, [b; a; c])
      ; (b, a, [b; a; c])
      ; (b, b, original)
      ; ("gone", b, original)
      ; (a, "gone", original) ]
     && Sidebar_state.favorite_order ~source:a ~target:b [] = []);
  check "favorite downward outside drop moves the source to the end"
    (Sidebar_state.favorite_order_end ~source:a original = [b; c; a]
     && Sidebar_state.favorite_order_end ~source:c original = original
     && Sidebar_state.favorite_order_end ~source:"gone" original = original)

let test_sidebar_recents first second =
  let previous = Ui_services.storage_get "recent-pages" in
  Fun.protect
    ~finally:(fun () ->
      match previous with
      | Some value -> Ui_services.storage_set "recent-pages" value
      | None -> Ui_services.storage_remove "recent-pages")
    (fun () ->
      Ui_services.storage_set "recent-pages" "{}";
      List.iter (Sidebar_state.push_recent first) (List.init 16 (fun i -> i + 1));
      Sidebar_state.push_recent second 99;
      Sidebar_state.push_recent first 5;
      check "recent navigation keeps insertion order, limit and graph isolation"
        (Sidebar_state.recent_ids_of_storage first = List.init 15 (fun i -> 16 - i)
         && Sidebar_state.recent_ids_of_storage second = [99]))

let test_sidebar_state title =
  let p = page [ block "b" title ] in
  eqs "page_key uuid" "u:p" (Sidebar_state.page_key p);
  eqs "page_key dbid" "d:5"
    (Sidebar_state.page_key
       { p with Model.page_uuid = None; page_db_id = Some 5 })

(* frontend.handler.common.page-test/favorite-mutations-use-atomic-worker-commands:
   favorite writes go through the worker's atomic set-page-favorite command,
   not renderer-side transaction reconstruction. *)
let test_favorite_atomic_mutations repo ~finish =
  let scheduler = Signal.scheduler () in
  let ms =
    Signal.value
      (Signal.state scheduler
         { Model.initial with Model.repo = Some repo })
  in
  let owner = Signal.signal_owner ms in
  let st : Sidebar_state.t =
    { favorites = Signal.state owner []
    ; home_page = Signal.state owner None
    ; favorite_drop = Signal.state owner None
    ; recents = Signal.state owner []
    ; nav_checked = Signal.state owner []
    ; nav_tag_uuids = Signal.state owner []
    ; open_menu = Signal.state owner ""
    ; groups_collapsed = Signal.state owner []
    ; left_width = Signal.state owner 0.
    ; viewport_w = Signal.state owner 0.
    }
  in
  let previous_worker = !Runtime.worker
  and previous_model_signal = !Sidebar_state.model_signal
  and previous_model = !model_stub in
  let calls = ref [] in
  let favorite = ref false in
  ignore
    (Fake_worker.install (fun name args ->
         calls := !calls @ [ (name, args) ];
         (match name, args with
          | "thread-api/favorited-page?", _ -> Wire.Bool !favorite
          | "thread-api/set-page-favorite", [ _; _; Wire.Bool value ] ->
              favorite := value;
              Wire.Nil
          | _ -> Wire.Nil)));
  Sidebar_state.model_signal := Some ms;
  let uuid = "11111111-1111-1111-1111-111111111111" in
  Sidebar_state.toggle_favorite_uuid st uuid;
  cmds_after 12 (fun () ->
    Sidebar_state.unfavorite st uuid;
    cmds_after 12 (fun () ->
      let operations =
        List.filter_map
          (fun (name, args) ->
            match name, args with
            | "thread-api/favorited-page?", [ Wire.String r; Wire.Uuid u ] ->
                Some (`Read (r, u))
            | ( "thread-api/set-page-favorite"
              , [ Wire.String r; Wire.Uuid u; Wire.Bool value ] ) ->
                Some (`Write (r, u, value))
            | _ -> None)
          !calls
      in
      check "Favorite mutations read state and use atomic worker commands"
        (operations
         = [ `Read (repo, uuid); `Write (repo, uuid, true)
           ; `Write (repo, uuid, false) ]);
      let other_uuid = "22222222-2222-2222-2222-222222222222" in
      let favorite_page page_uuid =
        { (Test_check.page []) with Model.page_uuid = Some page_uuid }
      in
      Runtime.signal_set st.favorites
        [ favorite_page uuid; favorite_page other_uuid ];
      calls := [];
      model_stub := { !model_stub with Model.repo = Some repo };
      Sidebar_state.finish_favorite_drag st ~repo
        (Some
           { Sidebar_state.drop_source = other_uuid
           ; drop_target = uuid
           ; drop_placement = Drag_drop.Before
           ; drop_at_end = false });
      check "Favorite reorder optimistically applies the dropped order"
        (List.filter_map
           (fun (page : Model.page) -> page.Model.page_uuid)
           (Runtime.signal_get st.favorites)
         = [ other_uuid; uuid ]);
      cmds_after 12 (fun () ->
        check "Favorite reorder uses the atomic worker command before refreshing"
          (!calls
           = [ ( "thread-api/reorder-favorites"
               , [ Wire.String repo
                 ; Wire.Array [ Wire.Uuid other_uuid; Wire.Uuid uuid ] ] )
             ; ( "thread-api/get-favorite-pages"
               , [ Wire.String repo ] ) ]);
        Sidebar_state.model_signal := previous_model_signal;
        Runtime.worker := previous_worker;
        model_stub := previous_model;
        finish ())))

let () = run (fun ~finish ->
  let mixed = Unicode_samples.plugin_mixed in
  test_sidebar_recents "first" "second";
  test_sidebar_recents (mixed ^ Unicode_samples.e_nfc) (mixed ^ Unicode_samples.e_nfd);
  test_sidebar_favorite_order "a" "b" "c";
  test_sidebar_favorite_order Unicode_samples.e_nfc Unicode_samples.e_nfd mixed;
  test_sidebar_state "B";
  test_sidebar_state mixed;
  test_favorite_atomic_mutations "favorite-atomic-fixture" ~finish:(fun () ->
    test_favorite_atomic_mutations mixed ~finish))
