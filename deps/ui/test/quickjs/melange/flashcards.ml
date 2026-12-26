open Logseq
module Fsrs = Fsrs_sched

type phase = Question | Answer | Graded of Fsrs.card

(* A fixed review instant makes the host and plugin schedules comparable. *)
let now = 1_800_000_000_000L
let () = ignore (ready (fun () ->
  let card = Fsrs.new_card ~now in
  let phase = state Question in
  popup ~key:"flashcards" ~title:"Flashcards" (fun () ->
    let grade rating label =
      let tone = match rating with
        | Fsrs.Again -> Danger | Hard -> Warning | Good -> Info | Easy -> Success in
      action ~tone (Fsrs.string_of_rating rating ^ " - " ^ label) (fun () ->
        set phase (Graded (Fsrs.next_card ~now card rating))) in
    match get phase with
    | Question -> action_card ~title:"Capital of Japan?"
        ~actions:[| action "Reveal" (fun () -> set phase Answer) |] ()
    | Answer ->
        let buttons = List.map2 grade Fsrs.[Again; Hard; Good; Easy] (Fsrs.due_labels ~now card) in
        action_card ~title:"Capital of Japan?" ~body:"Tokyo" ~actions:(Array.of_list buttons) ()
    | Graded next -> text ("Due " ^ Int64.to_string next.due))))
