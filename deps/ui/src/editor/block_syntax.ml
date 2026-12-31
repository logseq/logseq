open Block_commands

type prefix = [ `Quote | `Math | `Number ]

let prefix ~source ~lo ~hi ~leading_dollar inserted =
  let number = "1. " in
  let size = String.length number in
  let rec matches i =
    i = size || ((if i < lo then source.[i] else inserted.[i - lo]) = number.[i]
                 && matches (i + 1)) in
  match inserted with
  | ">" | "> " when lo = 0 && hi = 0 -> Some (0, "", `Quote)
  | " " when lo = 1 && hi = 1 && source.[0] = '>' -> Some (1, "", `Quote)
  | "$$" when lo = 0 && hi = 0 -> Some (0, "", `Math)
  | "$" when lo = 1 && hi = 1 && leading_dollar -> Some (2, "", `Math)
  | _ when lo < size && String.length inserted >= size - lo
           && not (String.starts_with ~prefix:number source)
           && matches 0 ->
      let consumed = size - lo in
      Some (hi, String.sub inserted consumed (String.length inserted - consumed), `Number)
  | _ -> None

type rules =
  { parse : string -> Edit_runs.run list
  ; prefix : source:string -> lo:int -> hi:int -> leading_dollar:bool ->
      string -> (int * string * prefix) option
  ; fence : string -> bool }

let rules : (rules, rules option) Cm.Facet.t = provider ()
let extension = Cm.Facet.of_ rules
    { parse = Edit_runs.runs; prefix; fence = (function "```" | "``````" -> true | _ -> false) }
let get state = State.facet state rules
let runs state source =
  match get state with
  | Some rules -> rules.parse source
  | None -> Edit_runs.literal_runs source

let in_code runs pos =
  List.exists (fun (run : Edit_runs.run) ->
    run.start_off <= pos && pos < run.end_off
    && List.mem "ed-code" (String.split_on_char ' ' run.cls)) runs

let tag_ref_trigger = "#[["

type page_ref_range = { start_off : int; end_off : int }

let page_reference_at ~source runs pos : page_ref_range option =
  let rec find = function
    | [] -> None
    | (r : Edit_runs.run) :: rest ->
        let start_off, end_off =
          Option.value r.page_ref_range ~default:(r.start_off, r.end_off)
        in
        if r.start_off > pos then None
        else if r.kind <> Edit_runs.Atomic || pos > end_off - 2 then find rest
        else if start_off + 2 <= pos && Str_util.contains r.cls "ed-page-ref" then
          Some { start_off; end_off }
        else if start_off + String.length tag_ref_trigger <= pos
                && Str_util.contains r.cls "ed-tag"
                && Str_util.starts_at source start_off tag_ref_trigger then
          Some { start_off = start_off + 1; end_off }
        else find rest
  in
  find runs
