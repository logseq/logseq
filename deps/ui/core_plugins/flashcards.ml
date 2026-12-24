open Logseq
module F = Fsrs_sched

let state = "logseq.property.fsrs/state"
let due = "logseq.property.fsrs/due"
let ratings =
  [ F.Again, "1", "var(--rx-red-10)"
  ; Hard, "2", "var(--rx-purple-10)"
  ; Good, "3", "hsl(200 97% 37%)"
  ; Easy, "4", "var(--rx-green-10)" ]

let actions = Json.Array (Array.of_list (List.map (fun (rating, shortcut, color) ->
  let id = F.string_of_rating rating in
  Json.Object ["id", String id; "label", String ("flashcard.rating/" ^ id);
               "shortcut", String shortcut; "color", String color]) ratings))

let view input =
  let cloze = flag (member "cloze" input) and phase = string (member "phase" input) in
  let next = match phase with
    | "init" -> if cloze then "show-cloze" else "show-answer"
    | "show-cloze" -> if cloze then "show-answer" else "init"
    | "show-answer" -> "init"
    | _ -> invalid_arg "Invalid review phase" in
  let buttons = if phase = "show-answer" then List.map (fun (r, _, _) ->
    Json.String (F.string_of_rating r)) ratings else [] in
  let prompt = match next with
    | "show-cloze" -> Json.String "flashcard.review/show-clozes"
    | "show-answer" -> Json.String "flashcard.review/show-answers"
    | _ -> Json.Null in
  Json.Object ["prompt", prompt; "next", String next; "children", Bool (phase = "show-answer");
               "reveal", Bool (phase <> "init"); "actions", Array (Array.of_list buttons)]

let with_card f input =
  let now = Int64.of_float (number (member "now" input)) in
  let props = Workspace_properties.decode (member "properties" input) in
  let timestamp key = Option.bind (Wire.get props key) F.ms_of_wire in
  let previous = Option.value (Wire.get props state) ~default:Wire.Nil in
  let card = F.card_of_property_wire previous (timestamp due)
      ~created_at:(timestamp "block/created-at") ~now |> Option.get in
  f ~now card input

let preview = with_card (fun ~now card _ ->
  Json.Array (Array.of_list (List.map (fun s -> Json.String s) (F.due_labels ~now card))))

let apply = with_card (fun ~now card input ->
  let rating = Option.get (F.rating_of_string (string (member "action" input))) in
  let next = F.next_card ~now card rating in
  Workspace_properties.encode (Wire.Map [
    Wire.kw state, F.state_wire ~rating next;
    Wire.kw due, Wire.Int64 next.due ]))

let () = define_pane "logseq.flashcards" ~slots:[|"progress"; "review"|]
  ~properties:[|state; due|] ~actions ~view ~preview ~apply
