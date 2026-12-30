open Test_check
open Plugin_test

let wmap kvs = Wire.Map (List.map (fun (k, v) -> (Wire.kw k, v)) kvs)

let test_cards_state () =
  check "cards elems"
    (Wire.elems (Wire.Set [ Wire.Int 1 ]) = [ Wire.Int 1 ]);
  check "cards elems other" (Wire.elems Wire.Nil = []);
  (* uuid refs -> names; spaced names keep [[..]] *)
  check "refs_to_names"
    (Cards_state.refs_to_names "x [[u1]] #[[u2]] and #u3"
       [ ("u1", "A"); ("u2", "B C"); ("u3", "D") ]
     = "x [[A]] #[[B C]] and #u3");
  check "refs_to_names untouched"
    (Cards_state.refs_to_names "plain" [ ("u", "T") ] = "plain");
  let title = {js|é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷|js} in
  let tag = title ^ " B" in
  check "Unicode prose and titles survive reference expansion"
    (Cards_state.refs_to_names (title ^ " [[u1]] #[[u2]] and #u3")
       [("u1", title); ("u2", tag); ("u3", title)]
     = title ^ " [[" ^ title ^ "]] #[[" ^ tag ^ "]] and #u3");
  check "Unicode without references stays unchanged"
    (Cards_state.refs_to_names title [("u", tag)] = title);
  let saved = !model_stub in
  let previous_cards = !Cards_state.st_ref in
  let source = Signal.(value (state (scheduler ()) Model.initial)) in
  let cards = Cards_state.init source in
  Fun.protect
    ~finally:(fun () ->
      Cards_state.close cards;
      model_stub := saved;
      Cards_state.st_ref := previous_cards)
    (fun () ->
       let pane_cards = Cards_state.create (Signal.scheduler ()) in
       model_stub := Model.initial;
       Cards_state.start_all_cards pane_cards;
       check "embedded review starts in the all-cards scope"
         (Runtime.signal_get pane_cards.Cards_state.status = Cards_state.Ready
          && Runtime.signal_get pane_cards.Cards_state.sel = -1
          && !(pane_cards.Cards_state.selected_deck_eid) = None);
       Cards_state.close pane_cards;
       model_stub := {Model.initial with Model.graph_config =
         Wire.Map [ Wire.kw "feature/enable-flashcards?", Wire.Bool false ]};
       Cards_state.open_cards None;
       check "disabled flashcards block the modal entry point"
         (Runtime.signal_get cards.Cards_state.status = Cards_state.Closed);
       Cards_state.start_all_cards pane_cards;
       Runtime.signal_set pane_cards.Cards_state.phase "init";
       Cards_state.advance_phase pane_cards;
       Cards_state.select_deck pane_cards 0;
       check "disabled flashcards gate pane startup and review callbacks"
         (Runtime.signal_get pane_cards.Cards_state.status = Cards_state.Closed
          && Runtime.signal_get pane_cards.Cards_state.phase = "init"
          && Runtime.signal_get pane_cards.Cards_state.sel = -1))

let test_shared_card_grade suffix ~finish =
  let with_suffix text = text ^ suffix in
  let saved = !model_stub and previous_worker = !Runtime.worker in
  model_stub := {Model.initial with repo=Some (with_suffix "shared-review")};
  let block = wmap ["db/id", Wire.Int 42; "block/title", Wire.String (with_suffix "Question");
                    "block/uuid", Wire.Uuid "34284146-ab13-418f-95f2-ab3628b05131";
                    "block/created-at", Wire.Int 1000] in
  let writes = ref 0 in
  ignore (Fake_worker.install (fun name _ -> match name with
    | "thread-api/get-fsrs-due-card-block-ids" -> Wire.Array [Wire.Int 42]
    | "thread-api/get-blocks" -> Wire.Array [wmap ["id", Wire.Int 42; "block", block]]
    | "thread-api/pull" -> block
    | "thread-api/apply-outliner-ops" -> incr writes; wmap []
    | _ -> Wire.Array []));
  let pane () = Cards_state.create (Signal.scheduler ()) in
  let first = pane () and second = pane () in
  List.iter Cards_state.start_all_cards [first; second];
  let settle f = ignore (Js.Global.setTimeout ~f 0) in
  settle (fun () ->
    List.iter Cards_state.advance_phase [first; second];
    Cards_state.rate first "good";
    check "A pending grade disables ratings in both panes"
      (Runtime.signal_get first.grading && Runtime.signal_get second.grading);
    Cards_state.rate second "easy";
    (* Re-enter the same deck before the asynchronous write completes. *)
    Cards_state.start_all_cards first;
    settle (fun () ->
      check "Concurrent ratings write one schedule" (!writes = 1);
      check "Both the reopened deck and its sibling finish the card"
        (List.for_all (fun (st : Cards_state.t) ->
           Runtime.signal_get st.pos = 1 && not (Runtime.signal_get st.grading)) [first; second]);
      List.iter Cards_state.close [first; second];
      Runtime.worker := previous_worker;
      model_stub := saved;
      finish ()))

let test_cards_retry suffix ~finish =
  let with_suffix text = text ^ suffix in
  let saved = !model_stub and previous_cards = !Cards_state.st_ref
  and previous_worker = !Runtime.worker in
  Cards_state.st_ref := None;
  model_stub := {Model.initial with repo=Some (with_suffix "flashcards-retry-fixture")};
  let cards = Cards_state.init Signal.(value (state (scheduler ()) Model.initial)) in
  let fail_decks = ref true in
  let worker = Fake_worker.install (fun name _ ->
    if name = "thread-api/get-fsrs-card-block-ids" then Wire.Int 0 else Wire.Array []) in
  Runtime.worker := Some {worker with invoke_fn=(fun name args ->
      if name = "thread-api/q" && !fail_decks then
        Js.Promise.reject (Failure (with_suffix "deck fixture unavailable"))
      else worker.invoke_fn name args)};
  Cards_state.open_cards None;
  check "Flashcards waits for the first result before showing the modal"
    (Runtime.signal_get cards.Cards_state.status = Cards_state.Opening);
  ignore (Js.Global.setTimeout ~f:(fun () ->
    check "A rejected deck load leaves Flashcards open with a retry state"
      (Runtime.signal_get cards.Cards_state.status = Cards_state.Failed);
    fail_decks := false;
    Cards_state.reload cards;
    ignore (Js.Global.setTimeout ~f:(fun () ->
      check "Retry distinguishes an empty deck from a failed load"
        (Runtime.signal_get cards.Cards_state.status = Cards_state.Ready
         && not (Runtime.signal_get cards.Cards_state.has_cards));
      Cards_state.close cards;
      Cards_state.open_cards None;
      model_stub := {Model.initial with repo=Some (with_suffix "another-graph")};
      ignore (Js.Global.setTimeout ~f:(fun () ->
        check "A pending flashcard session closes when the graph changes"
          (Runtime.signal_get cards.Cards_state.status = Cards_state.Closed);
        Cards_state.st_ref := previous_cards;
        Runtime.worker := previous_worker;
        model_stub := saved;
        finish ()) 0)) 0)) 0)

let test_fsrs_timestamp_roundtrip ~check =
  List.iter (fun now ->
    List.iter (fun rating ->
      let card = Fsrs_sched.next_card ~now (Fsrs_sched.new_card ~now) rating in
      let state = Fsrs_sched.state_wire ~rating card in
      let restored = Fsrs_sched.card_of_property_wire state (Some card.due)
        ~created_at:None ~now in
      check
        ("FSRS rating state preserves epoch milliseconds: " ^ Int64.to_string now
         ^ " " ^ Fsrs_sched.string_of_rating rating)
        (Wire.get state "due" = Some (Wire.Int64 card.due)
         && Wire.get state "last-repeat" = Some (Wire.Int64 now)
         && restored = Some card))
      Fsrs_sched.[Again; Hard; Good; Easy])
    [1793824014528L; 2208988800000L]

let () = run (fun ~finish ->
  test_fsrs_timestamp_roundtrip ~check;
  test_cards_state ();
  let exercise suffix ~finish =
    test_cards_retry suffix ~finish:(fun () -> test_shared_card_grade suffix ~finish) in
  exercise "" ~finish:(fun () -> exercise {js|é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷|js} ~finish))
