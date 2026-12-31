(* Edit_input — conduit events -> Edit_model updates.

   The platform conduit (extension/logseq_editor.ml on web) decodes its
   host listeners into the [event] vocabulary below; [handle] applies it
   to the model and fires [route] callbacks for the intents the buffer
   cannot resolve locally (block split/merge/indent, menu commands).
   The input layer never touches js_app/db code — callers wire [route]
   to their state layer.

   Measurement flows back the other way: [conduit] ops are host calls
   implemented over the rendered run text nodes; [measure] folds them
   into a [frame] for the view's overlay. *)

open Lui_protocol

type rect =
  { x : int
  ; y : int
  ; w : int
  ; h : int
  } (* px, block-editor relative *)

type frame =
  { caret : rect option
  ; selection : rect list (* one rect per selected visual line *)
  }

let empty_frame = { caret = None; selection = [] }

(* Host geometry uses logical pixels relative to the editor; offsets use
   the model's units. Selection rectangles come from the platform range,
   since wrapped/bidirectional ranges cannot be inferred from two carets. *)
type conduit =
  { caret_rect : ?upstream:bool -> int -> rect option (* byte off -> caret rect *)
  ; selection_rects : int * int -> rect list
  ; offset_at : x:int -> y:int -> int option (* px -> byte off *)
  ; line_ranges : unit -> (int * int) list (* visual lines as [lo, hi) *)
  ; async_measurement : bool
  ; set_input_focus : bool -> unit
  }

let no_conduit =
  { caret_rect = (fun ?upstream:_ _ -> None)
  ; selection_rects = (fun _ -> [])
  ; offset_at = (fun ~x:_ ~y:_ -> None)
  ; line_ranges = (fun () -> [])
  ; async_measurement = false
  ; set_input_focus = (fun _ -> ())
  }

type route =
  { split_block : unit -> unit
  ; merge_prev : unit -> unit
  ; indent : unit -> unit
  ; outdent : unit -> unit
  ; cancel : unit -> unit
  ; focused : bool -> unit (* gained/lost — callers blink the caret *)
  ; menu : string -> unit (* context-menu / palette intents *)
  }

let no_route =
  { split_block = ignore
  ; merge_prev = ignore
  ; indent = ignore
  ; outdent = ignore
  ; cancel = ignore
  ; focused = ignore
  ; menu = ignore
  }

type comp_state =
  | Comp_start
  | Comp_update
  | Comp_end
  | Comp_cancel

(* the DOM beforeinput delete family is directional; the model's
   delete_kind names the same operations without the direction split *)
type delete_kind =
  | Del_backward
  | Del_forward
  | Del_word_backward
  | Del_word_backward_with_line_stops
  | Del_word_forward
  | Del_to_next_word_start
  | Del_line_backward
  | Del_line_forward
  | Del_selection

type event =
  | Key of Edit_model.key_event * bool (* repeat *)
  | Insert of string
  | Delete of delete_kind
  | Composition of comp_state * string (* state, marked/committed text *)
  | Focus
  | Blur
  | Pointer of { offset : int; extend : bool; upstream : bool }
  | Dblclick of int * int (* byte off, click count — word/line selection *)
  | Menu of string

let delete_kind_of_string = function
  | "backward" -> Some Del_backward
  | "forward" -> Some Del_forward
  | "word-backward" -> Some Del_word_backward
  | "word-forward" -> Some Del_word_forward
  | "line-backward" -> Some Del_line_backward
  | "line-forward" -> Some Del_line_forward
  | "selection" -> Some Del_selection
  | _ -> None

(* --- wire decoding --------------------------------------------------------------
   Extension event name + fields -> event; mirrors the emit side in
   logseq_editor.ml. Unknown names/kinds decode to None — host event
   vocabularies grow forward. *)

let str_field fields k =
  match String_map.find_opt k fields with
  | Some (StringValue s) -> Some s
  | _ -> None

let bool_field fields k =
  match String_map.find_opt k fields with
  | Some (BoolValue b) -> b
  | _ -> false

let int_field fields k =
  match String_map.find_opt k fields with
  | Some (IntValue n) -> Some n
  | _ -> None

let decode name fields : event option =
  match name with
  | "key" -> (
      match str_field fields "key" with
      | Some key ->
          let kev =
            { Edit_model.key
            ; shift = bool_field fields "shift"
            ; alt = bool_field fields "alt"
            ; meta = bool_field fields "meta"
            ; ctrl = bool_field fields "ctrl"
            ; synthetic = false
            }
          in
          Some (Key (kev, bool_field fields "repeat"))
      | None -> None)
  | "insert" -> Option.map (fun t -> Insert t) (str_field fields "text")
  | "delete" -> (
      match str_field fields "kind" with
      | Some k -> Option.map (fun k -> Delete k) (delete_kind_of_string k)
      | None -> None)
  | "composition" -> (
      match str_field fields "state" with
      | Some "start" -> Some (Composition (Comp_start, ""))
      | Some "update" ->
          Some
            (Composition
               (Comp_update, Option.value (str_field fields "text") ~default:""))
      | Some "end" ->
          Some
            (Composition
               (Comp_end, Option.value (str_field fields "text") ~default:""))
      | Some "cancel" -> Some (Composition (Comp_cancel, ""))
      | _ -> None)
  | "focus" -> Some Focus
  | "blur" -> Some Blur
  | "pointer" -> (
      match int_field fields "offset" with
      | Some offset ->
          Some (Pointer { offset; extend = bool_field fields "extend"
                        ; upstream = bool_field fields "upstream" })
      | None -> None)
  | "dblclick" -> (
      match int_field fields "offset" with
      | Some off -> Some (Dblclick (off, int_field fields "clicks" |> Option.value ~default:2))
      | None -> None)
  | "menu" -> Option.map (fun n -> Menu n) (str_field fields "name")
  | _ -> None

(* --- mapping ------------------------------------------------------------------ *)

let delete m = function
  | Del_backward -> Edit_model.delete_backward m
  | Del_forward -> Edit_model.delete_forward m
  | Del_word_backward -> Edit_model.delete_word_backward m
  | Del_word_backward_with_line_stops ->
      Edit_model.delete_word_backward ~separate_line_endings:true m
  | Del_word_forward -> Edit_model.delete_word_forward m
  | Del_to_next_word_start -> Edit_model.delete_word_forward ~to_next_word_start:true m
  | Del_line_backward ->
      (* DOM soft/hard-line backward deletes to the visual line start *)
      let lo, _ = Edit_model.line_bounds m in
      Edit_model.delete_span m lo m.Edit_model.caret
  | Del_line_forward ->
      let _, hi = Edit_model.line_bounds m in
      Edit_model.delete_span m m.Edit_model.caret hi
  | Del_selection -> (
      match Edit_model.selection_range m with
      | Some (lo, hi) -> Edit_model.splice m lo hi ""
      | None -> m)

(* Paragraph selection uses the nearest visual row across a hard newline. *)
let paragraph_row (m : Edit_model.t) d =
  match d with
  | Edit_model.Up when m.caret > 0 ->
      Option.bind (String.rindex_from_opt m.source (m.caret - 1) '\n')
        (fun lf ->
          List.fold_left (fun last ((lo, _) as row) ->
            if lo <= lf then Some row else last) None m.lines)
  | Edit_model.Down ->
      Option.bind (String.index_from_opt m.source m.caret '\n')
        (fun lf -> List.find_opt (fun (lo, _) -> lo > lf) m.lines)
  | _ -> None

(* Hit-test the target row at the original horizontal goal. Use the
   midpoint of its own caret rect to account for the caret's inset. *)
let vertical ?(by_paragraph = false) ~conduit ~extend m d =
  (* A blank row may have no measured caret yet. Once the column is
     established, only the destination needs geometry. *)
  let goal =
    match m.Edit_model.vertical_goal_x with
    | Some _ as goal -> goal
    | None ->
        Option.map (fun r -> r.x)
          (conduit.caret_rect ~upstream:m.caret_upstream m.caret)
  in
  match goal with
  | None -> m
  | Some goal_x ->
      let row =
        if by_paragraph then paragraph_row m d
        else
          let caret_line = Edit_model.caret_line m in
          match d with
          | Edit_model.Up when caret_line > 0 ->
              List.nth_opt m.lines (caret_line - 1)
          | Edit_model.Down -> List.nth_opt m.lines (caret_line + 1)
          | _ -> None
      in
      let target =
        match row, d with
        | Some (lo, hi), _ when lo = hi -> Some lo
        | Some (lo, _), _ ->
            Option.bind (conduit.caret_rect lo) (fun tr ->
              conduit.offset_at ~x:goal_x ~y:(tr.y + (tr.h / 2)))
        | None, Edit_model.Up when by_paragraph -> Some 0
        | None, Edit_model.Down when by_paragraph -> Some (String.length m.source)
        | None, _ -> None
      in
      match target with
      | None -> m
      | Some off ->
          let anchor = if extend then Option.value m.anchor ~default:m.caret else off in
          (* A hit at the target row's trailing edge can share the next row's start. *)
          let upstream =
            (match row with Some (_, hi) -> off = hi | None -> false)
            && Edit_model.shared_line_end off m.lines
          in
          Edit_model.set_vertical_goal
            (Edit_model.select ~upstream m ~anchor ~focus:off) goal_x

(* routed intents + host-resolved moves; every other action already ran
   through Edit_model.apply inside handle_key *)
let apply_action ~route ~conduit m (a : Edit_model.edit_action) =
  match a with
  | Edit_model.SplitBlock -> route.split_block (); m
  | Edit_model.Merge_prev -> route.merge_prev (); m
  | Edit_model.Indent -> route.indent (); m
  | Edit_model.Outdent -> route.outdent (); m
  | Edit_model.Cancel -> route.cancel (); m
  | Edit_model.Caret_move (Edit_model.Up | Edit_model.Down as d) ->
      vertical ~conduit ~extend:false m d
  | Edit_model.Select_move (Edit_model.Up | Edit_model.Down as d) ->
      vertical ~conduit ~extend:true m d
  | _ -> m

(* Dictionary boundaries use the host's source units, like pointer hits. *)
let word_segmenter : (string -> int -> int * int) option ref = ref None

let handle ~route ~conduit m (ev : event) : Edit_model.t =
  let preserves_vertical_goal =
    match ev with
    | Key ({ Edit_model.key = "ArrowUp" | "ArrowDown"; meta = false
           ; ctrl = false; alt = false; _ }, _) -> true
    | _ -> false
  in
  let m = if preserves_vertical_goal then m else Edit_model.clear_vertical_goal m in
  match ev with
  | Key (kev, _repeat) ->
      let m', a = Edit_model.handle_key m kev in
      apply_action ~route ~conduit m' a
  | Insert text -> Edit_model.insert_text m text
  | Delete k -> delete m k
  | Composition (Comp_start, _) ->
      Edit_model.composition_begin m m.Edit_model.caret
  | Composition (Comp_update, text) ->
      Edit_model.composition_update m ~text
  | Composition (Comp_end, text) -> Edit_model.composition_commit m text
  | Composition (Comp_cancel, _) -> Edit_model.composition_cancel m
  | Focus -> route.focused true; m
  | Blur -> route.focused false; Edit_model.composition_cancel m
  | Pointer { offset; extend; upstream } ->
      let offset = Edit_model.pointer_offset ~extend m offset in
      let anchor =
        if extend then Option.value m.Edit_model.anchor ~default:m.caret
        else offset
      in
      Edit_model.select ~upstream ~pointer_selection:extend m ~anchor ~focus:offset
  | Dblclick (off, clicks) ->
      let anchor, focus =
        if clicks >= 3 then Edit_model.line_bounds_at m off
        else Edit_model.word_bounds ?segment:!word_segmenter m.Edit_model.units m.Edit_model.source off
      in
      Edit_model.select m ~anchor ~focus
  | Menu name -> route.menu name; m

(* fold the conduit's measurements into the frame the overlay draws:
   the caret bar plus one selection rect per selected visual line *)
let measure conduit (m : Edit_model.t) : frame =
  let m = Edit_model.display_model m in
  let caret = conduit.caret_rect ~upstream:m.Edit_model.caret_upstream m.caret in
  let selection =
    match Edit_model.selection_range m with
    | None -> []
    | Some range -> conduit.selection_rects range
  in
  { caret; selection }
