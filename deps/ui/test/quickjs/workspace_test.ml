module S = Workspace_sdk
module P = S.Pane
module L = S.Layout
module F = Fsrs_sched

let check ok message = if not ok then failwith message
let now = 1_800_000_000_000L
let empty = Wire.Map []
let fields patch = Wire.Map (List.map (fun (k,v) -> Wire.kw k,v) patch)
let pane = lazy (P.describe "logseq.flashcards")
let grade block rating = P.patch (Lazy.force pane) ~now ~action:rating block |> fields

let contributions () =
  let open Workspace_providers in
  let invoke () = S.Tab.badge ~id:3 ~index:0 ~active:true ~paired:false ~closable:true in
  let badge value _ = Some (Json.Object ["badge", String value]) in
  let remove_a = Tab.install "first/badge" (badge "A") in
  let remove_b = Tab.install "second/badge" (badge "B") in
  let select id = (Option.get (Tab.contribution id)).select () in
  check (invoke () = Some "B") "latest tab provider";
  select "first";
  check (invoke () = Some "A") "explicit provider selection";
  select "first";
  check (invoke () = None) "reset tab badge to built-in";
  select "second";
  remove_b ();
  check (invoke () = Some "A") "provider fallback after unload";
  let attempts = ref 0 in
  let remove_bad = Tab.install "broken/badge" (fun _ ->
    incr attempts; if !attempts = 1 then None else badge "fixed" ()) in
  check (invoke () = Some "A" && invoke () = Some "A" && !attempts = 1) "failed slot must stay inactive";
  check ((Option.get (Tab.contribution "broken")).status = Rejected "badge") "missing slot error";
  select "broken";
  check (invoke () = Some "fixed") "slot retry";
  remove_bad (); remove_a ();
  check (invoke () = None && Tab.contribution "broken" = None) "unload must clear status";
  let actions = ["again"; "hard"; "good"; "easy"] in
  let present order _ = Some (Json.Object [
    "ratings", Array (Array.of_list (List.map (fun name -> Json.String name) order));
    "showIntervals", Bool true]) in
  let reversed = List.rev actions in
  let remove = Answer_footer.install "study/ratings" (present reversed) in
  let run show_due = S.Answer_footer.presentation ~actions ~show_due in
  check (run false = (reversed, false) && run true = (reversed, true)) "preserve split interval policy";
  let invalid = Answer_footer.install "invalid/ratings" (present ["easy"; "easy"]) in
  check (run true = (reversed, true)) "invalid rating order must fall back";
  invalid (); remove ();
  check (run true = (actions, true)) "restore native controls"

let regressions () =
  let overflows width =
    (L.tabs ~count:2 ~active:0 ~width:(Some width) ~previous:0).show_more in
  check (overflows 215 && not (overflows 216) && not (overflows 217)) "tab overflow boundary";
  let tabs = L.tabs ~count:1000 ~active:980 ~width:(Some 1200) ~previous:0 in
  check (tabs.first + tabs.count = 981 && tabs.show_more && tabs.show_new) "active tab";
  let widths = L.arrange ~width:1200 [0.5; 0.5] in
  check (widths = [0,598; 603,597]) "rounded positions";
  check (L.arrange ~width:800 [0.1;0.9] = [0,320;325,475]) "minimum width";
  check (L.canvas ~tiled:true ~tool:false = `Panes) "split canvas";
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
  let large = Wire.Map [Wire.kw "block/title", String (String.make 1_000_000 'x');
                        Wire.kw "block/children", Array (List.init 10000 (fun n -> Wire.Int n))] in
  check (P.input pane ~now large = P.input pane ~now empty) "block content escaped the projection";
  check (grade large "good" = grade empty "good") "content changed the schedule";
  print_endline "PASS linked Melange workspace providers"

let bench name key method_ input run =
  let payload = S.request key method_ input in
  let reply = Workspace_runtime.dispatch payload in
  for _ = 1 to 20 do ignore (run ()) done;
  let samples = Array.make 501 0. in
  let before = Gc.allocated_bytes () in
  for i = 0 to Array.length samples - 1 do
    let start = Unix.gettimeofday () in
    ignore (Sys.opaque_identity (run ()));
    samples.(i) <- 1e6 *. (Unix.gettimeofday () -. start)
  done;
  let allocated = (Gc.allocated_bytes () -. before) /. float (Array.length samples) in
  Array.sort Float.compare samples;
  Printf.printf "%s: %d B in, %d B out, median %.1f us, p95 %.1f us, OCaml %.0f B/call\n%!"
    name (String.length payload) (String.length reply) samples.(250) samples.(475) allocated

let benchmarks () =
  List.iter (fun count ->
    let active = count - 1 in
    bench (Printf.sprintf "%d tabs" count) "logseq.layout" "tabs"
      ["count", S.int count; "active", S.int active; "previous", S.int 0; "width", S.int 1200]
      (fun () -> L.tabs ~count ~active ~previous:0 ~width:(Some 1200))) [1;100;1000];
  List.iter (fun count ->
    let shares = List.init count (fun _ -> 1. /. float count) in
    bench (Printf.sprintf "%d panes" count) "logseq.layout" "arrange"
      ["width", S.int 1440; "shares", Array (Array.of_list (List.map (fun n -> Json.Number n) shares))]
      (fun () -> L.arrange ~width:1440 shares)) [2;10;50;100];
  let card = grade empty "good" in
  let pane = Lazy.force pane in
  bench "grade" pane.key "apply" (("action", Json.String "good") :: P.input pane ~now card)
    (fun () -> grade card "good")

let () =
  contributions ();
  regressions ();
  if Sys.getenv_opt "LOGSEQ_WORKSPACE_BENCH" = Some "1" then benchmarks ()
