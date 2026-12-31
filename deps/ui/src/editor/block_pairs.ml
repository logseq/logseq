open Block_commands

let pairs =
  [ "[", "]"; "{", "}"; "(", ")"; "`", "`"; "~", "~"; "*", "*"
  ; "_", "_"; "$", "$"; "^", "^"; "=", "="; "/", "/"; "+", "+" ]

let pair ?(collapse = false) opener closer ~state ~dispatch =
  let from, to_ = selected state in
  let to_ = if collapse then from else to_ in
  let inner = State.slice_doc state ~from ~to_ () in
  wrap ~user_event:"input.type" state dispatch ~from ~to_ ~select:true opener inner closer

let delete_pair ~state ~dispatch =
  let from, to_ = selected state in
  if from <> to_ || from = 0 || to_ = Cm.Text.length (State.doc state) then false
  else
    let text = State.slice_doc state ~from:(from - 1) ~to_:(to_ + 1) () in
    let paired (left, right) =
      U.get text 0 = Char.code left.[0] && U.get text 1 = Char.code right.[0] in
    if U.get text 0 <> Char.code '/' && (paired (":", ":") || List.exists paired pairs) then
      replace ~user_event:"delete.backward" state dispatch ~from:(from - 1) ~to_:(to_ + 1)
        ~anchor:(from - 1) ~head:(from - 1) U.empty
    else false

(* Master's dollar rule distinguishes the middle of an empty pair from
   the second character of an existing display-math closer. Backtick
   runs only open code if a matching closing run exists. *)
let closing_display_math_dollar source pos =
  let length = String.length source in
  let rec run_end mark i =
    if i < length && source.[i] = mark then run_end mark (i + 1) else i in
  let last_backticks = lazy (
    let positions = Hashtbl.create 4 in
    let rec collect i =
      match String.index_from_opt source i '`' with
      | None -> positions
      | Some start ->
          let stop = run_end '`' (start + 1) in
          Hashtbl.replace positions (stop - start) start;
          collect stop
    in
    collect 0) in
  let rec scan i code_width display_math =
    if i > pos || i >= length then false
    else
      match source.[i], code_width with
      | '`', Some width ->
          let stop = run_end '`' (i + 1) in
          scan stop (if stop - i = width then None else code_width) false
      | _, Some _ -> scan (i + 1) code_width false
      | '\\', None -> scan (i + 2) None display_math
      | '`', None ->
          let stop = run_end '`' (i + 1) in
          let width = stop - i in
          let opens_code = not display_math &&
            match Hashtbl.find_opt (Lazy.force last_backticks) width with
            | Some last -> i < last
            | None -> false in
          scan stop (if opens_code then Some width else None) display_math
      | '$', None ->
          let stop = run_end '$' (i + 1) in
          if pos < stop then display_math && pos = i + 1
          else
            let display_math = match stop - i with
              | 1 -> display_math
              | 2 -> not display_math
              | _ -> false in
            scan stop None display_math
      | _, None -> scan (i + 1) None display_math
  in
  scan 0 None false

type pending = [ `None | `Ref of int | `Leading_dollar | `Quote_space ]
type decision = Literal | Skip | Consume of pending | Wrap of State.command

let pair_commands =
  List.map (fun (left, right) ->
    let opener = U.of_utf8 left and closer = U.of_utf8 right in
    left, (pair ~collapse:false opener closer, pair ~collapse:true opener closer)) pairs

let classify ~source ~lo ~hi ~pending ~popup text =
  let nonblank () = lo <> hi && String.trim (String.sub source lo (hi - lo)) <> "" in
  let current = lo < String.length source && String.length text = 1 && source.[lo] = text.[0] in
  let prev = if lo = 0 then ' ' else source.[lo - 1] in
  let wrap () =
    let surround, before = List.assoc text pair_commands in
    Wrap (if hi <> lo && not (nonblank ()) then before else surround) in
  match pending, text with
  | `Ref n, "]" -> Consume (if n = 1 then `None else `Ref (n - 1))
  | _, "$" when not (nonblank ()) ->
      if current && (prev <> '$' || closing_display_math_dollar source lo) then Skip
      else wrap ()
  | _ when current && text <> "`" && List.exists (fun (_, closer) -> closer = text) pairs ->
      Skip
  | _ when popup -> Literal
  | _, ("*" | "^" | "_" | "=" | "+" | "/") when not (nonblank ()) -> Literal
  | _, "(" when not (nonblank ()) && not (List.mem prev [' '; '\n'; ']'; '(']) -> Literal
  | _, "`" when current && prev <> '`' -> Skip
  | _ when String.length text = 1 && List.mem_assoc text pair_commands -> wrap ()
  | _ -> Literal

let after_input ~source ~lo ~hi ~caret ~wrapped text =
  let stop = lo + String.length text in
  if wrapped && lo = 0 && hi = 0 && text = "$" then `Leading_dollar
  else if not wrapped && caret = stop + 2 && Str_util.starts_at source stop "]]" then `Ref 2
  else `None

let fullwidth_opener ~source ~lo ~hi text =
  if (text <> {js|【|js} && text <> {js|（|js}) || lo = hi || String.trim (String.sub source lo (hi - lo)) = "" then None
  else if text = {js|【|js} then Some "["
  else if text = {js|（|js} then Some "("
  else None

(* IMEs may insert both sides of a pair and leave the caret inside it.
   Prefer the longest matching sequence that straddles or ends at the caret. *)
let fullwidth_ref_patterns =
  [ {js|【【】】|js}; {js|【】【】|js}; {js|【【】|js}; {js|【】【|js}; {js|【【|js} ]

let fullwidth_ref ~source ~caret ~insert_end =
  let find pattern =
    let len = String.length pattern in
    let rec search start =
      if start < 0 || start + len < caret then None
      (* A previous opener can be on the left. Only closers or openers
         supplied by this edit may be consumed to the right of the caret. *)
      else if start + len <= insert_end && Str_util.starts_at source start pattern
      then Some (start, start + len)
      else search (start - String.length {js|【|js})
    in
    search (caret - String.length {js|【|js})
  in
  List.find_map find fullwidth_ref_patterns

type rules =
  { classify : source:string -> lo:int -> hi:int -> pending:pending -> popup:bool -> string -> decision
  ; after_input : source:string -> lo:int -> hi:int -> caret:int -> wrapped:bool -> string -> pending
  ; fullwidth_opener : source:string -> lo:int -> hi:int -> string -> string option
  ; fullwidth_ref : source:string -> caret:int -> insert_end:int -> (int * int) option }

let rules : (rules, rules option) Cm.Facet.t = provider ()
let get state = State.facet state rules

let extension =
  Cm.Extension.group
    (Cm.Facet.of_ rules {classify; after_input; fullwidth_opener; fullwidth_ref}
     :: register "delete-pair" delete_pair
     :: List.map (fun (left, (command, _)) -> register left command) pair_commands)
