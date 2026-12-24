(* Query builder — the .cp__query-builder clause editor for dsl queries.
   Clause model: a tree of operators (and/or/not) wrapping named filter
   clauses; serialized to dsl text and saved into the
   logseq.property/query value block's title.

   Declarative: clause/group buttons are Lui_elements.t nodes carrying
   id anchors; the pickers they open are imperative popup overlays on
   document.body (ephemeral, dismissed by scrim) anchored to the button
   element resolved by id. *)

module V = Views_state
module W = Wire
module Wr = Views_wire
module I = I18n
module P = Views_popup
module Db = Views_db

open Lui_elements

type t = Lui_elements.t

type barg = { a_dsl : string; a_disp : string }

type clause =
  | COp of string * clause list
  | CItem of string * barg list
  | CText of string
  | CInvalid of string

type editor =
  { key : string
  ; disabled : bool
  ; active : unit -> bool
  ; ref_title : string -> string option
  ; property_title : string -> string option
  ; choice : string -> string -> W.t option
  ; remember_ref : string -> string -> unit
  ; save : clause -> unit
  }

let filters =
  [ "tags"; "page reference"; "property"; "task"; "priority"; "page"
  ; "full text search"; "between"; "sample" ]

let operators = [ "and"; "or"; "not" ]

let is_op s = List.mem s operators

let refresh inst = (V.ops ()).V.o_refresh inst

(* ---------- dsl serialize ---------- *)

let rec to_dsl = function
  (* cljs ->dsl* unwraps [:page-ref x] to a bare [[x]] symbol *)
  | CText s -> Edn.to_string (W.String s)
  | CInvalid _ -> invalid_arg "Cannot save an invalid query"
  | CItem ("page-ref", [ a ]) ->
      (* cljs ->dsl* collapses [:page-ref v] to the bare [[v]] form *)
      a.a_dsl
  | CItem (f, args) ->
      let arg_str = List.map (fun a -> a.a_dsl) args |> String.concat " " in
      if args = [] then "(" ^ f ^ ")"
      else "(" ^ f ^ " " ^ arg_str ^ ")"
  | COp (op, xs) ->
      "(" ^ op ^ " " ^ String.concat " " (List.map to_dsl xs) ^ ")"

(* The worker simplifies the query for execution. Keep editable group
   boundaries in the saved source, omitting only the implicit AND wrapper. *)
let tree_to_dsl = function
  | COp ("and", []) -> ""
  | COp ("and", [ ((CItem _ | CText _) as clause) ]) -> to_dsl clause
  | tree -> to_dsl tree

(* ---------- dsl parse (edn -> clause tree) ---------- *)

let is_ref s =
  let n = String.length s in
  n >= 4 && String.sub s 0 2 = "[[" && String.sub s (n - 2) 2 = "]]"

let unwrap s =
  let n = String.length s in
  if n >= 2 && s.[0] = '"' && s.[n - 1] = '"' then String.sub s 1 (n - 2)
  else s

(* Like the worker pre-transform, quote page references outside strings
   before reading EDN. Validate delimiters because the config reader also
   accepts partial input and intentionally reads only the first form. *)
let read_source src =
  let n = String.length src in
  let buf = Buffer.create n in
  let fail message = raise (Edn.Parse_error message) in
  let rec string_end i =
    if i >= n then fail "Unterminated query string"
    else match src.[i] with
    | '\\' when i + 1 < n && List.mem src.[i + 1] [ 'n'; 't'; 'r'; '"'; '\\' ] ->
        string_end (i + 2)
    | '\\' -> fail "Unsupported query string escape"
    | '"' -> i + 1
    | _ -> string_end (i + 1)
  in
  let rec ref_end i =
    if i + 1 >= n then fail "Unterminated page reference"
    else if src.[i] = ']' && src.[i + 1] = ']' then i + 2
    else ref_end (i + 1)
  in
  let rec scan i stack =
    if i = n then (if stack <> [] then fail "Unterminated query clause")
    else match src.[i] with
    | '"' ->
        let stop = string_end (i + 1) in
        Buffer.add_substring buf src i (stop - i);
        scan stop stack
    | ';' ->
        let stop = match String.index_from_opt src i '\n' with Some j -> j | None -> n in
        Buffer.add_substring buf src i (stop - i);
        scan stop stack
    | '[' when i + 1 < n && src.[i + 1] = '[' ->
        let stop = ref_end (i + 2) in
        Buffer.add_string buf (Edn.to_string (W.String (String.sub src i (stop - i))));
        scan stop stack
    | '#' when i + 1 < n && src.[i + 1] <> '{'
        && (i = 0 || Edn.is_delim src.[i - 1])
        && not (i + 5 <= n && String.sub src i 5 = "#uuid")
        && not (i + 5 <= n && String.sub src i 5 = "#inst") ->
        let start = i + 1 in
        let stop =
          if start + 1 < n && src.[start] = '[' && src.[start + 1] = '[' then ref_end (start + 2)
          else
            let rec token j = if j < n && not (Edn.is_delim src.[j]) then token (j + 1) else j in
            token start
        in
        let value = String.sub src start (stop - start) in
        if value = "" then fail "Empty query tag";
        Buffer.add_string buf (Edn.to_string (W.String (if is_ref value then value else "[[" ^ value ^ "]]")));
        scan stop stack
    | '{' when i = 0 || src.[i - 1] <> '#' -> fail "Unsupported query map"
    | ('(' | '[' | '{') as c ->
        Buffer.add_char buf c;
        scan (i + 1) (c :: stack)
    | (')' | ']' | '}') as c ->
        let expected = match c with ')' -> '(' | ']' -> '[' | _ -> '{' in
        (match stack with
        | head :: tail when head = expected -> Buffer.add_char buf c; scan (i + 1) tail
        | _ -> fail "Mismatched query delimiter")
    | c -> Buffer.add_char buf c; scan (i + 1) stack
  in
  scan 0 [];
  let text = Buffer.contents buf in
  let form, stop = Edn.parse_value text 0 in
  if Edn.skip_ws text stop <> String.length text then fail "Unexpected form after query";
  form

let arg_of_wire (w : W.t) : barg =
  match w with
  | W.Array [ W.Array [ inner ] ] | W.List [ W.List [ inner ] ] ->
      (* [[x]] page-ref *)
      let name =
        match inner with
        | W.String s | W.Symbol s | W.Keyword s -> s
        | other -> Edn.to_string other
      in
      { a_dsl = "[[" ^ name ^ "]]"; a_disp = name }
  | W.Array _ | W.List _ ->
      let s = Edn.to_string w in
      { a_dsl = s; a_disp = s }
  | W.String s -> { a_dsl = (if is_ref s then s else Edn.to_string w); a_disp = s }
  | W.Symbol s | W.Keyword s -> { a_dsl = Edn.to_string w; a_disp = s }
  | other ->
      let s = Edn.to_string other in
      { a_dsl = s; a_disp = s }

let rec clause_of_wire (w : W.t) : clause option =
  match w with
  | W.List (W.Symbol f :: args) | W.Array (W.Symbol f :: args) ->
      if is_op f then
        let children = List.map clause_of_wire args in
        if List.exists Option.is_none children then None
        else Some (COp (f, List.filter_map Fun.id children))
      else
        let values = match f, args with
          | ("task" | "priority"), [W.Array xs | W.List xs | W.Set xs] -> xs
          | _ -> args in
        Some (CItem (f, List.map arg_of_wire values))
  | W.String s when is_ref s -> Some (CItem ("page-ref", [ arg_of_wire w ]))
  | W.String s -> Some (CText s)
  | W.Array [ W.Array _ ] | W.List [ W.List _ ] ->
      Some (CItem ("page-ref", [ arg_of_wire w ]))
  | _ -> None

let tree_of_src (src : string) : clause =
  match Views_query.parse_src_result src with
  | Ok Views_query.QBlank -> COp ("and", [])
  | Error _ | Ok (Views_query.QDatalog _) -> CInvalid src
  | Ok (Views_query.QDsl source) -> try
    match clause_of_wire (read_source source) with
    | Some (COp _ as op) -> op
    | Some c -> COp ("and", [ c ])
    | None -> CInvalid src
  with Edn.Parse_error _ -> CInvalid src

(* ---------- tree surgery (cljs loc semantics: index includes the
   operator at position 0 of each group) ---------- *)

(* loc segments index the cljs query vector — 0 is the operator slot of
   each group, clauses start at 1. A leading 0 selects the group node
   itself, so descend through it. *)
let rec append_at t loc x =
  match loc, t with
  | [ 0 ], COp (op, cs) -> COp (op, cs @ [ x ])
  | 0 :: rest, _ -> append_at t rest x
  | i :: rest, COp (op, cs) when i >= 1 ->
      COp
        ( op
        , List.mapi
            (fun j c -> if j = i - 1 then append_at c rest x else c)
            cs )
  | _, _ -> t

let rec remove_at t loc =
  match loc, t with
  | [], _ | [ 0 ], _ -> COp ("and", [])
  | 0 :: rest, _ -> remove_at t rest
  | [ i ], COp (op, cs) ->
      COp (op, List.filteri (fun j _ -> j + 1 <> i) cs)
  | i :: rest, COp (op, cs) when i >= 1 ->
      COp
        ( op
        , List.mapi
            (fun j c -> if j = i - 1 then remove_at c rest else c)
            cs )
  | _, _ -> t

let rec replace_at t loc x =
  match loc, t with
  | [], _ | [ 0 ], _ -> x
  | 0 :: rest, _ -> replace_at t rest x
  | i :: rest, COp (op, cs) when i >= 1 ->
      COp
        ( op
        , List.mapi
            (fun j c -> if j = i - 1 then replace_at c rest x else c)
            cs )
  | _, _ -> t

let rec get_at t loc =
  match loc, t with
  | [], _ -> Some t
  | 0 :: rest, c -> get_at c rest
  | i :: rest, COp (_, cs) when i >= 1 ->
      if i - 1 < List.length cs then get_at (List.nth cs (i - 1)) rest
      else None
  | _, _ -> None

let wrap_op t loc op =
  match get_at t loc with
  | Some c -> replace_at t loc (COp (op, [ c ]))
  | None -> t

let unwrap_at t loc =
  match get_at t loc with
  | Some (COp (_, children)) ->
      let path = match List.rev loc with 0 :: rest -> List.rev rest | _ -> loc in
      let rec splice t = function
        | [] | [ 0 ] -> COp ("and", children)
        | 0 :: rest -> splice t rest
        | [ i ] -> (match t with
            | COp (op, clauses) -> COp (op, List.concat
                (List.mapi (fun j c -> if j = i - 1 then children else [ c ]) clauses))
            | _ -> t)
        | i :: rest -> (match t with
            | COp (op, clauses) -> COp (op, List.mapi
                (fun j c -> if j = i - 1 then splice c rest else c) clauses)
            | _ -> t)
      in
      splice t path
  | _ -> t

(* ---------- display ---------- *)

let strip_ref s =
  let n = String.length s in
  if n >= 4 && String.sub s 0 2 = "[[" && String.sub s (n - 2) 2 = "]]"
  then String.sub s 2 (n - 4)
  else s

(* stored sources keep [[uuid]] id-refs; display the page title like
   cljs' (page-title (second clause)) via the refs table refresh_block
   collects from the query value block *)
let disp_arg inst a =
  let d = strip_ref a.a_disp in
  Option.value (inst.ref_title d) ~default:d

let closed_filters =
  [ "task", "logseq.property/status"; "priority", "logseq.property/priority" ]

(* Properties whose titles or values the builder shows. *)
let rec property_idents = function
  | CItem (("property" | "private-property"), key :: _) -> [ key.a_disp ]
  | CItem (name, _) -> Option.to_list (List.assoc_opt name closed_filters)
  | COp (_, children) -> List.concat_map property_idents children
  | CText _ | CInvalid _ -> []

let same_choice a b = a = b || Fuzzy.lowercase a = Fuzzy.lowercase b

let choice properties ident title =
  let matches = if List.exists (fun (_, id) -> id = ident) closed_filters
    then same_choice title else String.equal title in
  Option.bind (Hashtbl.find_opt properties ident) (fun property ->
    Option.bind (W.get property "property/closed-values") (fun values ->
      List.find_opt (fun cv -> Option.fold ~none:false ~some:matches
        (W.map_get_string cv "block/title")) (W.elems values)))

let choice_label inst ident value =
  match inst.choice ident value with
  | Some cv -> Properties_data.ref_title cv
  | None -> value

let icon_color = function
  | `app id -> (match id with
      | "circle-check" -> Some "var(--rx-green-11)"
      | "flag" | "priority-lvl-high" -> Some "var(--rx-orange-11)"
      | "priority-lvl-urgent" -> Some "var(--rx-red-11)"
      | "priority-lvl-medium" -> Some "var(--rx-yellow-11)"
      | "priority-lvl-low" | "link" -> Some "var(--rx-blue-11)"
      | "tag" | "hash" -> Some "var(--rx-violet-11)"
      | "adjustments-horizontal" | "number" | "checkbox" -> Some "var(--rx-teal-11)"
      | "file" | "page" -> Some "var(--rx-indigo-11)"
      | "search" -> Some "var(--rx-cyan-11)"
      | "calendar" -> Some "var(--rx-crimson-11)"
      | "dice" -> Some "var(--rx-plum-11)"
      | _ -> Option.map snd (Icons.status_colors id))
  | _ -> None

(* Journal ranges include both endpoints. Keep presets relative in the source. *)
let journal_ranges =
  [ "today", "query.builder/today"; "-6d", "query.builder/last-seven-days"
  ; "-29d", "query.builder/last-thirty-days" ]

let relative_day ?(now = Dates.date_now ()) s =
  let shift_months delta =
    let current = Dates.fields now in
    let target = Dates.fields (Dates.make ~year:current.year ~month:(current.month + delta) ~day:1 ()) in
    let last_day = Dates.days_in_month ~y:target.year ~m:target.month in
    Dates.make ~year:target.year ~month:target.month ~day:(min current.day last_day) () in
  match s with
  | "today" -> Some now
  | "yesterday" -> Some (Dates.shift_day now (-1))
  | "tomorrow" -> Some (Dates.shift_day now 1)
  | _ ->
      let n = String.length s in
      if n < 2 then None else
      Option.bind (int_of_string_opt (String.sub s 0 (n - 1))) (fun count ->
        match s.[n - 1] with
        | 'd' -> Some (Dates.shift_day now count)
        | 'w' -> Some (Dates.shift_day now (7 * count))
        | 'm' -> Some (shift_months count)
        | 'y' -> Some (shift_months (12 * count))
        | _ -> None)

let journal_date inst arg =
  if is_ref arg.a_dsl then
    Option.map (fun (day, month, year) -> Dates.make ~year ~month ~day ())
      (Dates.journal_title_parts (disp_arg inst arg))
  else relative_day arg.a_disp

let date_label inst arg =
  match relative_day arg.a_disp with
    | Some day -> Dates.journal_title_of day
    | None -> disp_arg inst arg

let clause_label inst (c : clause) : string =
  match c with
  | CText s -> I.builder_search s
  | CInvalid message -> message
  | CItem ("between", [a; b]) -> (
      match List.assoc_opt a.a_disp journal_ranges with
      | Some key when b.a_disp = "today" -> I.t key
      | _ -> I.builder_between_journal (date_label inst a) (date_label inst b))
  | CItem (f, args) -> (
      match f, List.map (disp_arg inst) args with
      | "task", vs ->
          I.t "class.built-in/task" ^ ": " ^ String.concat " | " (List.map (choice_label inst "logseq.property/status") vs)
      | "priority", vs -> I.t "property.built-in/priority" ^ ": " ^
          String.concat " | " (List.map (choice_label inst "logseq.property/priority") vs)
      | ("property" | "private-property"), k :: vs -> (
          let title =
            match inst.property_title k with
            | Some title -> title
            | None -> (
                match String.rindex_opt k '/' with
                | Some i when i + 1 < String.length k ->
                    String.capitalize_ascii (String.sub k (i + 1) (String.length k - i - 1))
                | _ -> k)
          in
          match vs with
          | [] -> title ^ ": " ^ (I.t "query.builder/any-value")
          | vs -> title ^ ": " ^ String.concat " " (List.map (choice_label inst k) vs))
      | "page-ref", [ t ] -> "[[" ^ t ^ "]]"
      | "page", [v] -> I.t "query.builder/filter-page-label" ^ ": " ^ v
      | "tags", (_ :: _ as vs) -> String.concat " " (List.map (fun v -> "#" ^ v) vs)
      | "sample", [ n ] -> I.t "query.builder/filter-sample-label" ^ ": " ^ n
      | _ -> to_dsl c)
  | COp (op, _) -> String.uppercase_ascii op

(* ---------- pickers ---------- *)

let commit inst ~tree next =
  if inst.active () then begin
    tree := next;
    inst.save next
  end

let choose inst ~tree ~loc clause =
  let update = match get_at !tree loc with
    | Some (COp _) -> append_at
    | Some _ -> replace_at
    | None -> invalid_arg "Missing query filter"
  in
  commit inst ~tree (update !tree loc clause)

let popup_items load context =
  let items = Signal.state context.Lui_ui.ui_scheduler [] in
  load (fun values ->
    if Ui_effect.alive context.Lui_ui.ui_scope then begin
      Signal.set items values;
      Runtime.flush ()
    end);
  Signal.value items

let property_value cv =
  match W.get cv "logseq.property/value", W.get cv "block/title" with
  | Some ((W.Int _ | W.Int64 _ | W.Float _) as number), _ -> Some number
  | _, Some (W.String _ as title) -> Some title
  | (None | Some W.Nil), _ -> None
  | Some ((W.String _ | W.Bool _) as value), _ -> Some value
  | Some value, _ -> Some (W.String (Edn.to_string value))

let value_picker inst ~tree ~loc ~anchor ~head ~title ident =
  let selected_values = match get_at !tree loc with
    | Some (CItem (("property" | "private-property"), key :: args)) when key.a_disp = ident ->
        (match args with [] -> [""] | [v] -> [v.a_dsl] | _ -> [])
    | _ -> [] in
  let items = popup_items (fun show ->
    let present options =
      show ({ P.si_label = I.t "query.builder/any-value"; si_value = ""; si_extra = None }
        :: options) in
    let item record value =
      let arg = arg_of_wire value in
      let label = match value, W.get record "block/title" with
        | W.String _, Some _ -> Properties_data.ref_title record
        | _ -> disp_arg inst arg in
      { P.si_label = label; si_value = arg.a_dsl; si_extra = Some record } in
    Db.get_closed_values ident (function
      | [] -> Db.get_property_values ident (fun values ->
          present (List.filter_map (fun v -> match W.get v "label" with
            | None | Some W.Nil -> None
            | Some label -> Some (item v label)) (W.elems values)))
      | choices ->
          present (List.filter_map (fun cv -> Option.map (item cv) (property_value cv)) choices))) in
  let item_icon item = match item.P.si_extra with
    | None -> Some (Icons.name_ref "asterisk")
    | Some record -> (
        match W.get record "label" with
        | Some (W.Bool true) -> Some (Icons.name_ref "checkbox")
        | Some (W.Bool false) -> Some (Icons.name_ref "square")
        | _ -> Option.map Icons.name_ref (Properties_value.closed_value_icon_id record)) in
  ignore (P.show_select ~anchor ~items ~wrap_cls:"query-builder-picker"
    ~placeholder:(I.t1 "query.builder/find-property-value" title)
    ~icon_color ~item_icon ~prefer_exact_match:true ~selected_values ~show_check:true
    ~on_chosen:(fun it _ _ ->
      let args = match it.P.si_extra with
        | None -> []
        | Some record ->
            let value = match W.get record "label" with
              | Some label -> label
              | None -> Option.get (property_value record) in
            [arg_of_wire value] in
      choose inst ~tree ~loc (CItem (head, arg_of_wire (W.Keyword ident) :: args)))
    ())

let rec property_picker inst ~tree ~loc ~anchor ~include_builtin =
  let items = popup_items (fun show ->
    Db.get_all_properties ~remove_non_queryable:true (fun props ->
      show (List.filter_map (fun prop ->
        match Option.bind (W.get prop "db/ident") Wr.ident_of_value with
        | Some ident when include_builtin || not (String.starts_with ~prefix:"logseq." ident) ->
            Some { P.si_label = Properties_data.ref_title prop; si_value = ident; si_extra = Some prop }
        | _ -> None) props))) in
  let extra () =
    let label = I.t "query.builder/show-built-in-properties" in
    Some (row ~cross:`center ~padding:4
      [Ui_components.checkbox ~label ~text:label ~checked:include_builtin
         ~on_toggle:(fun checked ->
           property_picker inst ~tree ~loc ~anchor ~include_builtin:checked) []]) in
  let item_icon it =
    let typ = Option.bind it.P.si_extra (fun prop -> Properties_data.getk prop "logseq.property/type") in
    let icon = Option.bind typ (Properties_data.property_type_icon it.si_value) in
    Some (Icons.name_ref (Option.value icon ~default:"adjustments-horizontal")) in
  ignore (P.show_select ~anchor ~placeholder:(I.t "query.builder/find-property") ~items
    ~extra ~wrap_cls:"query-builder-picker" ~prefer_exact_match:true ~icon_color ~item_icon
    ~on_chosen:(fun it _ _ ->
      value_picker inst ~tree ~loc ~anchor ~title:it.P.si_label
        ~head:(if include_builtin then "private-property" else "property") it.si_value)
    ())

let choice_item cv =
  Option.map (fun title ->
      { P.si_label = Properties_data.ref_title cv; si_value = title; si_extra = Some cv })
    (W.map_get_string cv "block/title")

let choice_icon item =
  Option.bind item.P.si_extra Properties_value.closed_value_icon_id
  |> Option.map Icons.name_ref

let closed_clause name values =
  let arg v = { a_dsl = Edn.to_string (W.String v); a_disp = v } in
  CItem (name, List.map arg values)

let closed_value_multi inst ~tree ~loc ~anchor ~selected_values ident name =
  let items = popup_items (fun show ->
    Db.get_closed_values ident (fun cvs ->
      let choices = List.filter_map choice_item cvs |> List.map (fun (it : P.select_item) ->
        match List.find_opt (same_choice it.si_value) selected_values with
        | Some stored -> { it with si_value = stored }
        | None -> it) in
      let missing = List.filter_map (fun value ->
        if List.exists (fun it -> it.P.si_value = value) choices then None
        else Some { P.si_label = value; si_value = value; si_extra = None }) selected_values in
      show (choices @ missing))) in
  ignore
    (P.show_select ~anchor ~placeholder:(I.t (if name = "task" then "query.builder/find-status"
       else "query.builder/find-priority")) ~multiple:true ~prefer_exact_match:true ~surface:`popover ~fit_results:true
       ~icon_color ~item_icon:choice_icon
       ~wrap_cls:"query-builder-picker" ~selected_values ~items
       ~on_apply:(fun vs ->
         if vs <> [] then choose inst ~tree ~loc (closed_clause name vs))
       ~on_chosen:(fun _ _ _ -> ())
       ())

let reference_picker inst ~tree ~loc ~anchor kind =
  let placeholder, icon, load = match kind with
    | "tags" ->
        "query.builder/find-tag", "hash", (fun show ->
          Db.get_all_classes (fun classes ->
            show (List.filter_map (fun c ->
              match W.map_get_string c "block/title", W.map_get_uuid c "block/uuid" with
              | Some t, Some u -> Some { P.si_label = t; si_value = t; si_extra = Some (W.String u) }
              | _ -> None) classes)))
    | "page" | "page-ref" ->
        let label, glyph = if kind = "page" then "query.builder/find-page", "file"
          else "query.builder/find-reference", "link" in
        label, glyph, (fun show ->
          Db.get_all_page_titles (fun titles ->
            show (List.map (fun t ->
              { P.si_label = t; si_value = t; si_extra = None }) titles)))
    | _ -> invalid_arg "Unknown reference filter" in
  let selected_values = match get_at !tree loc with
    | Some (CItem (current, [arg])) when current = kind ->
        [disp_arg inst arg]
    | _ -> [] in
  let items = popup_items (fun show -> load (fun choices ->
    match selected_values with
    | [] -> show choices
    | _ ->
        let selected, rest = List.partition (fun it -> List.mem it.P.si_value selected_values) choices in
        show (selected @ rest))) in
  ignore
    (P.show_select ~anchor ~placeholder:(I.t placeholder) ~items ~show_check:true
       ~selected_values ~icon_color ~item_icon:(fun _ -> Some (Icons.name_ref icon))
       ~wrap_cls:"query-builder-picker" ~limit:100
       ~on_chosen:(fun it _ _ ->
         if inst.active () then begin
           let target = match it.P.si_extra with
             | Some (W.String uuid) -> inst.remember_ref uuid it.si_label; uuid
             | _ -> it.si_value in
           let arg = {a_dsl = "[[" ^ target ^ "]]"; a_disp = it.si_label} in
           choose inst ~tree ~loc (CItem (kind, [arg]))
         end)
       ())

let between_picker inst ~tree ~loc ~anchor =
  if inst.active () then
    ignore (P.show_custom ~anchor ~cls:"query-builder-picker"
      (Lui_elements.scoped (fun context ->
        let first, last = match get_at !tree loc with
          | Some (CItem ("between", [a; b])) -> Some a, Some b
          | _ -> None, None in
        let start = Signal.state context.Lui_ui.ui_scheduler first
        and finish = Signal.state context.Lui_ui.ui_scheduler last in
        let picking = Signal.state context.Lui_ui.ui_scheduler None in
        let close_calendar () = Signal.set picking None; Runtime.flush () in
        let save a b =
          if inst.active () then begin
            P.close_all ();
            choose inst ~tree ~loc (CItem ("between", [a; b]))
          end in
        let preset (offset, key) =
          Ui_components.button ~variant:`secondary ~size:`sm ~text:(I.t key)
            ~foreground:(reactive (fun a b -> match a,b with
              | Some a, Some b when a.a_disp = offset && b.a_disp = "today" -> "var(--lx-accent-11)"
              | _ -> "var(--ls-primary-text-color)") (Signal.value start) (Signal.value finish))
            ~on_press:(fun () ->
              save (arg_of_wire (W.Keyword offset)) (arg_of_wire (W.Keyword "today"))) [] in
        let field first label value =
          let key = if first then "start" else "end" in
          let id = inst.key ^ "-between-" ^ key in
          Ui_components.button ~variant:`secondary ~size:`sm ~padding_horizontal:6
            ~accessibility_identifier:id
            ~text:(reactive (function
              | Some arg -> date_label inst arg
              | None -> label) (Signal.value value))
            ~on_press:(fun _ ->
              if inst.active () then
                begin Signal.set picking (Some first); Runtime.flush () end) []
        in
        (column ~width:292 ~padding:10 ~gap:8 ~cross:`stretch
          [row ~cross:`center ~main:`space_between ~gap:2 ~flex_wrap:`wrap (List.map preset journal_ranges);
           row ~cross:`center ~main:`center ~gap:6 ~flex_wrap:`wrap
            [field true (I.t "query.builder/between-start-label") start;
             icon ~name:(Icons.name_ref "arrow-right") ~point_size:14 [];
             field false (I.t "query.builder/between-end-label") finish];
           Ui_components.button ~variant:`primary ~size:`sm ~text:(I.t "ui/submit")
             ~disabled:(reactive (fun a b -> Option.is_none a || Option.is_none b)
               (Signal.value start) (Signal.value finish))
             ~on_press:(fun _ ->
               match Signal.get_state start, Signal.get_state finish with
               | Some a, Some b -> save a b
               | _ -> ()) [];
           reactive (function
             | None -> spacer ~height:0 []
             | Some first ->
                 let value = if first then start else finish in
                 let id = inst.key ^ "-between-" ^ (if first then "start" else "end") in
                 P.anchored_popover ~key:(id ^ "-calendar") ~id:(id ^ "-calendar")
                   ~anchor:(P.Target id) ~align_end:false ~cls:"query-builder-picker" ~card:true
                   ~on_dismiss:(fun _ -> close_calendar ())
                   [Ui_components.calendar
                     ?initial:(Option.bind (Signal.get_state value) (journal_date inst))
                     ~week_starts_on:(Sdk_config.calendar_week_starts_on ())
                     ~month_label:I.calendar_month_label ~day_label:I.calendar_day_label
                     ~translate:I.t
                     ~on_pick:(fun ms ->
                       if inst.active () then begin
                         let title = Dates.journal_title_of ms in
                         Signal.set value (Some {a_dsl = "[[" ^ title ^ "]]"; a_disp = title})
                       end;
                       close_calendar ()) ()]) (Signal.value picking)]))))

(* Only the displayed spans backed by UUIDs should round-trip as references.
   A full-text filter can also contain literal text with the same spelling. *)
let full_text_display inst raw =
  let out = Buffer.create (String.length raw) in
  let rec loop start refs =
    let next = Option.bind (Str_util.index_from raw start "[[") (fun i ->
        Option.map (fun (_, key, stop) -> i, key, stop) (Block_parse.scan_tok raw i)) in
    match next with
    | None ->
        Buffer.add_substring out raw start (String.length raw - start);
        Buffer.contents out, refs
    | Some (i, key, stop) ->
        Buffer.add_substring out raw start (i - start);
        match inst.ref_title key with
        | None ->
            Buffer.add_substring out raw i (stop - i);
            loop stop refs
        | Some title ->
            let pos = Buffer.length out in
            Buffer.add_string out ("[[" ^ title ^ "]]");
            loop stop ((pos, Buffer.length out, key) :: refs)
  in
  loop 0 []

let edit_input initial text (previous, refs) =
  if text = fst initial then initial
  else if refs = [] then text, [] else
  let old_len = String.length previous and new_len = String.length text in
  let shift = new_len - old_len in
  let rec prefix i =
    if i < min old_len new_len && previous.[i] = text.[i] then prefix (i + 1) else i in
  let left = prefix 0 in
  let rec suffix i =
    if i > left && i + shift > left && previous.[i - 1] = text.[i + shift - 1]
    then suffix (i - 1) else i in
  let right = suffix old_len in
  let keep (start, stop, key) =
    if stop <= left then Some (start, stop, key)
    else if start >= right then Some (start + shift, stop + shift, key)
    else None in
  text, List.filter_map keep refs

let stored_input (text, refs) =
  List.fold_left (fun s (start, stop, key) ->
      String.sub s 0 start ^ "[[" ^ key ^ "]]" ^ String.sub s stop (String.length s - stop))
    text refs

let input_picker inst ~tree ~loc ~anchor ~id ~placeholder ~initial ~presets ~parse =
  ignore (P.show_custom ~anchor ~cls:"query-builder-picker"
    (Lui_elements.scoped (fun context ->
      let value = Signal.state context.Lui_ui.ui_scheduler initial in
      let save raw = match parse (String.trim raw) with
        | Some clause when inst.active () ->
            P.close_all ();
            choose inst ~tree ~loc clause
        | _ -> () in
      let submit () = save (stored_input (Runtime.signal_get value)) in
      let preset n =
        Ui_components.button ~variant:`secondary ~size:`sm ~text:n
          ~on_press:(fun () -> save n) [] in
      let invalid (input, _) = Option.is_none (parse (String.trim input)) in
      column ~width:284 ~cross:`stretch ~padding:10 ~gap:8
        ((if presets = [] then [] else
            [row ~gap:4 ~main:`space_between (List.map preset presets)])
         @ [row ~cross:`center ~gap:6
              [ Ui_components.with_props
                  [ Ui_components.Prop.font_size "0.875rem"
                  ; Ui_components.Prop.line_height "1.25rem" ]
                  (Ui_components.input ~style_class:"form-input" ~grow:1. ~min_width:0
                    ~height:32 ~padding_horizontal:8 ~accessibility_identifier:id
                    ~placeholder ~label:placeholder ~autofocus:true
                    ~text:(reactive fst (Signal.value value))
                    ~on_input:(fun text -> Signal.update value (edit_input initial text)) ~on_submit:submit [])
              ; Ui_components.button ~variant:`primary ~size:`sm ~height:32 ~text:(I.t "ui/apply")
                  ~disabled:(reactive invalid (Signal.value value))
                  ~on_press:submit [] ] ]
         @ (if presets = [] then [] else
              [if_ ~test:(reactive (fun v -> fst v <> "" && invalid v) (Signal.value value))
                 (text ~foreground:"var(--rx-red-11)" ~font_size:"0.8125rem" ~value:placeholder [])])))))

let full_text_picker inst ~tree ~loc ~anchor =
  let raw = match get_at !tree loc with Some (CText s) -> s | _ -> "" in
  input_picker inst ~tree ~loc ~anchor ~id:"query-builder-search" ~initial:(full_text_display inst raw)
    ~placeholder:(I.t "query.builder/find-text") ~presets:[]
    ~parse:(function "" -> None | s -> Some (CText s))

let sample_picker inst ~tree ~loc ~anchor =
  let initial = match get_at !tree loc with
    | Some (CItem ("sample", [n])) -> n.a_disp
    | _ -> "" in
  input_picker inst ~tree ~loc ~anchor ~id:"query-builder-sample" ~initial:(initial, [])
    ~placeholder:(I.t "query.builder/sample-count") ~presets:["5"; "10"; "20"; "50"; "100"]
    ~parse:(fun s ->
      if String.for_all (function '0'..'9' -> true | _ -> false) s then
        match int_of_string_opt s with
        | Some n when n >= 1 && n <= 100 -> Some (CItem ("sample", [arg_of_wire (W.Int n)]))
        | _ -> None
      else None)

(* cljs filter-label — en.edn keys *)
let item_label = function
  | "tags" -> I.t "property.built-in/tags"
  | "page reference" -> I.t "query.builder/filter-page-reference-label"
  | "property" -> I.t "class.built-in/property"
  | "task" -> I.t "class.built-in/task"
  | "priority" -> I.t "property.built-in/priority"
  | "page" -> I.t "query.builder/filter-page-label"
  | "full text search" -> I.t "query.builder/filter-full-text-search-label"
  | "between" -> I.t "query.builder/filter-between-label"
  | "sample" -> I.t "query.builder/filter-sample-label"
  | "and" -> I.t "query.builder/operator-and-label"
  | "or" -> I.t "query.builder/operator-or-label"
  | "not" -> I.t "query.builder/operator-not-label"
  | other -> other

let operator_label op = String.uppercase_ascii (item_label op)

let operator_description = function
  | "and" -> I.t "query.builder/match-all"
  | "or" -> I.t "query.builder/match-any"
  | "not" -> I.t "query.builder/exclude-group"
  | _ -> invalid_arg "Unknown query operator"

let filter_icon = function
  | "task" -> "circle-check"
  | "priority" -> "flag"
  | "tags" -> "hash"
  | "property" -> "adjustments-horizontal"
  | "page" -> "file"
  | "page reference" -> "link"
  | "full text search" -> "search"
  | "between" -> "calendar"
  | "sample" -> "dice"
  | "and" | "or" | "not" -> "brackets"
  | _ -> invalid_arg "Unknown query filter"

let open_filter inst ~tree ~loc ~anchor = function
  | "property" -> property_picker inst ~tree ~loc ~anchor ~include_builtin:false
  | ("task" | "priority") as f ->
      closed_value_multi inst ~tree ~loc ~anchor ~selected_values:[] (List.assoc f closed_filters) f
  | ("page" | "tags") as f -> reference_picker inst ~tree ~loc ~anchor f
  | "page reference" -> reference_picker inst ~tree ~loc ~anchor "page-ref"
  | "full text search" -> full_text_picker inst ~tree ~loc ~anchor
  | "between" -> between_picker inst ~tree ~loc ~anchor
  | "sample" -> sample_picker inst ~tree ~loc ~anchor
  | op when is_op op -> choose inst ~tree ~loc (COp (op, []))
  | _ -> invalid_arg "Unknown query filter"

let picker inst ~tree ~loc ~anchor =
  let items context =
    let categories = List.map (fun f ->
        { P.si_label = (if is_op f then operator_description f else item_label f);
          si_value = f; si_extra = None }) (filters @ operators) in
    let choices = Signal.state context.Lui_ui.ui_scheduler categories in
    List.iter (fun (f, ident) ->
      Db.get_closed_values ident (fun values ->
        if Ui_effect.alive context.Lui_ui.ui_scope then begin
          let shortcuts = List.filter_map choice_item values |> List.map (fun (item : P.select_item) ->
            { item with si_value = f }) in
          Signal.update choices (fun current -> current @ shortcuts);
          Runtime.flush ()
        end)) closed_filters;
    Signal.value choices
  in
  ignore
    (P.show_select ~anchor ~placeholder:(I.t "query.builder/add-filter-or-operator-placeholder")
       ~items ~wrap_cls:"query-builder-picker" ~width:260 ~fit_results:true
       ~icon_color ~item_icon:(fun it -> match choice_icon it with
         | Some _ as icon -> icon
         | None -> Some (`app (filter_icon it.P.si_value)))
       ~search_only:(fun it -> Option.is_some it.P.si_extra)
       ~prefer_exact_match:true
       ~on_chosen:(fun it _ _ ->
         match it.P.si_extra with
         | Some cv ->
             let value = Option.get (W.map_get_string cv "block/title") in
             choose inst ~tree ~loc (closed_clause it.si_value [value])
         | None -> open_filter inst ~tree ~loc ~anchor it.si_value)
       ())

let wrap_menu inst ~tree ~loc =
  P.MSub (I.t "query.builder/wrap-filter-with-label",
    List.map (fun op -> P.MItem (operator_description op, fun () ->
      commit inst ~tree (wrap_op !tree loc op))) operators)

let group_menu inst ~tree ~loc ~anchor kind =
  let switch op =
    P.MCheck (operator_description op, kind = op, fun _ ->
      P.close_all ();
      if kind <> op then
        match get_at !tree loc with
        | Some (COp (_, children)) ->
            commit inst ~tree (replace_at !tree loc (COp (op, children)))
        | _ -> invalid_arg "Missing query group") in
  let path = List.rev (List.tl (List.rev loc)) in
  P.show_menu ~anchor
    (List.map switch operators @
      [ P.MSep; wrap_menu inst ~tree ~loc
      ; P.MItem (I.t "query.builder/unwrap-operator", fun () -> commit inst ~tree (unwrap_at !tree loc))
      ; P.MSep
      ; P.MItem (I.t "ui/delete", fun () -> commit inst ~tree (remove_at !tree path)) ])

let edit_filter inst ~tree ~loc ~anchor c =
  let open_kind = open_filter inst ~tree ~loc ~anchor in
  match c with
  | CText _ -> open_kind "full text search"
  | CItem ("page-ref", [_]) -> open_kind "page reference"
  | CItem (("tags" | "page" | "sample") as f, [_]) -> open_kind f
  | CItem ("between", [a; _]) when is_ref a.a_dsl || Option.is_some (relative_day a.a_disp) ->
      open_kind "between"
  | CItem (("task" | "priority") as f, args) ->
      let selected_values = List.fold_right (fun arg acc ->
        if List.exists (same_choice arg.a_disp) acc then acc else arg.a_disp :: acc) args [] in
      closed_value_multi inst ~tree ~loc ~anchor ~selected_values (List.assoc f closed_filters) f
  | CItem (("property" | "private-property") as head, key :: _) -> (
      match inst.property_title key.a_disp with
      | Some title -> value_picker inst ~tree ~loc ~anchor ~head ~title key.a_disp
      | None -> open_kind "property")
  | _ -> picker inst ~tree ~loc ~anchor

let loc_key loc = String.concat "-" (List.map string_of_int loc)
let control_id inst loc prefix = prefix ^ "-" ^ inst.key ^ "-" ^ loc_key loc

let anchored id show () = Option.iter show (Ui_services.dom_by_id id)

let query_button =
  Ui_components.with_props
    [ Ui_components.Prop.focus_shadow "inset 0 0 0 2px hsl(var(--ring))" ]

let add_filter_btn inst ~tree ~loc =
  let id = control_id inst loc "qba" in
  let label = I.t "query.builder/filter" in
  query_button @@
  Ui_components.button ~variant:`ghost ~key:id ~size:`sm
    ~height:28 ~padding_horizontal:6 ~corner_radius:6
    ~foreground:"var(--ls-secondary-text-color)" ~style_class:"query-add-filter"
    ~accessibility_identifier:id ~disabled:inst.disabled
    ~icon:(`app "plus") ~text:label ~label
    ~on_press:(anchored id (fun anchor -> picker inst ~tree ~loc ~anchor)) []

let quick_filter inst ~tree ~loc f =
  let id = control_id inst loc ("qb-" ^ filter_icon f) in
  let label = item_label f in
  query_button @@
  Ui_components.button ~key:id ~size:`sm ~variant:`outline
    ~height:28 ~corner_radius:7 ~padding_horizontal:8 ~gap:5
    ~text:"" ~label
    ~accessibility_identifier:id ~disabled:inst.disabled
    ~on_press:(anchored id (fun anchor -> open_filter inst ~tree ~loc ~anchor f))
    [ icon ~name:(`app (filter_icon f)) ~point_size:15
        ?foreground:(icon_color (`app (filter_icon f))) []
    ; text ~value:label [] ]

let filter_el inst ~tree ~loc c =
  let id = control_id inst loc "qbc" in
  let more = id ^ "-more" in
  let display = match c with
    | CText raw -> CText (fst (full_text_display inst raw))
    | _ -> c in
  let label = clause_label inst display in
  let icon, value = match display with
    | CText s when s <> "" -> "search", s
    | CItem (("task" | "priority") as f, [arg]) ->
        let glyph = Option.bind (inst.choice (List.assoc f closed_filters) arg.a_disp)
          Properties_value.closed_value_icon_id in
        Option.value glyph ~default:(filter_icon f), label
    | CItem (("task" | "priority" | "page" | "sample") as f, _) -> filter_icon f, label
    | CItem ("tags", _) -> "tag", label
    | CItem ("page-ref", _) -> "link", label
    | CItem (("property" | "private-property"), [key; value]) ->
        let glyph = Option.bind (inst.choice key.a_disp value.a_disp)
          Properties_value.closed_value_icon_id in
        Option.value glyph ~default:"adjustments-horizontal", label
    | CItem (("property" | "private-property"), _) -> "adjustments-horizontal", label
    | CItem ("between", _) -> "calendar", label
    | _ -> "dots", label in
  let actions anchor =
    P.show_menu ~anchor
      [ P.MItem (I.t "query.builder/replace-with-label", fun () ->
          picker inst ~tree ~loc ~anchor)
      ; wrap_menu inst ~tree ~loc ] in
  let icon_button id icon label tooltip on_press =
    let icon = Icons.name_ref icon in
    let color = icon_color icon in
    query_button @@ Ui_components.with_props
      [Ui_components.Prop.opacity (if Option.is_some color then 1. else 0.62);
       Ui_components.Prop.hover_opacity 1.] @@
    Ui_components.icon_button ~variant:`ghost ~size:`sm ~key:id ~width:24 ~min_width:24 ~height:26
      ~padding:0 ~corner_radius:5 ~icon ~label ~tooltip
      ~foreground:(Option.value color ~default:"var(--ls-secondary-text-color)") ~accessibility_identifier:id
      ~disabled:inst.disabled ~on_press [] in
  row ~key:id ~min_width:0 ~cross:`center ~corner_radius:7
    ~border_width:1 ~border_color:"var(--ls-border-color)" ~background:"var(--lx-gray-02)"
    [ icon_button more icon (I.t1 "query.builder/filter-actions" label)
        (I.t "ui/more-actions") (anchored more actions)
    ; (query_button @@ Ui_components.with_props
        [ Ui_components.Prop.white_space `normal; Ui_components.Prop.height_auto ] @@
       Ui_components.button ~variant:`ghost ~size:`sm ~key:"value"
         ~foreground:"var(--ls-primary-text-color)" ~text_alignment:`start
         ~min_height:26 ~padding_horizontal:4 ~padding_vertical:4 ~corner_radius:5
         ~min_width:0 ~style_class:"query-clause" ~accessibility_identifier:id
         ~disabled:inst.disabled ~text:value ~label
         ~on_context_menu:(fun _ -> anchored id actions ())
         ~on_press:(anchored id (fun anchor -> edit_filter inst ~tree ~loc ~anchor c)) [])
    ; icon_button (id ^ "-remove") "x" (I.t1 "query.builder/remove-filter" label) (I.t "ui/delete")
        (fun () -> commit inst ~tree (remove_at !tree loc)) ]

let op_label_el inst ~tree ~loc kind =
  let id = control_id inst loc "qbo" in
  let label = operator_label kind in
  query_button @@ Ui_components.with_props
    [ Ui_components.Prop.font_weight 600
    ; Ui_components.Prop.hover_background "var(--lx-accent-04)" ] @@
  Ui_components.button ~variant:`ghost ~size:`sm ~key:id
    ~foreground:"var(--lx-accent-11)" ~background:"var(--lx-accent-03)"
    ~height:28 ~gap:3 ~padding_horizontal:7 ~corner_radius:6
    ~icon:(`app "chevron-down") ~icon_placement:`trailing
    ~style_class:"query-clause" ~accessibility_identifier:id
    ~disabled:inst.disabled ~text:label ~label ~tooltip:(operator_description kind)
    ~on_press:(anchored id (fun anchor -> group_menu inst ~tree ~loc ~anchor kind)) []

let rec clause_el inst ~tree ~loc = function
  | COp (op, xs) -> clauses_group inst ~tree ~loc:(loc @ [0]) ~kind:op ~clauses:xs
  | c -> filter_el inst ~tree ~loc c

and clauses_group inst ~tree ~loc ~kind ~clauses : t =
  let key = "qg-" ^ loc_key loc in
  let items =
    List.mapi (fun i c -> clause_el inst ~tree ~loc:(loc @ [i + 1]) c) clauses
    @ [add_filter_btn inst ~tree ~loc] in
  let has_groups = List.exists (function COp _ -> true | _ -> false) clauses in
  let compact = loc = [0] && kind = "and" && not has_groups && List.length clauses <= 1 in
  let inline key = row ~key ~min_width:0 ~cross:`start ~flex_wrap:`wrap ~gap:5 items in
  if compact then inline key
  else
    let op = op_label_el inst ~tree ~loc kind in
    if has_groups then
      column ~key ~min_width:0 ~gap:5 ~cross:`start
        [ op
        ; Ui_components.with_props [Ui_components.Prop.padding_left 12; Ui_components.Prop.shadow "inset 1px 0 var(--ls-border-color)"]
            (column ~key:"children" ~cross:`start ~min_width:0 ~gap:5 ~margin_left:10 items) ]
    else
      row ~key ~min_width:0 ~gap:6 ~cross:`start [op; inline "children"]

let editor_el inst ~tree : t =
  let loc = [0] in
  column ~style_class:"cp__query-builder" ~min_width:0 ~gap:4
    (match !tree with
     | CInvalid message -> [ text ~value:(I.t "query/error") []; text ~value:message [] ]
     | COp ("and", []) ->
         [row ~min_width:0 ~cross:`center ~flex_wrap:`wrap ~gap:6
            (List.map (quick_filter inst ~tree ~loc)
              ["task"; "tags"; "page reference"; "full text search"]
             @ [add_filter_btn inst ~tree ~loc])]
     | COp (kind, clauses) -> [clauses_group inst ~tree ~loc ~kind ~clauses]
     | c -> [clauses_group inst ~tree ~loc ~kind:"and" ~clauses:[c]])

(* Per-instance clause drafts are re-parsed when source changes externally. *)
let trees : (int, clause ref * string * string) Hashtbl.t = Hashtbl.create 8

(* Views and query value blocks share the editor; only ownership and
   persistence differ. No synthetic Views instance is needed. *)
let editor_of_inst inst ~active =
    { key = "view-" ^ string_of_int inst.V.id
    ; disabled = false
    ; active
    ; ref_title = (fun uuid -> Hashtbl.find_opt (V.get inst).V.ref_titles uuid)
    ; choice = choice (V.get inst).V.all_props
    ; property_title = (fun ident ->
        Option.map
          (fun p ->
            let fallback =
              Option.value (W.map_get_string p "block/title") ~default:ident
            in
            I.built_in_display_title ~ident ~fallback ())
          (Hashtbl.find_opt (V.get inst).V.all_props ident))
    ; remember_ref = (fun uuid title ->
        let refs = Hashtbl.copy (V.get inst).V.ref_titles in
        Hashtbl.replace refs uuid title;
        V.update inst (fun s -> { s with V.ref_titles = refs }))
    ; save = (fun tree ->
        let state = V.get inst in
        let qsrc = tree_to_dsl tree in
        Hashtbl.replace trees inst.V.id (ref tree, qsrc, state.V.query_block_uuid);
        V.update inst (fun s ->
            { s with V.qsrc; query_builder_revision = s.V.query_builder_revision + 1 });
        if qsrc <> state.V.qsrc then
          Views_query.save_src ~advanced:false ~after:(fun () -> if Views_query.has_results_owner inst then refresh inst) inst qsrc)
    }

let builder_el inst ~tree ~active : t =
  editor_el
    (editor_of_inst inst ~active)
    ~tree

let tree_for inst =
  let state = V.get inst in
  let qsrc = state.V.qsrc and block_uuid = state.V.query_block_uuid in
  let refs = lazy (Hashtbl.fold (fun uuid name acc ->
      (name, uuid) :: acc) state.V.ref_titles []) in
  let normalized_source src =
    Title_refs.rewrite_page_refs ~ranges:Title_refs.query_ranges src (Lazy.force refs)
  in
  match Hashtbl.find_opt trees inst.V.id with
  | Some (r, src, previous_block)
    when (previous_block = "" || previous_block = block_uuid)
         && (src = qsrc || normalized_source src = qsrc) ->
      (* The saved source is authoritative for resolved refs and escaped text.
         Keep the draft cell so open controls still see the current tree. *)
      if src <> qsrc then r := tree_of_src qsrc;
      if previous_block <> block_uuid || src <> qsrc then
        Hashtbl.replace trees inst.V.id (r, qsrc, block_uuid);
      r
  | Some (r, "", "") when block_uuid <> "" ->
      let parsed = tree_of_src qsrc in
      let r = match parsed with
        | CInvalid _ -> ref parsed
        | _ when state.V.is_advanced -> ref parsed
        | _ -> r := parsed; r in
      Hashtbl.replace trees inst.V.id (r, qsrc, block_uuid);
      r
  | _ ->
      let r = ref (tree_of_src qsrc) in
      Hashtbl.replace trees inst.V.id (r, qsrc, block_uuid);
      r

let drop_tree inst = Hashtbl.remove trees inst.V.id
