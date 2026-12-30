open Workspace_bench
module P = S.Pane
module F = Fsrs_sched

let check ok message = if not ok then failwith message
let now = 1_800_000_000_000L
let empty = Wire.Map []
let fields patch = Wire.Map (List.map (fun (k,v) -> Wire.kw k,v) patch)
let pane = lazy (P.describe "logseq.flashcards")
let grade block rating = P.patch (Lazy.force pane) ~now ~action:rating block |> fields

let regressions () =
  let pane = Lazy.force pane in
  let view = Cards_state.review_view true "init" in
  check (view.next = "show-cloze" && not view.children && not view.reveal) "hidden answer";
  let answer = Cards_state.review_view true "show-answer" in
  check (answer.children && answer.reveal && List.length answer.actions = 4) "review controls";
  let rec review card properties at = function
    | [] -> ()
    | rating :: rest ->
        let expected = F.next_card ~now:at card rating in
        let key = F.string_of_rating rating in
        check (P.preview pane ~now:at properties = F.due_labels ~now:at card) "FSRS intervals";
        let patch = P.patch pane ~now:at ~action:key properties |> fields in
        let state = Option.get (Wire.get patch "logseq.property.fsrs/state") in
        let due = Option.bind (Wire.get patch "logseq.property.fsrs/due") F.ms_of_wire in
        let actual = Option.get (F.card_of_property_wire state due ~created_at:None ~now:at) in
        check (actual.due = expected.due && actual.cstate = expected.cstate &&
          actual.reps = expected.reps && actual.lapses = expected.lapses &&
          abs_float (expected.stability -. actual.stability) < 0.000001 &&
          Wire.get state "logseq/last-rating" = Some (Keyword key)) "FSRS state";
        review expected patch expected.due rest in
  review (F.new_card ~now) empty now F.[Again; Hard; Good; Easy; Again; Good; Hard];
  let large title = Wire.Map [Wire.kw "block/title", String title;
                        Wire.kw "block/children", Array (List.init 10000 (fun n -> Wire.Int n))] in
  let check_title title =
    let block = large title in
    check (P.input pane ~now block = P.input pane ~now empty) "block content escaped the projection";
    check (grade block "good" = grade empty "good") "content changed the schedule" in
  let title = String.make 1_000_000 'x' in
  check_title title;
  check_title ("é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷" ^ title)

let benchmarks () =
  let card = grade empty "good" in
  let pane = Lazy.force pane in
  bench "grade" pane.key "apply" (("action", Json.String "good") :: P.input pane ~now card)
    (fun () -> grade card "good")

let () =
  regressions ();
  if Sys.getenv_opt "LOGSEQ_WORKSPACE_BENCH" = Some "1" then benchmarks ()
