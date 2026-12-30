(* Edit_view — renders an Edit_model.t as a Lui_elements tree.

     block-editor (column)
       ed-line (text flow)        bounded multiline flows on Web; native
                                  keeps one flow per logical line
         ed-r run fragment        keyed; Plain -> text, Delim -> text
                                  with ed-delim (+ed-hidden when the
                                  caret is outside the construct's
                                  reveal), collapsed Atomic -> ed-pill
                                  with the display label, expanded
                                  Atomic -> ed-raw text
         ed-pad                   zero-width landing span at line end —
                                  caret-rect needs a text node to land
                                  on even when the tail run is hidden
                                  or the line is empty
       ed-overlay (column)        selection rects + caret bar, each in
                                  an .ed-pos wrapper positioned by
                                  typed left/top insets in logical
                                  pixels from Edit_input.frame
       logseq-editor (extension)  hidden input sink — see
                                  extension/logseq_editor.ml

   Narrow patching: frags are keyed by (index, kind-tag); typing inside
   a Plain run republishes the frag items and only the changed ~value
   prop emits a SetProp — children are never re-emitted. Delim reveal
   flips only the style-class prop. *)

open Lui_protocol
open Lui_elements

type rect = Edit_input.rect
type frame = Edit_input.frame

(* tie a derived signal's upstream subscription to the mount scope —
   same helper as Logseq_el.own, kept local so the editor surface has
   zero logseq-dom deps *)
let own context (source : 'a Signal.signal) =
  if (Signal.has_upstream_subscriptions source) then
    Signal.own_signal context.Lui_ui.ui_scope source
  else
    source

let bind_int context node key s =
  Lui_ui.int_property_signal context node key (own context s)

type frag_kind =
  | Frag_plain
  | Frag_delim
  | Frag_pill (* collapsed atomic *)
  | Frag_raw (* expanded atomic — caret inside reveal *)

type frag =
  { idx : int (* position within the line — keyed identity *)
  ; start_off : int
  ; end_off : int (* end of the model-unit range *)
  ; kind : frag_kind
  ; cls : string (* run cls hint, e.g. ed-bold *)
  ; text : string (* source[start_off, end_off) *)
  ; display : string (* pill label *)
  ; shown : bool (* delim: caret/selection inside the construct *)
  ; opening : bool (* delim: opens the construct *)
  ; code_padding : (int * int) option
  }

(* order tag — also the kind marker in the `runs` prop *)
let frag_tag = function
  | Frag_plain -> "p"
  | Frag_delim -> "d"
  | Frag_pill -> "a"
  | Frag_raw -> "r"

let inline_math f =
  f.kind = Frag_pill && List.mem "ed-latex" (String.split_on_char ' ' f.cls)
  && String.starts_with ~prefix:"$" f.text && not (String.starts_with ~prefix:"$$" f.text)

let frag_key f =
  let identity =
    if inline_math f || Edit_model.is_uuid_tag f.cls
       || List.mem "ed-block-ref" (String.split_on_char ' ' f.cls)
    then f.display
    else ""
  in
  (f.idx, frag_tag f.kind, f.cls, identity)

let cls_suffix f = if f.cls = "" then "" else " " ^ f.cls

(* The line-end caret pad is one U+200B character on both hosts. *)
let pad_text = {js|​|js}

(* materialized bytes of the current source — Melange [String.sub]
   copies the whole string per call (O(len s)); a cached [Bytes.t] makes
   every slice extraction O(slice) instead *)
let src_bytes_memo : (string * Bytes.t) option ref = ref None

let src_bytes s =
  match !src_bytes_memo with
  | Some (s0, b) when s0 == s -> b
  | _ ->
      let b = Bytes.of_string s in
      src_bytes_memo := Some (s, b);
      b

let sub_of sb a n = Bytes.unsafe_to_string (Bytes.sub sb a n)

(* clip one run to the line range; kind resolves against reveal state *)
let frag_of_run m sb (r : Edit_runs.run) lo hi idx prev next : frag option =
  let a = max r.start_off lo and b = min r.end_off hi in
  if a >= b then None
  else
    let kind =
      match r.kind with
      | Edit_runs.Plain -> Frag_plain
      | Edit_runs.Delim -> Frag_delim
      | Edit_runs.Atomic ->
          if Edit_model.atomic_expanded m r then Frag_raw else Frag_pill
    in
    let opening = r.kind = Edit_runs.Delim && r.start_off = fst r.reveal in
    let classes = if r.cls = "" then [] else String.split_on_char ' ' r.cls in
    let code_padding =
      if not (List.mem "ed-code" classes) then None
      else if kind = Frag_delim then Some (if opening then 5, 0 else 0, 5)
      else
        let left = match prev with
          | { opening = true; shown = true; _ } :: _ -> 0
          | _ -> 5 in
        let right = match next with
          | d :: _ when d.Edit_runs.start_off < hi && Edit_model.delim_shown m d -> 0
          | _ -> 5 in
        Some (left, right)
    in
    Some
      { idx
      ; start_off = a
      ; end_off = b
      ; kind
      ; cls = r.cls
      ; text = sub_of sb a (b - a)
      ; display = if List.mem "ed-page-ref" classes
                  then "[[" ^ r.display ^ "]]" else r.display
      ; shown = Edit_model.delim_shown m r
      ; opening
      ; code_padding
      }

type line =
  { lidx : int
  ; lo : int
  ; hi : int
  ; frags : frag list
  }

(* first index into the run list whose run can overlap [lo], plus the
   remaining run tail — runs are contiguous and offset-ordered, so the
   cursor is monotone across ascending lines *)
let rec runs_at_offset idx rs lo =
  match rs with
  | (r : Edit_runs.run) :: tl when r.end_off <= lo ->
      runs_at_offset (idx + 1) tl lo
  | _ -> (idx, rs)

(* frags for one line: iteration starts at run index [idx0] and stops at
   the first run at/past [hi], so per-line work is O(overlapping runs),
   not O(all runs); frag [idx] is the run's global index — the keyed
   identity *)
let line_frags m sb idx0 rs lo hi : frag list =
  let rec go idx rs acc =
    match rs with
    | (r : Edit_runs.run) :: tl when r.start_off < hi -> (
        match frag_of_run m sb r lo hi idx acc tl with
        | Some f -> go (idx + 1) tl (f :: acc)
        | None -> go (idx + 1) tl acc)
    | _ -> List.rev acc
  in
  go idx0 rs []

let line_at m sb lidx (lo, hi) : line =
  let idx, rs = runs_at_offset 0 m.Edit_model.runs lo in
  { lidx; lo; hi; frags = line_frags m sb idx rs lo hi }

(* full single-pass recompute: the run cursor advances monotonically
   with the line cursor — O(runs + lines) *)
let lines_of (m : Edit_model.t) : line list =
  let sb = src_bytes m.Edit_model.source in
  let rec go lidx lines_left idx rs acc =
    match lines_left with
    | [] -> List.rev acc
    | (lo, hi) :: rest ->
        let idx, rs = runs_at_offset idx rs lo in
        let l =
          { lidx; lo; hi; frags = line_frags m sb idx rs lo hi }
        in
        go (lidx + 1) rest idx rs (l :: acc)
  in
  go 0 m.Edit_model.lines 0 m.Edit_model.runs []

(* --- incremental line table --------------------------------------------------
   [lines_step] keeps the previous emit and recomputes only the lines
   whose inputs changed, so a caret move or a single-line edit does not
   rebuild the buffer's frag tree.

   - caret/selection/composition updates share [runs]/[lines] with the
     previous model — only a reveal-state flip can dirty a line
   - a [splice] that keeps the run structure ([shape] equal) and the
     line count localizes to the lines overlapping the dirty span;
     lines below it hold the same bytes shifted by the splice delta, so
     their frags are shifted copies rather than recomputes
   - anything else (line-count change, delimiter re-pairing, host
     [set_lines], external [set_source]) falls back to [lines_of] *)

type line_cache =
  { mutable lc_model : Edit_model.t option
  ; mutable lc_lines : line list
  }

let line_cache () = { lc_model = None; lc_lines = [] }

(* indices of lines whose range overlaps [a, b) — a run contributes
   frags to every line it spans *)
let lines_overlapping (lines : (int * int) list) a b : int list =
  let rec go i acc = function
    | [] -> List.rev acc
    | (lo, hi) :: tl ->
        go (i + 1) (if a <= hi && b > lo then i :: acc else acc) tl
  in
  go 0 [] lines

(* lines holding a run whose rendered reveal state flipped between the
   two models. Only Delim and Atomic runs consume reveal state — a Plain
   run's [reveal] is its own span and must not dirty on caret moves
   through it. The run lists pair positionally — callers guarantee
   [shape] equality (non-mutating updates share the list outright), so
   paired kinds always match. *)
let reveal_dirty pm m : int list =
  let rec go acc ors nrs =
    match ors, nrs with
    | (ro : Edit_runs.run) :: otl, (rn : Edit_runs.run) :: ntl ->
        let acc =
          if
            (ro.kind = Edit_runs.Delim
             && Edit_model.delim_shown pm ro
                <> Edit_model.delim_shown m rn)
            || (ro.kind = Edit_runs.Atomic
                && Edit_model.atomic_expanded pm ro
                   <> Edit_model.atomic_expanded m rn)
          then
            lines_overlapping m.Edit_model.lines rn.start_off rn.end_off
            @ acc
          else acc
        in
        go acc otl ntl
    | _ -> acc
  in
  List.sort_uniq Int.compare (go [] pm.Edit_model.runs m.Edit_model.runs)

(* same bytes, [delta] further right — offset-shifted copy *)
let shift_line (l : line) delta : line =
  { l with
    lo = l.lo + delta
  ; hi = l.hi + delta
  ; frags =
      List.map
        (fun (f : frag) ->
          { f with start_off = f.start_off + delta
                 ; end_off = f.end_off + delta })
        l.frags
  }

let apply_dirty m prev_lines dirty : line list =
  let sb = src_bytes m.Edit_model.source in
  List.mapi
    (fun i (l : line) ->
      if List.mem i dirty then line_at m sb i (List.nth m.Edit_model.lines i)
      else l)
    prev_lines

(* splice tier — needs the recorded dirty span, an unchanged split
   ([shape]) and a stable line count; each surviving line is verified
   against the expected prefix/shifted range so a host-side [set_lines]
   interleave degrades to per-line recompute, never wrong output *)
let step_splice pm m prev_lines : line list =
  match m.Edit_model.dirty with
  | Some (pos, old_len, new_len)
    when List.length pm.Edit_model.lines = List.length m.Edit_model.lines
         && Edit_model.shape pm = Edit_model.shape m ->
      let sb = src_bytes m.Edit_model.source in
      let delta = new_len - old_len in
      let dend = pos + max old_len new_len in
      let new_arr = Array.of_list m.Edit_model.lines
      and old_arr = Array.of_list pm.Edit_model.lines in
      let dirty = Array.make (Array.length new_arr) false in
      Array.iteri
        (fun i (nlo, nhi) ->
          if nlo < dend && nhi >= pos then dirty.(i) <- true)
        new_arr;
      List.iter (fun i -> dirty.(i) <- true) (reveal_dirty pm m);
      List.mapi
        (fun i (l : line) ->
          let nlo, nhi = new_arr.(i) in
          let olo, ohi = old_arr.(i) in
          if dirty.(i) then line_at m sb i (nlo, nhi)
          else if (nlo, nhi) = (olo, ohi) then l
          else if nlo = olo + delta && nhi = ohi + delta
          then shift_line l delta
          else line_at m sb i (nlo, nhi))
        prev_lines
  | _ -> lines_of m

let lines_step cache (m : Edit_model.t) : line list =
  let ls =
    match cache.lc_model with
    | None -> lines_of m
    | Some pm ->
        if pm.Edit_model.runs == m.Edit_model.runs
           && pm.Edit_model.lines == m.Edit_model.lines
        then
          match reveal_dirty pm m with
          | [] -> cache.lc_lines
          | dirty -> apply_dirty m cache.lc_lines dirty
        else step_splice pm m cache.lc_lines
  in
  cache.lc_model <- Some m;
  cache.lc_lines <- ls;
  ls

(* Keep browser text reflow local without emitting one row per source
   line. Newlines within each flow remain literal source; the row break
   represents the separator between flows, as it does on native. *)
let web_flow_ranges (m : Edit_model.t) =
  let rec group first last count runs acc = function
    | [] -> List.rev ((first, last) :: acc)
    | (lo, hi) :: rest ->
        let _, runs = runs_at_offset 0 runs lo in
        let inside_atomic =
          match runs with
          | r :: _ -> r.Edit_runs.kind = Atomic && r.start_off < lo
          | [] -> false
        in
        if count >= 32 && not inside_atomic then
          group lo hi 1 runs ((first, last) :: acc) rest
        else group first hi (count + 1) runs acc rest
  in
  match Edit_model.lines_of_source m.source with
  | [] -> assert false
  | (lo, hi) :: rest -> group lo hi 1 m.runs [] rest

(* decimal write without Printf — the prop is re-serialized per emit *)
let rec add_uint b n =
  if n >= 10 then add_uint b (n / 10);
  Buffer.add_char b (Char.unsafe_chr (48 + (n mod 10)))

let add_int b n =
  if n < 0 then (Buffer.add_char b '-'; add_uint b (-n))
  else add_uint b n

(* Each line emits its runs followed by a fixed caret pad at [hi].
   Measurement pairs these spans with the .ed-r nodes in document order. *)
let runs_prop_of (ls : line list) : string =
  let b = Buffer.create 256 in
  let append lo hi kind =
    if Buffer.length b > 0 then Buffer.add_char b ';';
    add_int b lo;
    Buffer.add_char b ',';
    add_int b hi;
    Buffer.add_char b ',';
    Buffer.add_string b kind in
  List.iter
    (fun l ->
      List.iter
        (fun f -> append f.start_off f.end_off (if f.opening then "o" else frag_tag f.kind))
        l.frags;
      append l.hi l.hi "z")
    ls;
  Buffer.contents b

(* the `caret`/`composition` props carry raw model offsets — on web
   (units=U16) they are already utf-16 code units *)
let caret_prop (m : Edit_model.t) : wire_value =
  IntValue m.Edit_model.caret

let composition_prop (m : Edit_model.t) : wire_value =
  match m.Edit_model.composition with
  | Some (a, b) -> StringValue (Printf.sprintf "%d,%d" a b)
  | None -> StringValue ""

(* --- run fragments ------------------------------------------------------------ *)

(* cls tokens that keep the read-mode ref colors on the edit surface —
   the generic pill/raw styling is skipped when one is present *)
let accent_ref_tokens =
  [ "ed-url"; "ed-link"; "ed-page-ref"; "ed-block-ref"; "ed-tag" ]

let accent_ref cls =
  List.exists
    (fun t -> List.mem t accent_ref_tokens)
    (String.split_on_char ' ' cls)

let accent_fg = "var(--lx-accent-11, var(--ls-link-text-color))"

(* Typed inline marks keep editing geometry shared across hosts. Keyed
   remounts pick up mark changes; delimiter visibility stays reactive. *)
let frag_binds cls =
  if cls = "" then [] else
  let module P = Lui_protocol in
  List.concat_map
    (fun t ->
      match t with
      | "ed-bold" -> [ Ui_components.Prop.font_weight 700 ]
      | "ed-italic" -> [ Ui_components.Prop.font_style "italic" ]
      | "ed-code" ->
          [ ( Ui_components.Prop.font_family
                "MonoLisa, 'Fira Code', Monaco, Menlo, Consolas, \
                 'COURIER NEW', monospace" )
          ; Ui_components.Prop.font_size "0.9em"
          ; ( Ui_components.Prop.background
                "var(--lx-gray-06, var(--ls-page-inline-code-bg-color))"
            )
          ; ( Ui_components.Prop.foreground
                "var(--lx-gray-11, var(--ls-page-inline-code-color))" )
          ; Ui_components.Prop.line_height "1.45"
          ; Ui_components.Prop.padding_vertical 3 ]
      | "ed-hl" ->
          [ ( Ui_components.Prop.background "var(--ls-page-mark-bg-color, #fef3ac)" )
          ; ( Ui_components.Prop.foreground "var(--ls-page-mark-color, #262626)" )
          ; Ui_components.Prop.padding_vertical 0
          ; Ui_components.Prop.padding_horizontal 4
          ; Ui_components.Prop.corner_radius 4 ]
      | "ed-strike" ->
          [ Ui_components.Prop.text_decoration "line-through" ]
      | t when List.mem t accent_ref_tokens ->
          [ Ui_components.Prop.foreground accent_fg ]
      | _ -> [])
    (String.split_on_char ' ' cls)

(* kinds take only a static ~style_class at this LUI rev — reactive
   class toggles go through Ui_parts.class_signal (binds StyleClass on
   the mounted node) *)
let frag_view ~asset_reference ~on_input ~start_off_of (frag_s : frag Signal.signal) : t =
  let initial = Signal.sample frag_s in
  let pad_code element =
    match initial.code_padding with
    | None -> element
    | Some _ ->
        Ui_parts.int_prop PaddingLeft
          ~value:(reactive (fun f -> fst (Option.get f.code_padding)) frag_s)
          (Ui_parts.int_prop PaddingRight
             ~value:(reactive (fun f -> snd (Option.get f.code_padding)) frag_s) element)
  in
  match initial.kind with
  | Frag_plain ->
      Ui_components.with_props
        (frag_binds initial.cls)
        (text ~value:(reactive (fun f -> f.text) frag_s)
           ~style_class:("ed-r" ^ cls_suffix initial) [])
      |> pad_code
  | Frag_delim ->
      Ui_parts.string_prop DisplayValue
        ~value:(reactive (fun f -> if f.shown then "inline" else "none") frag_s)
      (Ui_parts.class_signal frag_s
        (fun f ->
          "ed-r ed-delim" ^ (if f.shown then "" else " ed-hidden")
          ^ cls_suffix f)
        (Ui_components.with_props
           (frag_binds (Signal.sample frag_s).cls
            @ if accent_ref (Signal.sample frag_s).cls
              then []
              else
                [ ( Ui_components.Prop.foreground "var(--ls-secondary-text-color)" )
                ])
           (text ~value:(reactive (fun f -> f.text) frag_s)
              ~style_class:"ed-r ed-delim" [])))
      |> pad_code
  | Frag_raw ->
      Ui_parts.class_signal frag_s
        (fun f -> "ed-r ed-raw" ^ cls_suffix f)
        (Ui_components.with_props
           (frag_binds (Signal.sample frag_s).cls
            @ if accent_ref (Signal.sample frag_s).cls
              then []
              else
                [ ( Ui_components.Prop.background "var(--ls-tertiary-background-color)"
                  )
                ])
           (text ~value:(reactive (fun f -> f.text) frag_s)
              ~style_class:"ed-r ed-raw" []))
  | Frag_pill when inline_math initial ->
      Ui_parts.pressable ~on_press:(fun _ ->
        on_input (Edit_input.Pointer
          { offset = start_off_of initial.idx + 1; extend = false; upstream = false }))
        (Ui_components.with_props (frag_binds initial.cls)
           (row ~style_class:("ed-r ed-pill" ^ cls_suffix initial)
              [Logseq_katex.el ~block:false ~display:false ~tex:initial.display ()]))
  | Frag_pill when List.mem "ed-block-ref" (String.split_on_char ' ' (Signal.sample frag_s).cls) ->
      let f = Signal.sample frag_s in
      Ui_components.with_props
        [ ( Ui_components.Prop.foreground accent_fg )
        ; Ui_components.Prop.cursor `pointer ]
        (row ~style_class:("ed-r ed-pill" ^ cls_suffix f)
           [ Render_inline.page_ref ~asset_reference ~refs:[] ~self:"" f.display ])
  | Frag_pill when Edit_model.is_uuid_tag (Signal.sample frag_s).cls ->
      Lui_elements.scoped (fun context ->
        let f = Signal.sample frag_s in
        let st =
          Render_inline.uuid_meta_state context f.display
            ~fallback:(Render_inline.plain_ref_meta "" false false) ()
        in
        let meta = Signal.value st in
        (Ui_components.with_props
           (frag_binds f.cls)
           (text
              ~value:(reactive (fun m -> "#" ^ m.Render_inline.title) meta)
              ~style_class:("ed-r ed-pill" ^ cls_suffix f)
              [])))
  | Frag_pill ->
      (* click reveals the raw source: dropping the caret inside the
         atomic's strict interior expands it via the model *)
      Ui_parts.class_signal frag_s
        (fun f -> "ed-r ed-pill" ^ cls_suffix f)
        (Ui_components.with_props
           (frag_binds (Signal.sample frag_s).cls
            @ [ Ui_components.Prop.cursor `pointer ]
            @ if accent_ref (Signal.sample frag_s).cls
              then []
              else
                [ ( Ui_components.Prop.background "var(--ls-tertiary-background-color)"
                  )
                ; Ui_components.Prop.corner_radius 4
                ; Ui_components.Prop.padding_vertical 0
                ; Ui_components.Prop.padding_horizontal 4 ])
           (text
              ~value:(reactive (fun f -> f.display) frag_s)
              ~style_class:"ed-r ed-pill"
              ~on_press:(fun _ ->
                on_input
                  (Edit_input.Pointer
                     { offset = start_off_of (Signal.sample frag_s).idx + 1
                     ; extend = false
                     ; upstream = false }))
              []))

let same_rendered_frags before after =
  let rec equal a b =
    match a, b with
    | [], [] -> true
    | f :: fs, g :: gs ->
        f.idx = g.idx && f.kind = g.kind && f.cls = g.cls
        && f.text = g.text && f.display = g.display && f.shown = g.shown
        && f.code_padding = g.code_padding
        && equal fs gs
    | _ -> false
  in
  equal before after

let keyed_nodes context parent ~source ~key ~cmp ~mount =
  ignore (Lui_dynamic.keyed context parent source key cmp
    (fun context item -> Lui_elements.mount context (mount item)))

let line_view ~asset_reference ~on_input (line_s : line Signal.signal) : t =
 Lui_elements.custom (fun context parent ->
  (* Offset shifts update the sink's source spans, but unchanged text
     must not reconcile every following line's fragment subtree. *)
  let frags_s =
    own context
      (Signal.cutoff same_rendered_frags (Signal.map (fun l -> l.frags) line_s))
  in
  let start_off_of idx =
    let f = List.find (fun f -> f.idx = idx) (Signal.sample line_s).frags in
    f.start_off
  in
  let line = Lui_elements.mount context ?parent (Ui_components.with_props
     [ Ui_components.Prop.display `block
     ; Ui_components.Prop.position `relative
     ; Ui_components.Prop.z_index 1
     ; Ui_components.Prop.user_select `text ]
     (text ~white_space:`pre_wrap ~style_class:"ed-line" [])) in
  keyed_nodes context line ~source:frags_s ~key:frag_key ~cmp:Stdlib.compare
    ~mount:(frag_view ~asset_reference ~on_input ~start_off_of);
  ignore (Lui_elements.mount context ~parent:line (text ~value:pad_text ~style_class:"ed-r ed-pad" []));
  line)

(* --- selection overlay + caret -------------------------------------------------
   Position each decoration in logical editor coordinates. Insets move
   the wrapper without consuming the background bar's available width. *)

(* layout props reject negatives: a mid-reflow measure can report a
   transient negative rect (e.g. a `**` delimiter insertion shifting
   runs before the next layout) — clamp rather than crashing the
   flush inside set_prop *)
let clamp_nonneg v = if v < 0 then 0 else v

let ed_pos_wrap rect_s =
  Ui_parts.float_prop InsetLeft
    ~value:(reactive (fun r -> float r.Edit_input.x) rect_s)
  (Ui_parts.float_prop InsetTop
    ~value:(reactive (fun r -> float r.Edit_input.y) rect_s)
  (Ui_components.with_props
    [ Ui_components.Prop.position `absolute ]
    (row ~style_class:"ed-pos" [])))

let sel_rect_view (r_s : (int * rect) Signal.signal) : t =
 Lui_elements.custom (fun context parent ->
  let rect_s = own context (Signal.map snd r_s) in
  let wrap = Lui_elements.mount context ?parent (ed_pos_wrap rect_s) in
  let bar =
    Lui_elements.mount context ~parent:wrap (Ui_components.with_props
       [ ( Ui_components.Prop.background "var(--ls-selection-background-color)" )
       ; Ui_components.Prop.corner_radius 2 ]
       (row ~style_class:"ed-sel" []))
  in
  bind_int context bar WidthValue
    (Signal.map (fun r -> clamp_nonneg r.Edit_input.w) rect_s);
  bind_int context bar HeightValue
    (Signal.map (fun r -> clamp_nonneg r.Edit_input.h) rect_s);
  wrap)

type caret_observer =
  { token : unit ref
  ; block_id : string
  ; frame : frame Signal.signal
  ; scope : Signal.scope
  ; input : Edit_input.event -> unit
  ; retire : unit -> unit
  }

let active_caret_observer : caret_observer option ref = ref None

let notify_caret_input block_id frame event =
  match !active_caret_observer with
  | Some observer
    when observer.block_id = block_id && observer.frame == frame
         && not (Signal.scope_is_disposed observer.scope) ->
      observer.input event
  | _ -> ()

let caret_visibility context ~model ~frame ~block_id =
  let scope = context.Lui_ui.ui_scope in
  let token = ref () in
  let visible = Signal.state context.Lui_ui.ui_scheduler true in
  let visible_signal = Signal.own_signal scope (Signal.value visible) in
  let focused = ref true in
  let composing = ref (Edit_model.composing (Signal.get model)) in
  let current_model = ref (Signal.get model) in
  let current_frame = ref (Signal.get frame) in
  let timer = ref None in
  let epoch = ref 0 in
  let retired = ref false in
  let subscriptions = ref [] in
  let current () =
    not !retired && not (Signal.scope_is_disposed scope)
    && match !active_caret_observer with
       | Some observer -> observer.token == token
       | None -> false
  in
  let eligible () =
    !focused && Option.is_some !current_frame.Edit_input.caret
    && !current_frame.Edit_input.selection = []
    && Edit_model.selection_range !current_model = None
  in
  let cancel () =
    incr epoch;
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None
  in
  let rec arm generation =
    timer :=
      Some
        (Ui_services.timers_timeout
           (fun () ->
             if current () && generation = !epoch then (
               timer := None;
               if eligible () && not !composing then (
                 Signal.set visible (not (Signal.get_state visible));
                 Ui_services.request_flush ();
                 if current () && generation = !epoch then arm generation)))
           500)
  in
  let reset () =
    if current () then (
      cancel ();
      Signal.set visible (eligible ());
      if eligible () && not !composing then arm !epoch)
  in
  let retire () =
    if not !retired then (
      retired := true;
      cancel ();
      List.iter Signal.dispose_subscription !subscriptions;
      subscriptions := [];
      if not (Signal.scope_is_disposed scope) then Signal.set visible false;
      match !active_caret_observer with
      | Some observer when observer.token == token -> active_caret_observer := None
      | _ -> ())
  in
  let input event =
    (match event with
     | Edit_input.Focus -> focused := true
     | Edit_input.Blur -> focused := false; composing := false
     | Edit_input.Composition ((Comp_start | Comp_update), _) -> composing := true
     | Edit_input.Composition ((Comp_end | Comp_cancel), _) -> composing := false
     | _ -> ());
    reset ()
  in
  Option.iter (fun observer -> observer.retire ()) !active_caret_observer;
  active_caret_observer := Some { token; block_id; frame; scope; input; retire };
  subscriptions :=
    [ Signal.subscribe model (fun value ->
          current_model := value;
          composing := Edit_model.composing value;
          reset ())
    ; Signal.subscribe frame (fun value -> current_frame := value; reset ())
    ];
  Signal.on_dispose scope retire;
  reset ();
  visible_signal

let caret_view ?visible (frame : frame Signal.signal) : t =
 Lui_elements.custom (fun context parent ->
  (* test mounts under if_ — caret is Some whenever this renders *)
  let r_s =
    own context
      (Signal.map
         (fun f ->
           Option.value f.Edit_input.caret
             ~default:{ x = 0; y = 0; w = 0; h = 0 })
         frame)
  in
  let wrap = Lui_elements.mount context ?parent (ed_pos_wrap r_s) in
  let bar =
    Lui_elements.mount context ~parent:wrap (Ui_components.with_props
       [ ( Ui_components.Prop.background
             "var(--ls-caret-color, var(--ls-primary-text-color))" )
       ; Ui_components.Prop.position `relative
       ; Ui_components.Prop.z_index 2 ]
       (match visible with
        | None -> row ~style_class:"ed-caret" ~width:2 []
        | Some visible ->
            row ~style_class:"ed-caret" ~width:2
              ~opacity:(reactive (fun shown -> if shown then 1. else 0.) visible) []))
  in
  bind_int context bar HeightValue
    (Signal.map (fun r -> clamp_nonneg r.Edit_input.h) r_s);
  wrap)

let overlay ?visible (frame : frame Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let sel_s =
    own context
      (Signal.map
         (fun f -> List.mapi (fun i r -> (i, r)) f.Edit_input.selection)
         frame)
  in
  (* Hosts with their own caret painter suppress the shared overlay.
     All other hosts use the measured rectangle. *)
  let caret =
    if Ui_services.env_paints_caret () then []
    else
     [ if_
         ~test:
           (own context
              (Signal.map
                 (fun f -> Option.is_some f.Edit_input.caret) frame))
         (caret_view ?visible frame)
     ]
  in
  (Ui_components.with_props
     [ Ui_components.Prop.position `absolute
     ; Ui_components.Prop.inset 0.
     ; Ui_components.Prop.pointer_enabled false ]
     (column ~style_class:"ed-overlay"
        (keyed ~source:sel_s ~key:fst ~cmp:Int.compare
           ~mount:sel_rect_view
         :: caret))))

(* --- input sink ---------------------------------------------------------------- *)

let sink ~scope ~block_id ~source_s ~runs_s ~model ~comp_s ~on_input : t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_ui.extension context Editor_sink.identifier in
  Lui_ui.key context node ("ed-sink-" ^ block_id);
  Lui_ui.extension_property context node "block-id" (StringValue block_id);
  (* the web adapter materializes these on its hidden textarea; native
     hosts render the surface, so the same e2e/a11y hooks ride the
     extension node itself *)
  Lui_ui.extension_property context node "accessibility-identifier"
    (StringValue ("edit-block-" ^ block_id));
  Lui_ui.extension_property context node "data-testid"
    (StringValue "block editor");
  (* the web adapter's hidden textarea carries class ed-input +
     data-block-id; the clipboard guards (editing_clipboard_target,
     targets_block_editor) and document keydown routing match on those
     selectors, so the native sink needs the same surface *)
  Lui_ui.extension_property context node "style-class"
    (StringValue "ed-input");
  Lui_ui.extension_property context node "attrs"
    (StringValue
       (Printf.sprintf {|{"data-block-id":"%s"}|} block_id));
  Lui_ui.extension_property_signal context node "source" source_s;
  Lui_ui.extension_property_signal context node "runs" runs_s;
  Lui_ui.extension_property_signal context node "caret"
    (own context (Signal.map caret_prop model));
  if Ui_services.env_paints_caret () then
    Lui_ui.extension_property_signal context node "caret-upstream"
      (own context (Signal.map (fun m -> BoolValue m.Edit_model.caret_upstream) model));
  Lui_ui.extension_property_signal context node "composition" comp_s;
  Lui_ui.on_event context node
    (fun ev ->
      match ev with
      | ExtensionEvent (_, ident, "dom-event", fields)
        when ident = Editor_sink.identifier -> (
          (* native hosts carry document-level events (keydown feeding
             popups and global chords) through the focused node — unwrap
             and fan out to the document listeners like the logseq-*
             dom trampoline does; a no-op on web *)
          let field name =
            match String_map.find_opt name fields with
            | Some (StringValue s) -> Some s
            | _ -> None
          in
          match field "name" with
          | Some name ->
              Ui_services.dom_emit_json name
                (match field "payload" with
                 | Some p -> p
                 | None -> "null")
          | None -> ())
      | ExtensionEvent (_, ident, name, fields)
        when ident = Editor_sink.identifier -> (
          match Edit_input.decode name fields with
          | Some e -> on_input e
          | None -> ())
      | _ -> ());
  (match parent with
   | Some p -> Lui_ui.append context p node
   | None -> ());
  Option.iter (fun scope ->
    Outline_viewport_state.register_editor context ~node ~uuid:block_id ~scope) scope;
  node)

(* --- root --------------------------------------------------------------------- *)

type standalone_editor =
  { read_model : unit -> Edit_model.t
  ; update_model : (Edit_model.t -> Edit_model.t) -> unit
  ; refresh_frame : unit -> unit
  ; input : Edit_input.event -> unit
  }

let standalone_editors : (int, standalone_editor) Hashtbl.t = Hashtbl.create 1
let standalone_editor sink = Hashtbl.find_opt standalone_editors sink

(* Standalone editors such as the page title live outside
   Editor_state.editing. Index them by block id so input transactions can
   retarget queued events without going through block editing state. *)
let standalone_by_block : (string, standalone_editor) Hashtbl.t = Hashtbl.create 1

let standalone_for_block block_id = Hashtbl.find_opt standalone_by_block block_id

let standalone_input block_id =
  Option.map (fun editor -> editor.input) (standalone_for_block block_id)

(* Editor_keys installs the input-ordering hook. A true result means the
   event belongs to an active transaction and is already queued. *)
let intercept_standalone_input : (string -> Edit_input.event -> bool) ref =
  ref (fun _ _ -> false)

let render ~scope ~standalone ~model ~frame ~block_id ~on_input ~cls ~typography : t =
 Lui_elements.custom (fun context parent ->
  let on_input ev =
    if !intercept_standalone_input block_id ev then () else on_input ev
  in
  let host_paints_caret = Ui_services.env_paints_caret () in
  let visible =
    if host_paints_caret || Ui_services.env_css_animations () then None
    else Some (caret_visibility context ~model ~frame ~block_id)
  in
  let model = own context (Signal.map Edit_model.display_model model) in
  let cache = line_cache () in
  (* [lines_step] returns the previous list untouched when nothing a
     line depends on changed; the cutoff then keeps the whole line
     subtree idle on caret/IME flushes *)
  let mapped =
    own context
      (Signal.map
         (fun m ->
           (* Visual ranges belong to cursor navigation. Rendering them
              as explicit rows makes a transient narrow measurement
              persist forever, even after the editor grows again. *)
           let lines =
             match cache.lc_model with
             | Some previous when previous.source == m.Edit_model.source -> previous.lines
             | _ ->
               match m.units with
               | U16 -> web_flow_ranges m
               | Bytes -> Edit_model.lines_of_source m.source
           in
           lines_step cache { m with lines })
         model)
  in
  let lines_s = own context (Signal.cutoff ( == ) mapped) in
  let runs_s =
    own context
      (Signal.map (fun ls -> StringValue (runs_prop_of ls)) lines_s)
  in
  let source_s =
    own context (Signal.map (fun m -> StringValue m.Edit_model.source) model)
  in
  let comp_s = own context (Signal.map composition_prop model) in
  let surface = column ~style_class:("block-editor" ^ cls) ~grow:1. [] in
  let editor = Lui_elements.mount context ?parent
    (Ui_components.with_props (Ui_components.Prop.cursor `text :: typography) surface) in
  let asset_reference =
    if Option.is_some scope && Ui_services.env_native_block_controls ()
    then Render_inline.Editor_reference else Render_inline.Preview in
  let mount_line = line_view ~asset_reference ~on_input in
  (* An empty source still has a first line for the caret. *)
  let first_line = own context (Signal.map List.hd lines_s) in
  let following_lines = own context (Signal.map List.tl lines_s) in
  ignore (Lui_elements.mount context ~parent:editor (mount_line first_line));
  keyed_nodes context editor ~source:following_lines ~key:(fun l -> l.lidx) ~cmp:Int.compare
    ~mount:mount_line;
  let selection =
    if host_paints_caret then
      if_ ~test:(reactive (fun f -> f.Edit_input.selection <> []) frame) (overlay frame)
    else overlay ?visible frame in
  ignore (Lui_elements.mount context ~parent:editor selection);
  let sink_id = Lui_elements.mount context ~parent:editor (sink ~scope ~block_id ~source_s ~runs_s ~model ~comp_s ~on_input) in
  Option.iter (fun owner ->
    Hashtbl.replace standalone_editors sink_id owner;
    Hashtbl.replace standalone_by_block block_id owner;
    Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
      (match standalone_editor sink_id with
       | Some current when current == owner -> Hashtbl.remove standalone_editors sink_id
       | _ -> ());
      match Hashtbl.find_opt standalone_by_block block_id with
      | Some current when current == owner -> Hashtbl.remove standalone_by_block block_id
      | _ -> ())) standalone;
  editor)

let view_with_scope ?(typography = []) ~scope ~model ~frame ~block_id ~on_input ~cls () =
  render ~scope ~standalone:None ~model ~frame ~block_id ~on_input ~cls ~typography

(* Standalone inputs, including page-title drafts, do not borrow the global
   outliner edit session. Its editor surface supplies an explicit scope. *)
let view ~model ~frame ~block_id ~on_input ~cls : t =
  render ~scope:None ~standalone:None ~model ~frame ~block_id ~on_input ~cls ~typography:[]

let standalone_view ~model ~standalone ~frame ~block_id ~on_input ~cls : t =
 Lui_elements.scoped (fun _ ->
  let standalone = Some standalone in
  (render ~scope:None ~standalone ~model ~frame ~block_id ~on_input ~cls ~typography:[]))
