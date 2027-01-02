(* .ls-property-dialog — the "Add property" / "Set property" picker
   opened from the "/" command popover, mod+p / Ctrl+Alt+P, the
   `.ls-new-property` button, or `;;` in the editor.

   One state slot owns the active property workflow. Trigger-owned
   pickers follow their buttons; editor-positioned pickers use a point,
   and commands without a trigger use the centered overlay.

   Phases (cljs property.cljs property-input):
   1. property select — text field + property list ("New option:"
      creates in set mode)
   2. type select   — property name + type list
   3. node tags     — class select with a fixed Continue action for :node
   4. value         — select with placeholder "Set <title>" or the
                      shared calendar for date/datetime

   For tag (class) pages an existing property is added via
   class-add-property instead of taking a value. *)

open Promise_ext
open Lui_elements
module D = Properties_data
module S = Properties_state
module Sel = Properties_select
module V = Properties_value
module W = Wire

type target =
  { uuid : string
  ; uuids : string list (* all selected block uuids for batch ops *)
  ; db_id : int option
  ; is_tag : bool
  ; title : string
  }

type phase =
  | Prop_select
  | Type_select of string (* new property name *)
  | Node_tags of W.t (* property entity *)
  | Value_edit of W.t (* property entity *)

type placement = Centered
  | Anchor_rect of (float * float * float * float) | Trigger of string | Dialog_trigger of string

(* one open dialog at a time (cljs treats it as the single active
   modal); the signal is created lazily by the overlay view's context *)
type dlg_state =
  { d_target : target
  ; d_remove : bool
  ; d_placement : placement
  ; mutable d_phase : phase
  ; mutable d_phase_sig : phase Signal.state option
  ; mutable d_flush_time : unit -> unit
  }

let current : dlg_state option ref = ref None
let current_on_close : (unit -> unit) ref = ref (fun () -> ())
let current_sig : dlg_state option Signal.state option ref = ref None
let open_requests = Ui_effect.request ()
let open_scope : Signal.scope option ref = ref None
let pending_open : Signal.scope option ref = ref None
let live_triggers : (string, int) Hashtbl.t = Hashtbl.create 16

let retire_open () =
  ignore (Ui_effect.issue open_requests);
  let pending = !pending_open in
  pending_open := None;
  Option.iter Signal.dispose_scope pending

let state_signal sched =
  match !current_sig with
  | Some s -> s
  | None ->
      let s = Signal.state sched !current in
      current_sig := Some s;
      s

let publish d =
  match !current_sig with
  | Some s -> Runtime.signal_set s d
  | None -> ()

let set_phase d p =
  d.d_phase <- p;
  match d.d_phase_sig with
  | Some s -> Runtime.signal_set s p
  | None -> ()

let close () =
  retire_open ();
  let previous = !current in
  Option.iter (fun d -> d.d_flush_time ()) previous;
  let on_close = !current_on_close in
  current_on_close := (fun () -> ());
  current := None;
  publish None;
  if Option.is_some previous then on_close ()

let is_open () = !current <> None

(* ---------- helpers ---------- *)

let ident_of prop =
  D.getk prop "db/ident" |> Option.value ~default:""

let title_of prop =
  D.gets prop "block/title" |> Option.value ~default:""

let type_of prop =
  D.getk prop "logseq.property/type" |> Option.value ~default:"default"

let icon_name_of_property prop =
  Option.value ~default:"letter-t" (D.property_type_icon (ident_of prop) (type_of prop))

let is_checkbox prop = type_of prop = "checkbox"

let owners d =
  match d.d_target.uuids with [] -> [d.d_target.uuid] | us -> us

(* ---------- writes shared by phases ---------- *)

let close_current d =
  match !current with Some active when active == d -> close () | _ -> ()

let finish_write d task =
  ignore (let* _ = task in
    S.refresh_all ();
    close_current d;
    Js.Promise.resolve ())

let for_owners d write =
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | uuid :: rest -> let* _ = write uuid in run rest
  in
  run (owners d)

let write_prop_value d prop w =
  match w with
  | Some v ->
      finish_write d (D.batch_set_property ~block_uuids:(owners d)
        ~ident:(ident_of prop) ~value:v)
  | None -> ()

(* cljs add-or-remove-property-value: for multiple-values properties
   (many cardinality or block/tags) picking an already-selected value
   removes it *)
let is_many prop =
  (match D.getk prop "db/cardinality" with
   | Some "db.cardinality/many" | Some "many" -> true
   | _ -> false)
  || ident_of prop = "block/tags"

(* after "Text"/"URL" is chosen the cljs flow creates the empty value
   block and lands the caret in it — await the area refresh so the
   pending editor mounts (and steals focus) before the next keystroke;
   fire-and-forget refresh left focus on the block body and the value
   row stuck on "Empty" after the typed title was already persisted *)
let add_empty_text_block d prop =
  let ident = ident_of prop in
  !(Editor_state.close_block_editor) ();
  (* Choosing the property commits the selection to value editing, which
     clears block selection once the editor session lands. Do it before
     dismissing the picker as well: while the value editor is still being
     created, normal-mode Delete/Backspace must not act on the old
     selection. *)
  if Editor_state.ready () then
    Editor_state.set (fun st ->
        { st with
          Editor_state.selected = Editor_state.String_set.empty
        ; selected_footer = None
        ; anchor = None
        ; action_bar = false
        });
  let owner = List.hd (owners d) in
  let value_uuid = Ui_services.env_random_uuid () in
  let title = if is_many prop then "" else
    Option.fold ~none:"" ~some:D.ref_title (D.getf prop "logseq.property/default-value") in
  V.set_pending_edit ~block_uuid:owner ~ident ~value_uuid ();
  (* Dismiss before the asynchronous write: while the picker remains open
     its focus containment owns the keyboard, so fast typing that belongs
     to the pending value editor is swallowed by the picker search input. *)
  close_current d;
  (let* _ = for_owners d (fun block_uuid ->
    D.create_property_text_block ~block_uuid ~ident
      ~title ~new_block_id:(if block_uuid=owner then value_uuid else Ui_services.env_random_uuid ()) ())
  in
  (* Await refresh_all_now so on_appear → enter_edit runs against the new
     value row before the user types *)
  let* _ = S.refresh_all_now () in
  Js.Promise.resolve ())
  |> ignore

(* chosen an existing property from the select *)
let rec property_chosen d prop =
  if d.d_target.is_tag then (
    finish_write d (D.class_add_property ~class_uuid:d.d_target.uuid
         ~ident:(ident_of prop)))
  else if is_checkbox prop && d.d_target.uuids = [] then (
    write_prop_value d prop
      (Some (Option.value (D.getf prop "logseq.property/scalar-default-value")
        ~default:(W.Bool false))))
  else if d.d_target.uuids = []
          && not (is_many prop)
          && List.mem (type_of prop) ["default"; "url"] then (
    let uuid = d.d_target.uuid in
    let closed = Option.fold ~none:[] ~some:W.elems (D.getf prop "property/closed-values") in
    let active () = Option.exists (fun dialog -> dialog == d) !current in
    ignore (let* block = D.entity_by_uuid uuid in
      if not (active ()) then Js.Promise.resolve ()
      else if Option.is_some (D.getf (D.untag block) (ident_of prop)) then (
        set_phase d (Value_edit prop);
        Js.Promise.resolve ())
      else match closed, D.getf prop "logseq.property/default-value" with
      | [], _ -> add_empty_text_block d prop; Js.Promise.resolve ()
      | _, None -> set_phase d (Value_edit prop); Js.Promise.resolve ()
      | _, Some default ->
          let* eligible = V.closed_values_for_owner ~block_uuid:uuid closed in
          if active () then (
            match List.find_opt (V.choice_selected default) eligible with
            | Some choice -> write_prop_value d prop (Some (W.Int (Option.get (D.entity_id_of choice))))
            | None -> set_phase d (Value_edit prop));
          Js.Promise.resolve ()))
  else set_phase d (Value_edit prop)

(* values may be bare eids, bare ident keywords or entity stubs whose
   db/id is an Int / Keyword / lookup-ref *)
and value_ids ent ident =
  match D.getf (D.untag ent) ident with
  | Some w ->
      List.fold_left
        (fun (ids, idents) e ->
          match e with
          | W.Int i -> (i :: ids, idents)
          | W.Keyword k -> (ids, k :: idents)
          | _ -> (
            match D.getf (D.untag e) "db/id" with
            | Some (W.Int i) -> (i :: ids, idents)
            | Some (W.Keyword k) -> (ids, k :: idents)
            | _ -> (ids, idents)))
        ([], []) (W.elems w)
  | None -> ([], [])

and pick_value d prop id =
  (* cljs stays open on many-cardinality; single picks close *)
  let ident = ident_of prop in
  let uuids =
    match d.d_target.uuids with [] -> [ d.d_target.uuid ] | us -> us
  in
  let origin = Runtime.repo (), Runtime.route () in
  let owned () = origin = (Runtime.repo (), Runtime.route ())
    && Option.fold ~none:false ~some:(fun active -> active == d) !current in
  if not (owned ()) then Js.Promise.resolve ()
  else if is_many prop then begin
    (* deterministic batch semantics: the tag counts as "on" only when
       every operating block carries it — a mixed selection adds it
       everywhere (set is idempotent) instead of inverting whichever
       block happened to sort first *)
    let* picked = D.entity (W.Int id) in
    let picked_ident = D.getk (D.untag picked) "db/ident" in
    let has_value ent =
      let cur_ids, cur_idents = value_ids ent ident in
      List.mem id cur_ids
      || (match picked_ident with
          | Some i -> List.mem i cur_idents
          | None -> false)
    in
    let* ents =
      Js.Promise.all
        (Array.of_list (List.map (fun u -> D.entity_by_uuid u) uuids))
    in
    let all_hit =
      Array.to_list ents |> List.for_all has_value
    in
    if not (owned ()) then Js.Promise.resolve () else
    let* _ =
      (if all_hit then
         (match uuids with
          | _ :: _ :: _ ->
              D.batch_delete_property_value ~block_uuids:uuids
                ~ident ~value:(W.Int id)
          | _ ->
              D.delete_property_value ~block_uuid:d.d_target.uuid
                ~ident ~value:(W.Int id))
       else
         (match uuids with
          | _ :: _ :: _ ->
              D.batch_set_property ~block_uuids:uuids ~ident
                ~value:(W.Int id)
          | _ ->
              D.set_block_property ~block_uuid:d.d_target.uuid ~ident
                ~value:(W.Int id)))
    in
    (if owned () then S.refresh_all ());
    (* re-render the value list — picked items keep their check
       state from the refreshed entity *)
    Js.Promise.resolve ()
  end
  else
    let* _ = D.batch_set_property ~block_uuids:uuids ~ident ~value:(W.Int id) in
    S.refresh_all ();
    close_current d;
    Js.Promise.resolve ()

and valid_property_name s =
  String.trim s <> "" && not (String.length s > 0
       && (s.[0] = '#'
          || (String.length s > 1 && s.[0] = '[' && s.[1] = '[')))

and on_type_chosen d name ty =
  (* cljs add-existing-or-new-property validates the name client-side and
     shows invalid-name without calling the worker *)
  if not (valid_property_name name) then
    S.toast_error (I18n.t "property/invalid-name-error")
  else
  (let* res =
    D.upsert_property
      ~schema:(W.Map [ (W.Keyword "logseq.property/type", W.Keyword ty) ])
      ~property_name:name ()
    |> (fun p ->
        Js.Promise.catch
          (fun _ -> Js.Promise.resolve W.Nil)
          p)
  in
  (match D.untag res with
   | W.Nil ->
       S.toast_error (I18n.t "property/create-error")
   | W.Map _ as prop ->
       if d.d_target.is_tag then (
         (match ident_of prop with
          | "" -> ()
          | ident ->
              ignore
                (D.class_add_property ~class_uuid:d.d_target.uuid
                   ~ident));
         S.refresh_all ();
         close ())
       else (
         match ty with
         | "checkbox" ->
             write_prop_value d prop (Some (W.Bool false))
         | "default" | "url" ->
             add_empty_text_block d prop
         | "node" -> set_phase d (Node_tags prop)
         | _ -> set_phase d (Value_edit prop))
   | _ -> S.toast_error (I18n.t "property/create-error"));
  Js.Promise.resolve ())
  |> ignore

(* ---------- phase views ---------- *)

(* fetch-backed list: the select mounts immediately with its input while
   [fetch] resolves, then swaps in results — loading, failure (with
   retry), and per-query pending states all live inside Sel.view. [compact]
   switches to the anchored popover spec (32px input + 32px rows) —
   master's mod+p picker is that compact dropdown, not the roomier
   centered-card variant *)
let async_select ~placeholder ?(compact = false) ?(presentation = Sel.Standard) ?(multiple_choices = false) ?(clear_input_on_choice = false) ?(new_case_sensitive = false) ?new_option ?validate_new ?empty_result_text ?saving ?on_search ?on_load_more ?selected_keys ?mixed_keys ?extra_items ?(search_delay_ms = 0)
    fetch : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let scope = context.Lui_ui.ui_scope in
  let load_st =
    Signal.state sched (Ui_effect.Loading : Sel.item list Ui_effect.load)
  in
  let run () =
    if Ui_effect.alive scope then
      Runtime.signal_set load_st Ui_effect.Loading;
    ignore
      ((let* items = fetch () in
        if Ui_effect.alive scope then
          Runtime.signal_set load_st (Ui_effect.Ready items);
        Js.Promise.resolve ())
       |> Js.Promise.catch (fun _ ->
            if Ui_effect.alive scope then
              Runtime.signal_set load_st
                (Ui_effect.Failed (Failure "property select load"));
            Js.Promise.resolve ()))
  in
  run ();
  let load_sig = Signal.value load_st in
  Sel.view ~placeholder ~compact ~presentation ~multiple_choices
    ~clear_input_on_choice ~new_case_sensitive ?new_option ?validate_new
    ?empty_result_text ?on_search ?on_load_more
    ?selected_keys ?mixed_keys ?extra_items ~search_delay_ms
    ~items_st:
      (Logseq_el.own context
         (Signal.map
            (function Ui_effect.Ready items -> items | _ -> []) load_sig))
    ~loading:
      (Logseq_el.own context
         (Signal.map2 (fun state saving -> saving || state = Ui_effect.Loading)
            load_sig (Option.value saving ~default:(Signal.constant sched false))))
    ~failed:
      (Logseq_el.own context
         (Signal.map
            (function Ui_effect.Failed _ -> true | _ -> false) load_sig))
    ~on_retry:run [])

(* cljs property-handler/class-property-excludes *)
let class_property_excludes =
  [ "logseq.property.class/properties"; "block/tags"; "logseq.property/icon"
  ; "block/alias"; "logseq.property/enable-history?"
  ; "logseq.property/exclude-from-graph-view"
  ; "logseq.property/template-applied-to"
  ; "logseq.property/hide-empty-value"
  ; "logseq.property.class/hide-from-node"; "logseq.property/page-tags"
  ; "logseq.property.class/extends"
  ; "logseq.property.class/bidirectional-property-title"
  ; "logseq.property.class/enable-bidirectional?"
  ; "logseq.property/publishing-public?"
  ; "logseq.property.user/avatar"; "logseq.property.user/email"
  ; "logseq.property.user/name" ]

(* Intersect stored attributes with the normal picker’s eligible properties.
   Rendered rows omit tags and can include inherited or empty values. *)
let removable_property_items d =
  let uuids = List.sort_uniq String.compare (owners d) in
  let total = List.length uuids in
  let repo = Runtime.repo () in
  let* blocks = Editor_cmds.get_blocks repo uuids in
  let* properties = D.all_properties (D.uuid_ref d.d_target.uuid) in
  if List.length blocks <> total then failwith "Missing property owner";
  let targets = Hashtbl.create 32 in
  List.iter (fun block ->
    match D.entity_uuid_of block, D.untag block with
    | Some uuid, W.Map fields ->
        List.iter (function
          | W.Keyword ident, value when not (D.value_empty_p value) ->
              let found = Option.value ~default:[] (Hashtbl.find_opt targets ident) in
              Hashtbl.replace targets ident (uuid :: found)
          | _ -> ()) fields
    | _ -> failwith "Invalid property owner") blocks;
  W.elems properties
  |> List.filter_map (fun prop ->
    let ident = ident_of prop in
    match title_of prop, Hashtbl.find_opt targets ident with
    | "", _ | _, None -> None
    | title, Some block_uuids ->
        let detail = if total > 1 then
            Printf.sprintf "%d/%d" (List.length block_uuids) total else "" in
        Some (Sel.item ~key:ident ~tip:ident ~icon:(icon_name_of_property prop)
          ~detail ~strong:true title (fun () ->
            if Runtime.repo () = repo then
              finish_write d (D.batch_remove_property ~block_uuids ~ident))))
  |> Js.Promise.resolve

let prop_select_view d : t =
  let placeholder =
    if d.d_remove then I18n.t "property/unset-property-placeholder"
    else if d.d_target.is_tag then
      I18n.t1 "property/add-to-tag-placeholder" d.d_target.title
    else I18n.t "property/add-or-change"
  in
  let new_option =
    if d.d_remove then None
    else Some (fun name -> set_phase d (Type_select name))
  in
  let validate_new =
    if d.d_remove then None
    else Some (fun name ->
      if valid_property_name name then None
      else Some (I18n.t "property/invalid-name-error"))
  in
  let empty_result_text =
    if d.d_remove then Some (I18n.t "property/no-removable-properties") else None
  in
  row ~gap:0 ~cross:`start
    [Ui_components.with_props [Ui_components.Prop.overflow `hidden; Ui_components.Prop.width_auto]
    (box ~min_width:210 ~height:286 ~min_height:286
      [async_select ~placeholder
    ~compact:true ~presentation:Sel.Property_name
    ~new_case_sensitive:true
    ?new_option ?validate_new ?empty_result_text
    (fun () ->
     if d.d_remove then removable_property_items d else
     let* w =
       if d.d_target.is_tag then D.all_properties_unscoped ()
       else D.all_properties (D.uuid_ref d.d_target.uuid)
     in
     let properties =
       let properties = W.elems w in
       if d.d_target.is_tag then
         List.filter
           (fun p -> not (List.mem (ident_of p) class_property_excludes))
           properties
       else properties
     in
     let items =
       List.filter_map
         (fun p ->
           match title_of p with
           | "" -> None
           | t ->
               Some
                 (Sel.item ~key:(ident_of p) ~tip:(ident_of p)
                    ~icon:(icon_name_of_property p)
                    ~strong:true t
                    (fun () -> property_chosen d p)))
         properties
     in
     Js.Promise.resolve items)])]

let type_select_view d name : t =
 Lui_elements.scoped (fun context ->
  let expanded = Signal.state context.Lui_ui.ui_scheduler true in
  let collapse () = Runtime.signal_set expanded false in
  let dismiss _ = collapse () in
  (row ~gap:4 ~cross:`center
     [ row ~gap:4 ~cross:`center ~min_width:160 ~min_height:28
         [ row ~width:15 ~height:24 ~main:`center ~cross:`center
             [ Ui_components.with_props [Ui_components.Prop.opacity 0.8]
                 (box ~width:6 ~height:6 ~corner_radius:3
                   ~background:"var(--lx-gray-08)" []) ]
         ; text ~value:name ~font_size:"15px" ~line_height:"22.5px" [] ]
     ; box
         [ Ui_components.with_props
             [Ui_components.Prop.font_size "14px";
              Ui_components.Prop.line_height "20px"]
             (select ~key:"type-control" ~min_width:208
                ~placeholder:(I18n.t "property/select-type-placeholder")
                ~height:32 ~padding_horizontal:8 ~padding_vertical:0
                ~gap:0 ~corner_radius:6 ~border_width:1
                ~border_color:"hsl(var(--border))"
                ~background:"hsl(var(--background))"
                ~foreground:"hsl(var(--foreground))"
                ~on_press:(fun _ -> Runtime.signal_set expanded
                  (not (Runtime.signal_get expanded)))
                ~on_dismiss:dismiss [])
         ; reactive (fun open_ ->
             if not open_ then spacer []
             else
               (* A vertical override suppresses native select-item centering.
                  Without PopupX the menu still uses the trigger as its anchor. *)
               (if Lui_ui.host context = Lui_protocol.WebHost then Fun.id
                else fun menu -> Ui_parts.float_prop Lui_protocol.PopupY ~value:0. menu) @@
               Ui_components.with_props [Ui_components.Prop.min_width 208;
                 Ui_components.Prop.position `fixed] @@
               Ui_components.menu_card ~key:"type-options" ~offset:6.
                 ~data_attrs:["data-app-menu", "false"]
                 ~anchor:`below
                 ~anchor_alignment:`start ~on_dismiss:dismiss
                 (List.map (fun (ty,label) ->
                   Ui_components.dropdown_menu_item ~key:ty ~text:(I18n.t label)
                       ~style:(Slot_style.make ~hover_background:"var(--lx-gray-05)"
                         ~hover_foreground:"var(--lx-gray-12)" ())
                       ~selected:false ~selection_placement:`leading ~gap:8
                       ~height:32 ~padding_horizontal:8 ~padding_vertical:6
                       ~corner_radius:4 ~foreground:"var(--lx-gray-12)"
                       ~on_press:(fun _ -> collapse ();
                         on_type_chosen d name ty) [])
                   Properties_menu.type_names)) (Signal.value expanded) ]
     ]))

(* master's class-select: checkbox rows over all classes, free text
   creates a class through <create-class!>, and picks toggle
   db/add|db/retract on the property's logseq.property/classes *)
let node_tags_view d prop : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let scope = context.Lui_ui.ui_scope in
  let repo = Runtime.repo () in
  let alive () = Ui_effect.alive scope && Runtime.repo () = repo in
  let prop_uuid = Option.get (D.entity_uuid_of prop) in
  let saving = Signal.state sched false in
  let save action =
    if alive () && not (Runtime.signal_get saving) then begin
      Runtime.signal_set saving true;
      ignore ((let* () = action () in
        if alive () then Runtime.signal_set saving false;
        Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ ->
          if alive () then begin
            Runtime.signal_set saving false;
            S.toast_error (I18n.t "property/tag-update-error")
          end;
          Js.Promise.resolve ()))
    end
  in
  let selected = Signal.state sched
    (match D.getf prop "logseq.property/classes" with
     | Some values -> List.filter_map D.entity_uuid_of (W.elems values)
     | None -> []) in
  let created = Signal.state sched [] in
  let update uuid =
    let chosen = Runtime.signal_get selected in
    let add = not (List.mem uuid chosen) in
    let* _ = D.transact
        [W.List [W.Keyword (if add then "db/add" else "db/retract");
          D.uuid_ref prop_uuid; W.Keyword "logseq.property/classes";
          D.uuid_ref uuid]] in
    if alive () then begin
      Runtime.signal_set selected
        (if add then uuid :: chosen else List.filter ((<>) uuid) chosen);
      S.refresh_all ()
    end;
    Js.Promise.resolve ()
  in
  let toggle uuid = save (fun () -> update uuid) in
  let create title =
    let title = String.trim title in
    if title <> "" then save (fun () ->
      let* res = D.create_class title in
      let uuid = Option.get (D.create_result_uuid res) in
      if not (alive ()) then Js.Promise.resolve ()
      else begin
        Runtime.signal_set created
          (Runtime.signal_get created @ [ Sel.item ~key:uuid title (fun () -> toggle uuid) ]);
        update uuid
      end)
  in
  column ~gap:0
    [ async_select ~placeholder:(I18n.t "property/choose-tags") ~saving:(Signal.value saving)
        ~compact:(d.d_placement <> Centered)
        ~multiple_choices:true ~selected_keys:(Signal.value selected)
        ~extra_items:(Signal.value created)
        ~new_option:create
        (fun () ->
          let* w = D.all_classes () in
          W.elems w
          |> List.filter_map
               (fun c ->
                  match title_of c, D.entity_uuid_of c with
                  | "", _ | _, None -> None
                  | t, Some uuid ->
                      Some (Sel.item ~key:uuid t (fun () -> toggle uuid)))
          |> Js.Promise.resolve)
    ; row ~padding_horizontal:8 ~padding_vertical:6
        [ Ui_components.button ~key:"continue" ~variant:`outline ~size:`sm
            ~grow:1. ~text:(reactive (fun tags ->
              I18n.t (if tags = [] then "property/skip-choosing-tag" else "property/continue"))
              (Signal.value selected))
            ~disabled:(reactive Fun.id (Signal.value saving))
            ~on_press:(fun _ -> save (fun () ->
              let* updated = D.entity_by_uuid prop_uuid in
              if alive () then set_phase d (Value_edit (D.untag updated));
              Js.Promise.resolve ())) [] ] ])

let value_items ?closed_values ~on_pick prop wire_values =
  let ty = type_of prop in
  let closed =
    match closed_values, D.getf prop "property/closed-values" with
    | Some values, _ -> values
    | None, Some w -> W.elems w
    | None, None -> []
  in
  if closed <> [] then
    List.filter_map
      (fun c ->
        let title = D.ref_title c in
        match D.entity_id_of c with
        | Some id when String.trim title <> "" ->
            Some (Sel.item ~key:("entity-" ^ string_of_int id)
                    ?icon:(V.closed_value_icon_id c) title (fun () -> on_pick id))
        | _ -> None)
      closed
  else
    match ty with
    | "number" | "default" | "url" ->
        List.map (fun (id, title) ->
          Sel.item ~key:("entity-" ^ string_of_int id) title
            (fun () -> on_pick id))
          (D.property_value_options wire_values)
    | _ ->
        List.filter_map
          (fun v ->
            match D.entity_id_of v with
            | Some id ->
                Some
                  (Sel.item ~key:("entity-" ^ string_of_int id) (D.ref_title v) (fun () ->
                       on_pick id))
            | None -> None)
          wire_values

(* :logseq.property/icon's value editor is the icon picker — the
   generic select paths would write a text-block ref or entity id
   where the icon schema requires a {:type :id} map. *)
let icon_value_view d : t =
 Lui_elements.scoped (fun _ ->
  Emoji_mart.install ();
  (Ui_components.with_props
     [Ui_components.Prop.font_size "1rem"; Ui_components.Prop.line_height "1.5"]
     (Icon_picker.picker_view ~del:false ~emoji_only:false ~close:(fun () -> close_current d)
             ~on_chosen:(fun c ->
               (match c with
                | Icon_picker.Remove ->
                    for_owners d (fun block_uuid -> D.remove_block_property ~block_uuid
                      ~ident:"logseq.property/icon")
                | Icon_picker.Emoji id ->
                    let* _ = D.batch_set_property ~block_uuids:(owners d)
                      ~ident:"logseq.property/icon"
                      ~value:
                        (W.Map
                           [ (W.Keyword "type", W.Keyword "emoji")
                           ; (W.Keyword "id", W.String id) ]) in
                    Js.Promise.resolve ()
                | Icon_picker.Tabler (id, color) ->
                    let* _ = D.batch_set_property ~block_uuids:(owners d)
                      ~ident:"logseq.property/icon"
                      ~value:
                        (W.Map
                           ([ (W.Keyword "type", W.Keyword "tabler-icon")
                            ; (W.Keyword "id", W.String id) ]
                            @
                            match color with
                            | Some c -> [ (W.Keyword "color", W.String c) ]
                            | None -> [])) in
                    Js.Promise.resolve ())
               |> finish_write d))))

let date_value_view d prop : t =
 Lui_elements.scoped (fun context ->
  let alive=ref true in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive:=false);
  let many = is_many prop in
  let loaded=Signal.state context.Lui_ui.ui_scheduler
    (if many then Some W.Nil else None) in
  let ident=ident_of prop and is_datetime=type_of prop="datetime" in
  let owners=match d.d_target.uuids with [] -> [d.d_target.uuid] | owners -> owners in
  if not many then ignore (let* block=D.entity_by_uuid d.d_target.uuid in
    let value=Option.value (D.getf (D.untag block) ident) ~default:W.Nil in
    let* value=match is_datetime,D.untag value,D.entity_id_of value with
      | false,W.Int id,_ | false,_,Some id ->
          let* entity=D.entity (W.Int id) in
          ignore (Option.get (D.entity_id_of entity));
          Js.Promise.resolve entity
      | _ -> Js.Promise.resolve value in
    if !alive then Runtime.signal_set loaded (Some (D.untag value));
    Js.Promise.resolve ());
  let ctx : V.ctx =
    {owner_key="property-dialog";block_uuid=d.d_target.uuid;block_id=d.d_target.db_id;
     navigation_owner=Property_navigation.owner ~scope:"property-dialog" ~container:d.d_target.uuid;
     refresh=(fun () -> ());is_page=false;class_schema=false;read_only=false} in
  let writes = ref 0 and dismiss_after_write = ref false in
  let dismiss () =
    if !writes = 0 then close_current d else dismiss_after_write := true
  in
  let write value =
    incr writes;
    ignore (let* _ = D.batch_set_property ~block_uuids:owners ~ident ~value in
      decr writes;
      S.refresh_all ();
      if !dismiss_after_write && !writes = 0 then close_current d;
      Js.Promise.resolve ())
  in
  (reactive (function
    | None -> column ~width:556 []
    | Some value -> V.date_picker_content ctx ~ident ~is_datetime ~value
        ~on_value:write ~on_dismiss:dismiss
        ~register_flush:(fun flush -> d.d_flush_time <- flush)
        ~on_clear:(fun () ->
          write (W.Keyword "logseq.property/empty-placeholder");
          dismiss ())) (Signal.value loaded)))

let value_edit_view d prop : t =
 Lui_elements.custom (fun context parent ->
  let ty = type_of prop in
  let selected = Signal.state context.Lui_ui.ui_scheduler [] in
  let mixed = Signal.state context.Lui_ui.ui_scheduler [] in
  let created = Signal.state context.Lui_ui.ui_scheduler [] in
  let origin = Runtime.repo (), Runtime.route () in
  let owned () = Ui_effect.alive context.Lui_ui.ui_scope
    && origin = (Runtime.repo (), Runtime.route ())
    && Option.fold ~none:false ~some:(fun active -> active == d) !current in
  (* Match the mutation rule: checked when every owner has the value,
     indeterminate when the owners disagree. *)
  let read_selected () =
    if not (owned ()) then Js.Promise.resolve () else
    if is_many prop then begin
      let* per_owner =
        Js.Promise.all
          (Array.of_list
             (List.map
                (fun uuid ->
                  let* block = D.entity_by_uuid uuid in
                  V.reference_keys
                    (Option.value (D.getf (D.untag block) (ident_of prop))
                       ~default:W.Nil))
                (owners d)))
      in
      (if owned () then begin
         let key_lists = Array.to_list per_owner in
         let checked, rest =
           match key_lists with [] -> [], [] | first :: rest -> first, rest
         in
         let all = List.filter
           (fun key -> List.for_all (fun keys -> List.mem key keys) rest) checked
         in
         let union = List.sort_uniq compare (List.concat key_lists) in
         Runtime.signal_set selected all;
         Runtime.signal_set mixed
           (List.filter (fun key -> not (List.mem key all)) union)
       end);
      Js.Promise.resolve ()
    end else begin
      let* block = D.entity_by_uuid (List.hd (owners d)) in
      let* keys = V.reference_keys (Option.value (D.getf (D.untag block) (ident_of prop)) ~default:W.Nil) in
      (if owned () then begin
         Runtime.signal_set selected keys;
         Runtime.signal_set mixed []
       end);
      Js.Promise.resolve ()
    end
  in
  let on_pick id =
    ignore
      (Worker_client.recover_notification_rejection
         (let* () = pick_value d prop id in
          read_selected ()))
  in
  let after_write task =
    ignore
      (Worker_client.recover_notification_rejection
         (let* _ = task in
          if owned () then (
            S.refresh_all ();
            if not (is_many prop) then close_current d);
          read_selected ()))
  in
  let write_new value = if owned () then
    after_write (D.batch_set_property ~block_uuids:(owners d) ~ident:(ident_of prop) ~value) in
  if not (List.mem ty ["checkbox"; "date"; "datetime"; "asset"])
     && ident_of prop <> "logseq.property/icon" then ignore (read_selected ());
  if ty = "date" || ty = "datetime" then Lui_elements.mount context ?parent (date_value_view d prop)
  else if ty = "checkbox" then
    Lui_elements.mount context ?parent (async_select ~placeholder:(I18n.t1 "property/set-placeholder" (title_of prop))
      ~compact:(d.d_placement <> Centered)
      (fun () ->
       if d.d_target.uuids <> [] then
         Js.Promise.resolve (List.map (fun (key, value) ->
           Sel.item (I18n.t key) (fun () -> write_prop_value d prop (Some (W.Bool value))))
           ["ui/true", true; "ui/false", false])
       else
      (let* block = D.entity_by_uuid d.d_target.uuid in
       let value = match D.getf (D.untag block) (ident_of prop) with
         | Some value -> value
         | None -> Option.value (D.getf prop "logseq.property/scalar-default-value") ~default:(W.Bool false)
       in
       let checked = value = W.Bool true in
       Js.Promise.resolve
         [Sel.item ~checked (title_of prop)
            (fun () -> write_prop_value d prop (Some (W.Bool (not checked))))])))
  else if ident_of prop = "logseq.property/icon" then
    Lui_elements.mount context ?parent (icon_value_view d)
  else
    let placeholder = I18n.t1 "property/set-placeholder" (title_of prop) in
    let closed = Option.fold ~none:[] ~some:W.elems (D.getf prop "property/closed-values") in
    let on_new =
      if closed <> [] || List.mem ty ["property";"asset"] then None
      else if ty = "number" then
        Some
          (fun text ->
            match D.number_of_text text with
            | Some n ->
                if owned () then after_write
                  (D.add_number_value ~block_uuids:(owners d) ~ident:(ident_of prop) ~number:n)
            | None -> ())
      else if ty = "string" then
        Some (fun text -> write_new (W.String text))
      else if List.mem ty ["node";"page";"class"] then
        Some
          (fun text ->
            ignore
              (let* res =
                 (* cljs <create-page-if-not-exists!: class-type
                    and block/tags values are classes *)
                 V.create_node prop text
               in
               let* () =
                 match D.create_result_uuid res with
                 | Some uuid -> (
                     let* id = D.db_id_of_uuid uuid in
                     match id with
                     | Some id ->
                         (* keep the fresh entity visible and checked in
                            the still-open many picker — master swaps the
                            raw string for the entity id in
                            *selected-choices without closing *)
                         if owned () && is_many prop then
                           Runtime.signal_set created
                             (Runtime.signal_get created
                              @ [ Sel.item
                                    ~key:("entity-" ^ string_of_int id)
                                    (String.trim text)
                                    (fun () -> on_pick id) ]);
                         write_new (W.Int id);
                         Js.Promise.resolve ()
                     | None -> Js.Promise.resolve ())
                 | None -> Js.Promise.resolve ()
               in
               Js.Promise.resolve ()))
      else
        Some
          (fun text ->
            (* text value -> create value block *)
            if owned () then after_write (for_owners d (fun block_uuid ->
              D.create_property_text_block ~block_uuid
                ~ident:(ident_of prop) ~title:text
                ~new_block_id:(Ui_services.env_random_uuid ()) ())))
    in
    if closed <> [] then
      Lui_elements.mount context ?parent (async_select ~placeholder ~compact:(d.d_placement <> Centered) ~selected_keys:(Signal.value selected)
        ~mixed_keys:(Signal.value mixed)
        (fun () ->
         let rec eligible_for values = function
           | [] -> Js.Promise.resolve values
           | block_uuid :: rest ->
               let* values = V.closed_values_for_owner ~block_uuid values in
               eligible_for values rest in
         let* eligible = eligible_for closed (owners d) in
         Js.Promise.resolve (value_items ~closed_values:eligible ~on_pick prop [])))
    else if ty = "asset" then
      Lui_elements.mount context ?parent
        (V.asset_picker ~block_uuids:(owners d) ~ident:(ident_of prop)
           ~many:(is_many prop)
           ~close:(fun () -> close_current d) ~refresh:S.refresh_all)
    else if List.mem ty [ "node"; "page"; "class"; "property" ] then
      let _, initial, on_search, on_load_more =
        V.node_items_source ~block_uuid:d.d_target.uuid ~prop
          ~on_pick
      in
      (* first open reuses the already-started fetch; retries re-source
         so a failed selector query can actually recover *)
      let first_fetch = ref true in
      let fetch () =
        if !first_fetch then (
          first_fetch := false;
          initial)
        else
          let _, items, _, _ =
            V.node_items_source ~block_uuid:d.d_target.uuid ~prop ~on_pick
          in
          items
      in
      (* cljs select-node: the same node picker as a value cell —
         left checkboxes for many-cardinality, viewport-bound results *)
      Lui_elements.mount context ?parent (async_select ~placeholder ~presentation:Sel.Node_picker
         ~multiple_choices:(is_many prop) ~clear_input_on_choice:true
         ~selected_keys:(Signal.value selected)
         ~mixed_keys:(Signal.value mixed)
         ~extra_items:(Signal.value created)
         ?new_option:on_new
         ?on_load_more ~on_search:(Some on_search) fetch)
    else
      Lui_elements.mount context ?parent (async_select ~placeholder ~compact:(d.d_placement <> Centered) ~selected_keys:(Signal.value selected)
         ~mixed_keys:(Signal.value mixed)
         ?new_option:on_new
         (fun () ->
          let* w =
            D.property_values ~property_ident:(ident_of prop)
              ~block:(D.uuid_ref d.d_target.uuid)
          in
          Js.Promise.resolve (value_items ~on_pick prop (W.elems w)))))

let date_phase = function
  | Value_edit prop -> List.mem (type_of prop) ["date";"datetime"]
  | Prop_select | Type_select _ | Node_tags _ -> false

let asset_phase = function
  | Value_edit prop -> type_of prop = "asset"
  | Prop_select | Type_select _ | Node_tags _ -> false

let icon_phase = function
  | Value_edit prop -> ident_of prop = "logseq.property/icon"
  | Prop_select | Type_select _ | Node_tags _ -> false

let with_phase d render : t =
 Lui_elements.scoped (fun context ->
  let phase=Signal.state context.Lui_ui.ui_scheduler d.d_phase in
  d.d_phase_sig<-Some phase;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> d.d_phase_sig<-None);
  (render (Signal.value phase)))

let dialog_content ?compact_width ~phase d : t =
  reactive (fun p ->
    let content_sized = d.d_placement <> Centered && match p with
      | Value_edit prop ->
          let ty = type_of prop in
          ident_of prop <> "logseq.property/icon"
          && not (List.mem ty ["date"; "datetime"; "checkbox"; "string"; "asset"])
          && (List.mem ty ["node"; "page"; "class"; "property"; "number"]
              || Option.fold ~none:false ~some:(fun values -> W.elems values <> [])
                   (D.getf prop "property/closed-values"))
      (* cljs property-key popup is w-auto: an unmatched name's
         nowrap "+ New option: …" row widens it past the 224 minimum *)
      | Prop_select -> d.d_placement <> Centered
      | Type_select _ | Node_tags _ -> false in
    Ui_components.with_props
      (if content_sized then [Ui_components.Prop.width_auto;
        Ui_components.Prop.min_width 224; Ui_components.Prop.max_width 600] else [])
    (column ~gap:0 ?width:(if icon_phase p then Some 380 else if date_phase p || asset_phase p || content_sized then None else match p with
      | Prop_select -> Some 224 | Type_select _ -> None | _ -> compact_width)
      [match p with
       | Prop_select -> prop_select_view d
       | Type_select name -> type_select_view d name
       | Node_tags prop -> node_tags_view d prop
       | Value_edit prop -> Properties_popup.with_value_hover ~property_type:(type_of prop)
           (value_edit_view d prop)])) phase

let trigger_popover key d phase =
  Ui_components.with_props
    [ Ui_components.Prop.overflow `auto; Ui_components.card_shadow ]
    (Ui_parts.int_prop Lui_protocol.MaxHeight
       ~value:(reactive (fun p ->
         if date_phase p || icon_phase p || asset_phase p then
           max 0 (int_of_float (Ui_services.dom_viewport_height ()) - 16)
         else 288) phase)
       (popover ~target:(Anchor { side = `below; source = Target key
          ; align = `start; offset = 0.; align_offset = 0. })
          ~padding:0 ~border_width:1
          ~corner_radius:6 ~background:"hsl(var(--popover))"
          ~foreground:"hsl(var(--popover-foreground))"
          ~border_color:"hsl(var(--border))"
          ~style_class:"ui__popover-content ls-property-dialog"
          ~data_attrs:[ ("role", "dialog") ]
          ~transition:Ui_components.popover_transition
          ~on_dismiss:(fun _ -> close ())
          [ dialog_content ~compact_width:224 ~phase d ]))

(* Portaled popovers inherit modal ownership from their logical parent.
   Keep the picker under its dialog, outside the replaceable button row. *)
let host ~in_dialog : t =
 Lui_elements.scoped (fun context ->
  if not in_dialog then begin
    open_scope := Some context.Lui_ui.ui_scope;
    Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
        match !open_scope with
        | Some scope when scope == context.Lui_ui.ui_scope ->
            open_scope := None;
            retire_open ()
        | _ -> ());
  end;
  let s = state_signal context.Lui_ui.ui_scheduler in
  let owns = function
    | Dialog_trigger _ -> in_dialog
    | Centered | Anchor_rect _ | Trigger _ -> not in_dialog in
  (reactive ~equal:(==)
     (fun dopt ->
        match dopt with
        | None -> if in_dialog then Logseq_el.nothing else column ~gap:2 []
        | Some d when not (owns d.d_placement) -> Logseq_el.nothing
        | Some d -> with_phase d (fun phase ->
            match d.d_placement with
            | Trigger key | Dialog_trigger key -> trigger_popover key d phase
            | Anchor_rect rect ->
                let x, y, width, height = Properties_popup.virtual_anchor_rect rect in
                let target =
                  Anchor {side = `below; source = Rect {x; y; width; height};
                    align = `start; offset = 0.; align_offset = 0.}
                in
                Ui_components.with_props
                  [Ui_components.Prop.font_size "14px";
                   Ui_components.Prop.line_height "20px";
                   Ui_components.card_shadow]
                (popover ~key:"prop-pop" ~target
                  ~padding:0 ~border_width:1 ~corner_radius:6
                  ~background:"hsl(var(--popover))"
                  ~foreground:"hsl(var(--popover-foreground))"
                  ~border_color:"hsl(var(--border))"
                  ~style_class:"ui__popover-content"
                  ~data_attrs:[ ("role", "dialog") ]
                  ~transition:Ui_components.popover_transition
                  ~on_dismiss:(fun _ -> close ())
                  [ box ~key:"prop-body"
                      ~style_class:"ls-property-dialog"
                      [ dialog_content ~compact_width:232 ~phase d ]
                  ])
            | Centered ->
                (* Master property picker has no dialog title chrome —
                   only the search placeholder carries "Add or change
                   property". A ~text header was LUI-only and showed up
                   in ctrl+alt+p / type-chooser / number flows. Same
                   root cause as G4 shortcut checks p-t / p-d / p-p / p-i. *)
                Ui_components.dialog
                  ~style_class:"ls-property-dialog"
                  ~on_dismiss:(fun _ -> close ())
                  [ Ui_parts.int_prop Lui_protocol.MaxWidth
                      ~value:(reactive (fun p -> if asset_phase p then 656 else if date_phase p then 564 else 520) phase)
                      (Ui_parts.int_prop Lui_protocol.MinWidth
                         ~value:(reactive (fun p -> if date_phase p then 564 else 340) phase)
                         (Ui_parts.int_prop Lui_protocol.PaddingValue
                            ~value:(reactive (fun p -> if date_phase p then 0 else 8) phase)
                            (card [ dialog_content ~phase d ])))
                  ]))
     (Signal.value s)))

let view = host ~in_dialog:false
let dialog_host_view = host ~in_dialog:true

(* ---------- open ---------- *)

(* a second open replaces the dialog — cljs treats it as the single
   active modal *)
let open_at ?(on_close = fun () -> ()) ~remove ~phase placement target =
  (* a second open replaces every popup — cljs treats it as the single
     active modal *)
  S.close_overlays ();
  S.close_all_view_overlays ();
  close ();
  let d = { d_target = target; d_remove = remove; d_placement = placement
          ; d_phase = phase; d_phase_sig = None; d_flush_time = (fun () -> ()) } in
  current := Some d;
  current_on_close := on_close;
  publish (Some d)

let open_dialog ?on_close ?(remove = false) ?(phase = Prop_select) target =
  open_at ?on_close ~remove ~phase Centered target

(* Trigger-owned dialogs render outside their button row and anchor to
   this accessibility identifier, so panel reconciliation cannot unmount
   the dialog together with the button row. *)
let trigger ~key ?margin_left ?(hosted_in_dialog = false) ~remove ~target make_button : t =
 Lui_elements.scoped (fun context ->
  let placement = if hosted_in_dialog then Dialog_trigger key else Trigger key in
  Hashtbl.replace live_triggers key
    (1 + Option.value ~default:0 (Hashtbl.find_opt live_triggers key));
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    (match Hashtbl.find_opt live_triggers key with
     | Some count when count > 1 -> Hashtbl.replace live_triggers key (count - 1)
     | _ -> Hashtbl.remove live_triggers key);
    match !current with
    | Some d when d.d_placement = placement ->
        (* Properties panels refresh asynchronously and can replace the
           trigger while a picker is still in its first flush. The dialog
           itself is mounted separately, so keep it alive when a trigger with
           the same semantic key reappears; close only when no instance
           survives reconciliation (navigation, collapse, removal). *)
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               match !current with
               | Some active when active == d ->
                   if not (Hashtbl.mem live_triggers key) then close ()
               | _ -> ())
             0)
    | _ -> ());
  (button_group ~key ~gap:0 ?margin_left ~background:"transparent"
     ~accessibility_identifier:key
     ~border_width:0 ~corner_radius:0
     [ make_button (fun () -> match !current with
         | Some d when d.d_placement = placement -> close ()
         | _ -> match target () with
           | Some target -> open_at ~remove ~phase:Prop_select placement target
           | None -> ())
     ]))

(* anchored-open helper for click triggers: measure the element and
   open the popover at its bottom-left (base-ui align=start). On
   backends with async measurement (the native host) the first rect is
   still
   pending, so retry a few ticks rather than anchoring at 0,0 — and if
   the rect never lands fall back to the unanchored centered card
   instead of pinning the dialog to the corner. *)
let open_for_anchor_el ?on_close ?(remove = false) ?(phase = Prop_select)
    (anchor : Ui_services.el) target =
  retire_open ();
  let ticket = Ui_effect.issue open_requests in
  Ui_services.with_measured_rects
    ~is_current:(fun () ->
      Ui_effect.is_current open_requests ticket && anchor.Ui_services.connected ())
    ~pending:anchor.Ui_services.rect_pending
    (fun () ->
      let x, y, w, h = anchor.Ui_services.rect () in
      if x <> 0. || y <> 0. || w <> 0. || h <> 0. then
        open_at ?on_close ~remove ~phase (Anchor_rect (x,y,w,h)) target
      else open_dialog ?on_close ~remove ~phase target)

(* ---------- triggers ---------- *)

(* block uuid the command applies to: editing block > selected block >
   current page *)
let current_target () : target option =
  match Editor_state.editing_uuid () with
  | Some u ->
      Some { uuid = u; uuids = []; db_id = None; is_tag = false
           ; title = "" }
  | None -> (
      match Editor_actions.selected_uuids () with
      | u :: _ as us ->
          Some { uuid = u; uuids = us; db_id = None; is_tag = false
               ; title = "" }
      | [] -> (
          match !Runtime.current_page with
          | Some p ->
              let uuid = Option.value ~default:"" p.Model.page_uuid in
              if uuid = "" then None
              else
                Some
                  { uuid; uuids = []; db_id = p.Model.page_db_id
                  ; is_tag = p.Model.page_is_tag; title = p.Model.page_title
                  }
          | None -> None))

(* Measure through the per-request DOM task instead of the element's
   fire-and-poll rect cache. A dialog that closes before completion can
   otherwise leave an unconsumed pre-scroll rect for the next opening. *)
let measure_anchor id ~ok ~fallback =
  ignore
    (Ui_task.catch
       (Ui_task.bind
          (Ui_services.dom_measure_rect id)
          (fun ((rx, ry, rw, rh) as rect) ->
            if rx <> 0. || ry <> 0. || rw <> 0. || rh <> 0. then ok rect
            else fallback ();
            Ui_task.resolve ()))
       (fun error ->
         Ui_services.log_error ("property block measurement failed", error);
         fallback ();
         Ui_task.resolve ()))

let open_for_block_with_property ?context_revision ?scope ?view_parent ?on_close
    ?(placement=Centered) ~uuids uuid ~ident =
  retire_open ();
  let revision = Option.map (fun read -> (read () : int option)) context_revision in
  if revision = Some None then () else
  let ticket = Ui_effect.issue open_requests in
  let parent_scope = match scope with Some _ -> scope | None -> !open_scope in
  let scope = match parent_scope with
    | Some parent -> Signal.child_scope "property-open" parent
    | None -> Signal.scope "property-open"
  in
  pending_open := Some scope;
  let repo = Runtime.repo () in
  let route = Runtime.route () in
  let load_gen = !Runtime.load_gen in
  let overlay_gen = !S.overlay_generation in
  let page_target () = Option.map (fun p -> p.Model.page_uuid, p.Model.page_db_id)
      !Runtime.current_page in
  let page = page_target () in
  let selection = Editor_state.selection_state () in
  let editing_target (st : Editor_state.t) =
    Option.map (fun (e : Editor_state.editing) -> e.uuid, e.scope) st.editing
  in
  let selection_valid (st : Editor_state.t) =
    Editor_state.String_set.equal selection.selected st.selected
    && selection.selection_scope = st.selection_scope
    && editing_target selection = editing_target st
  in
  let checks = ref [] in
  let watch signal read valid =
    checks := (fun () -> not (Signal.signal_is_disposed signal)
      && valid (read ())) :: !checks;
    ignore (Signal.own scope (Signal.subscribe ~emit_initial:false signal
      (fun v -> if not (valid v) then retire_open ())))
  in
  if Editor_state.ready () then
    watch (Editor_state.signal ()) Editor_state.selection_state selection_valid;
  (match view_parent with
   | None -> ()
   | Some source ->
       let parent : string option = Signal.get source in
       watch source (fun () -> Signal.get source) (( = ) parent));
  (match !Popups_state.active with
   | None -> ()
   | Some t ->
       let before = Popups_state.get t in
       let valid (v : Popups_state.view) =
         (v.ac = None || v.ac == before.ac)
         && (v.cm = None || v.cm == before.cm)
         && (v.pv = None || v.pv == before.pv)
       in
       watch (Signal.value t.vs) (fun () -> Popups_state.get t) valid);
  (match !Cmdk_state.latest_t with
   | None -> ()
   | Some t ->
       let was_open = ref (Cmdk_state.get t).open_ in
       let valid (v : Cmdk_state.view) = not v.open_ || !was_open in
       checks := (fun () -> valid (Cmdk_state.get t)) :: !checks;
       ignore (Signal.own scope
         (Signal.subscribe ~emit_initial:false (Signal.value t.vs) (fun v ->
            if not (valid v) then retire_open ();
            was_open := v.open_))));
  if Dialogs_state.ready () then (
    let before = Dialogs_state.value () in
    watch (Dialogs_state.signal ()) Dialogs_state.value
      (fun v -> not (Dialogs_state.has_layer v) || v == before));
  let valid () =
    Ui_effect.is_current open_requests ticket && Ui_effect.alive scope
    && Runtime.repo () = repo && Runtime.route () = route
    && !Runtime.load_gen = load_gen && !S.overlay_generation = overlay_gen
    && page_target () = page
    && selection_valid (Editor_state.selection_state ())
    && List.for_all (fun check -> check ()) !checks
    && Option.map (fun read -> read ()) context_revision = revision
  in
  let finish () =
    if Ui_effect.is_current open_requests ticket then retire_open ()
  in
  (* Bare entity-by-ident lacks property/closed-values; the property-page
     configure path already merges D.closed_values — do the same so
     status/priority shortcuts list every closed choice on a clean graph
     instead of falling through to property_values (default Todo only /
     empty priority). *)
  let lookup = Js.Promise.catch (fun error -> Js.Promise.resolve (Error error))
    (let* prop = D.entity (W.List [ W.Keyword "db/ident"; W.Keyword ident ]) in
     let* closed = D.closed_values (W.Keyword ident) in
     Js.Promise.resolve (Ok (prop, closed)))
  in
  (* cljs :editor/new-property {:property-key _} anchors at the block;
     Centered would show the "Add or change property" dialog title. *)
  let open_value target p =
    let open_now placement =
      finish ();
      open_at ?on_close ~remove:false ~phase:(Value_edit p) placement target
    in
    match placement with
    | Centered -> (
        match
          Ui_services.dom_query
            (".ls-block[data-blockid='" ^ uuid ^ "']")
        with
        | Some _ ->
            let anchor_id =
              match Editor_state.editing () with
              | Some e when e.Editor_state.uuid = uuid -> "editor-edit-block-" ^ uuid
              | _ -> Editor_state.row_id ~scope:(Editor_actions.scope_of_uuid uuid) uuid
            in
            measure_anchor anchor_id
              ~ok:(fun (rx, ry, rw, rh) ->
                (* Prefer the whole invocation block while either side leaves
                   usable collision-free space. Only when the block consumes the
                   viewport does that anchor collapse the picker; then fall back
                   to its final text line so the picker remains usable. *)
                let collision_padding = 8. in
                let collision_free_height =
                  Float.max (ry -. collision_padding)
                    (Ui_services.dom_viewport_height () -. (ry +. rh) -. collision_padding)
                in
                let edge_height = Float.min rh 24. in
                let rect =
                  if collision_free_height < 120. && rh > edge_height then
                    (rx, ry +. rh -. edge_height, rw, edge_height)
                  else
                    (rx, ry, rw, rh)
                in
                if valid () then open_now (Anchor_rect rect))
              ~fallback:(fun () -> if valid () then open_now Centered)
        | None -> open_now Centered)
    | other -> open_now other
  in
  ignore (let* result = lookup in
    let active = valid () in
    (match result with
     | Ok (prop, closed) when active ->
         (match D.untag prop with
          | W.Map fields ->
              let p =
                W.Map
                  ((W.Keyword "property/closed-values", closed) :: fields)
              in
              open_value
                { uuid; uuids; db_id = None; is_tag = false; title = "" }
                p
          | _ -> finish ())
     | Error error when active ->
         Ui_services.log_error ("property lookup failed", error);
         finish ()
     | _ -> finish ());
    Js.Promise.resolve ())

(* Measure the editor wrapper before focus moves into the picker. The
   input itself is a one-pixel IME target at the caret. *)
let open_picker (target : target) =
  let session = match Editor_state.editing () with
    | Some e when e.uuid = target.uuid -> Some e.epoch
    | _ -> None in
  let still_editing () = match session, Editor_state.editing () with
    | Some epoch, Some e -> e.epoch == epoch
    | _ -> false in
  let id = if Option.is_some session then "editor-edit-block-" ^ target.uuid
    else Editor_state.row_id ~scope:(Editor_actions.scope_of_uuid target.uuid) target.uuid in
  match Ui_services.dom_by_id id with
  | None -> open_dialog target
  | Some _ ->
      retire_open ();
      let ticket = Ui_effect.issue open_requests in
      let context = (Runtime.model ()).Model.context_revision in
      let show placement =
        if Ui_effect.is_current open_requests ticket
           && (Runtime.model ()).Model.context_revision = context
           && (Option.is_none session || still_editing ()) then
          let on_close () =
            if still_editing () then
              Editor_sink.focus_input target.uuid
          in
          open_at ~on_close ~remove:false ~phase:Prop_select placement target
      in
      measure_anchor id
        ~ok:(fun rect -> show (Anchor_rect rect))
        ~fallback:(fun () -> show Centered)

let open_for_block uuid =
  open_picker { uuid; uuids = []; db_id = None; is_tag = false; title = "" }

let open_for_current () =
  Option.iter open_picker (current_target ())
