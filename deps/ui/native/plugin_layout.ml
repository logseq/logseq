module C = Lui.Custom_layout

type results = (string * Json.t, Json.t option) Hashtbl.t
type budget = {
  now : unit -> float;
  mutable remaining : float;
  mutable deferred : bool;
  mutable previous : results;
  mutable current : results;
}

(* Share the existing projection allowance across all layouts and measurement
   passes in a frame. Native measurement between calls does not spend JS time. *)
let allowance = 0.005
let create ~now =
  { now; remaining = allowance; deferred = false;
    previous = Hashtbl.create 8; current = Hashtbl.create 8 }

(* A fallback is cached like ordinary geometry. Retry deferred work with
   fresh time, reusing only calls still needed from the preceding pass.
   Idle event-loop ticks need not paint. *)
let begin_frame ?(invalidate = fun () -> ()) budget =
  budget.remaining <- allowance;
  if budget.deferred then begin
    budget.deferred <- false;
    let spare = budget.previous in
    Hashtbl.clear spare;
    budget.previous <- budget.current;
    budget.current <- spare;
    invalidate ()
  end else if Hashtbl.length budget.current > 0 then begin
    Hashtbl.clear budget.previous;
    Hashtbl.clear budget.current
  end

let callbacks = Hashtbl.create 8

let install callback ~project =
  let token = Plugin_protocol.layout_token callback in
  Hashtbl.replace callbacks token project;
  fun () -> Hashtbl.remove callbacks token

let required = function Some value -> value | None -> invalid_arg "Invalid column layout"
let number key obj = required (Json.as_number (required (Json.get key obj)))

let algorithm budget token =
  let invoke method_ fields =
    (* Look up on each call. Retained columns must never keep a runtime alive. *)
    let project = required (Hashtbl.find_opt callbacks token) in
    let request = Json.Object ["method", String method_; "input", Object fields] in
    let key = token, request in
    let cached = match Hashtbl.find_opt budget.current key with
      | Some _ as hit -> hit
      | None ->
          let hit = Hashtbl.find_opt budget.previous key in
          Option.iter (Hashtbl.replace budget.current key) hit;
          hit in
    match cached with
    | Some result -> required result
    | None ->
        let seconds = budget.remaining in
        if seconds <= 0. then begin
          budget.deferred <- true;
          invalid_arg "Column layout budget exhausted"
        end;
        let start = budget.now () in
        let result = Fun.protect
          ~finally:(fun () -> budget.remaining <- seconds -. (budget.now () -. start))
          (fun () -> project ~seconds request) in
        (* Only a shortened deadline can benefit from a fresh allowance.
           Remember full-budget failures as well as successful projections. *)
        if Option.is_none result && seconds < allowance && budget.remaining <= 0.
        then budget.deferred <- true
        else Hashtbl.replace budget.current key result;
        required result
  in
  let widths ~width ~ideal =
    let result = invoke "widths" ["width", Number width; "count", Number (float (Array.length ideal))] in
    Array.map (fun v -> required (Json.as_number v)) (required (Json.as_array result))
  in
  let layout ~width ~sizes =
    let size (s : C.size) = Json.Object ["width", Number s.width; "height", Number s.height] in
    let result = invoke "layout" ["width", Number width; "sizes", Array (Array.map size sizes)] in
    let frame obj = { C.x = number "x" obj; y = number "y" obj;
                      width = number "width" obj; height = number "height" obj } in
    let frames = required (Json.as_array (required (Json.get "frames" result))) in
    { C.height = number "height" result; frames = Array.map frame frames }
  in
  { C.widths; layout }
