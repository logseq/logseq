module C = Lui.Custom_layout

type budget = { now : unit -> float; mutable remaining : float }

(* Share the existing projection allowance across all layouts and measurement
   passes in a frame. Native measurement between calls does not spend JS time. *)
let allowance = 0.005
let create ~now = { now; remaining = allowance }
let begin_frame budget = budget.remaining <- allowance

let callbacks = Hashtbl.create 8

let install runtime callback =
  let token = Plugin_protocol.layout_token callback in
  Hashtbl.replace callbacks token (Quickjs_runtime.project_with_budget runtime callback);
  fun () -> Hashtbl.remove callbacks token

let required = function Some value -> value | None -> invalid_arg "Invalid column layout"
let number key obj = required (Json.as_number (required (Json.get key obj)))

let algorithm budget token =
  let invoke method_ fields =
    (* Look up on each call. Retained columns must never keep a runtime alive. *)
    let project = required (Hashtbl.find_opt callbacks token) in
    if budget.remaining <= 0. then invalid_arg "Column layout budget exhausted";
    let request = Json.Object ["method", String method_; "input", Object fields] in
    let start = budget.now () in
    Fun.protect
      ~finally:(fun () -> budget.remaining <- budget.remaining -. (budget.now () -. start))
      (fun () -> required (project ~seconds:budget.remaining request))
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
