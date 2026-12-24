module Ids = Set.Make (Int)

type block = { id : int; title : string; display : string; depth : int; linked : bool }
type target = Update of int | Root | After of int | Child of int
type mode = Browse | Find of string * int | Edit of target * string | Help

type t = {
  page : string;
  blocks : block array;
  folded : Ids.t;
  visible : block array;
  cursor : int;
  rows : int;
  cols : int;
  mode : mode;
  error : string option;
}

let initial page blocks (cols, rows) =
  { page; blocks; folded = Ids.empty; visible = blocks; cursor = 0;
    rows; cols; mode = Browse; error = None }

let selected m =
  if Array.length m.visible = 0 then None else Some m.visible.(m.cursor)

let jump m cursor =
  { m with cursor = max 0 (min cursor (Array.length m.visible - 1)) }

let project m folded =
  let hidden = ref max_int in
  let visible =
    Array.to_seq m.blocks
    |> Seq.filter (fun b ->
        if b.depth > !hidden then false
        else (
          hidden := if Ids.mem b.id folded then b.depth else max_int;
          true))
    |> Array.of_seq
  in
  { m with folded; visible }

let refresh m blocks focus =
  let m = project { m with blocks; mode = Browse; error = None } m.folded in
  match Array.find_index (fun b -> Some b.id = focus) m.visible with
  | Some cursor -> { m with cursor }
  | None -> jump m m.cursor

let has_child m i =
  i + 1 < Array.length m.visible && m.visible.(i+1).depth > m.visible.(i).depth

let left m b =
  if has_child m m.cursor then project m (Ids.add b.id m.folded)
  else
    let rec parent i =
      if i < 0 then m
      else if m.visible.(i).depth < b.depth then jump m i
      else parent (i-1)
    in
    parent (m.cursor-1)

let right m b =
  if Ids.mem b.id m.folded then project m (Ids.remove b.id m.folded)
  else if has_child m m.cursor then jump m (m.cursor+1)
  else m

let find m query origin start delta =
  let count = Array.length m.visible in
  let pattern = Str.regexp_string_case_fold query in
  let rec loop i remaining =
    if remaining = 0 then { m with error = Some "No matches. Esc back" }
    else
      let i = (i + count) mod count in
      match Str.search_forward pattern m.visible.(i).display 0 with
      | _ -> { m with cursor = i; error = None }
      | exception Not_found -> loop (i+delta) (remaining-1)
  in
  let result = if query = "" then { m with cursor = origin; error = None }
    else loop start count in
  { result with mode = Find (query, origin) }

let draft m =
  match m.mode with Edit (_, s) | Find (s, _) -> s | _ -> ""

type action = Input of string | Replace of t | Resize of int * int

let update m = function
  | Replace next -> next
  | Resize (cols, rows) -> { m with cols; rows }
  | Input s ->
      match m.mode with
      | Edit (target, _) -> { m with mode = Edit (target, s); error = None }
      | Find (_, origin) -> find m s origin origin 1
      | _ -> m
