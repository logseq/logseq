(* Custom queries — the query source lives on the hidden
   logseq.property/query value block of a logseq.class/Query-tagged
   block (cljs db-model); this builds the [:query spec] resource,
   decodes rows, and implements the query source editor. *)

module D = Logseq_el
module V = Views_state
module W = Wire
module Wr = Views_wire
module I = I18n
module Db = Views_db
module M = Model

type qsrc =
  | QBlank
  | QDsl of string
  | QDatalog of W.t

let attach_function_owner scope inst ~on_last_dispose refresh =
  Option.iter (fun state ->
    state.V.refreshers := refresh :: !(state.V.refreshers);
    Signal.on_dispose scope (fun () ->
      state.V.refreshers := List.filter (fun f -> f != refresh) !(state.V.refreshers);
      if !(state.V.refreshers) = [] then on_last_dispose ()))
    inst.V.query_functions

let publish_functions inst results =
  Option.iter (fun state ->
    if Hashtbl.length state.V.expressions > 0 then begin
      let results = Option.value results ~default:W.Nil in
      if Runtime.signal_get state.V.results <> results then begin
        Signal.set state.V.results results;
        Runtime.flush ()
      end
    end) inst.V.query_functions

let add_function_spec inst pairs =
  match inst.V.query_functions with
  | Some state when Hashtbl.length state.V.expressions > 0 ->
      let expressions =
        Hashtbl.to_seq_keys state.V.expressions |> List.of_seq |> List.sort String.compare
      in
      (W.kw "function-macros", W.Array (List.map (fun s -> W.String s) expressions)) :: pairs
  | _ -> pairs

let today_day () =
  let d = Js.Date.fromFloat (Js.Date.now ()) in
  (int_of_float (Js.Date.getFullYear d) * 10000)
  + ((int_of_float (Js.Date.getMonth d) + 1) * 100)
  + int_of_float (Js.Date.getDate d)

let sanitize_dsl source =
  let n = String.length source in
  let wrapped left right = n >= 2 && source.[0] = left && source.[n - 1] = right in
  if n = 0 || wrapped '(' ')' || wrapped '"' '"'
     || (n >= 4 && String.sub source 0 2 = "[[" && String.sub source (n - 2) 2 = "]]")
     || (n >= 2 && String.sub source 0 2 = "[?")
  then source
  else Edn.to_string (W.String source)

let parse_src (s : string) : qsrc =
  let t = String.trim s in
  if t = "" || t = "(and)" || t = "(and )" then QBlank
  else if t.[0] = '{' then (
    match Edn.parse t with
    | W.Map _ as m -> QDatalog m
    | _ -> QDsl t)
  else QDsl (sanitize_dsl t)

(* Incomplete source is a query-local error while the user is editing. *)
let parse_src_result src =
  try Ok (parse_src src) with Edn.Parse_error message -> Error message

(* -- [:query spec] construction — only the worker-allowed keys -- *)

let common_pairs ?page_title ?(built_in=false) ?(remove_block_children=true) block_uuid =
  let page_title =
    match page_title, !Runtime.current_page with
    | Some title, _ -> [ (W.kw "current-page-title", W.String title) ]
    | None, Some p -> [ (W.kw "current-page-title", W.String p.M.page_title) ]
    | _ -> []
  in
  [ (W.kw "today-day", W.Int (today_day ()))
  ; (W.kw "remove-block-children?", W.Bool remove_block_children)
  ]
  @ (if built_in then [] else [(W.kw "current-block-uuid", W.Uuid block_uuid)])
  @ page_title

(* cljs custom-query*: a keyword :view/:result-transform resolves through
   config.edn :query/views / :query/result-transforms; a literal form is
   used as-is. cfg is the repo config map (empty when not needed). *)
let edn_spec_value cfg section (v : W.t) : W.t option =
  match v with
  | W.Keyword k -> (
      match W.get cfg section with
      | Some m -> (
          match W.get m k with Some resolved -> Some resolved | None -> None)
      | None -> None)
  | _ -> Some v

let needs_config = function
  | QDatalog m -> (
      (match W.get m "view" with Some (W.Keyword _) -> true | _ -> false)
      ||
      match W.get m "result-transform" with
      | Some (W.Keyword _) -> true
      | _ -> false)
  | _ -> false

let spec_of ?page_title ?(built_in=false) cfg block_uuid = function
  | QDsl s ->
      Ok
        (W.Map
           ([ (W.kw "kind", W.Keyword "dsl"); (W.kw "query", W.String s) ]
           @ common_pairs ?page_title ~built_in block_uuid))
  | QDatalog m -> (
      match W.get m "query" with
      | Some (W.Array ((W.Keyword "find" | W.Symbol "find") :: _) as q) ->
          let remove_block_children =
            match W.get m "remove-block-children?" with
            | Some (W.Bool false | W.Nil) -> false
            | _ -> true
          in
          let pairs =
            [ (W.kw "kind", W.Keyword "datalog"); (W.kw "query", q) ]
            @ common_pairs ?page_title ~built_in ~remove_block_children block_uuid
          in
          let pairs =
            match W.get m "inputs" with
            | Some v -> pairs @ [ (W.kw "inputs", v) ]
            | None -> pairs
          in
          let pairs =
            match W.get m "rules" with
            | Some v -> pairs @ [ (W.kw "rules", v) ]
            | None -> pairs
          in
          let declaration key =
            match W.get m key with
            | Some (W.Nil | W.Bool false) -> None
            | value -> value
          in
          let transform = declaration "result-transform" in
          (* keyword transform that config.edn cannot resolve is an error
             in cljs ("Missing query result transform") *)
          let rt =
            match transform with
            | Some v ->
                Option.map
                  (fun resolved ->
                    ( W.kw "result-transform-edn"
                    , W.String (Edn.to_string resolved) ))
                  (edn_spec_value cfg "query/result-transforms" v)
            | None -> None
          in
          (match transform, rt with
           | Some _, None -> Error "Missing query result transform"
           | _ ->
               let pairs =
                 match rt with Some p -> pairs @ [ p ] | None -> pairs
               in
               let pairs =
                 match declaration "view" with
                 | Some v -> (
                     match edn_spec_value cfg "query/views" v with
                     | Some resolved ->
                         pairs
                         @ [ ( W.kw "view-edn"
                             , W.String (Edn.to_string resolved) ) ]
                     | None -> pairs)
                 | None -> pairs
               in
               Ok (W.Map pairs))
      | _ -> Error "invalid query")
  | QBlank -> Error "invalid query"

(* -- run the query resource, decode rows into inst -- *)

let query_error message (s : V.vstate) =
  { s with V.query_error = Some message; query_rows = [];
    query_scalar_rows = []; query_view = None;
    data = Wr.VEmpty; items_count = 0; query_idents = [] }

let set_query_error inst message =
  publish_functions inst None;
  V.update inst (query_error message)

let error_message error =
  match Option.bind (W.get error "data") (fun data -> W.get data "error") with
  | Some (W.Keyword "query/timeout") -> Some (I.t "query/timeout")
  | _ -> W.map_get_string error "message"

let decode_state (v : W.t) (s : V.vstate) =
  match W.get v "error" with
  | Some e -> query_error (Option.get (error_message e)) s
  | None -> (
      let items =
        match W.get v "rows" with
        | Some w -> W.elems w
        | None -> W.elems v
      in
      let uuids =
        List.filter_map (function W.Uuid uuid -> Some uuid | _ -> None) items in
      let query_view =
        match W.map_get_string v "view-error" with
        | Some message -> Some (Error message)
        | None -> Option.map (fun view -> Ok view) (W.get v "view")
      in
      if items <> [] && List.length uuids = List.length items then
            { s with
              V.query_error = None
            ; query_rows = uuids
            ; query_scalar_rows = []
            ; query_view
            }
      else
            { s with
              V.query_error = None
            ; query_rows = []
            ; query_scalar_rows = items
            ; query_view
            ; data = Wr.VEmpty
            ; items_count = 0
            ; query_idents = []
            })

let decode_result inst v = V.update inst (decode_state v)

(* uuids inside the :view hiccup hydrate to titles via inst blocks *)
let collect_uuids view acc =
  let rec collect acc = function
    | W.Uuid u -> u :: acc
    | W.Array xs | W.List xs | W.Set xs -> List.fold_left collect acc xs
    | W.Map kvs ->
        List.fold_left (fun a (k, v) -> collect (collect a k) v) acc kvs
    | _ -> acc
  in
  match view with
  | Some (Ok value) -> collect acc value
  | None | Some (Error _) -> acc

let run ?page_title ?(built_in=false) ?(resume = fun f -> f ()) ?source inst f =
  match inst.V.kind with
  | V.KQuery { block_uuid } -> (
      if built_in then V.clear_resource_watch inst else V.clear_catalog_watch inst;
      let state = V.get inst in
      let src = Option.value source ~default:state.V.qsrc in
      let page_title =
        match page_title with
        | Some _ -> page_title
        | None ->
            (match inst.V.query_host_page_title with
             | Some _ as title -> title
             | None -> state.V.query_page_title)
      in
      let gen = V.new_fetch inst in
      let finish ?results update =
        resume (fun () ->
          if V.fetch_fresh inst gen then begin
            publish_functions inst results;
            f update
          end)
      in
      let fail () = finish (query_error "") in
      match parse_src_result src with
      | Error message -> finish (query_error message)
      | Ok QBlank ->
          finish (fun s ->
              { s with
                V.query_error = None
              ; query_rows = []
              ; query_scalar_rows = []
              ; query_view = None
              ; data = Wr.VEmpty
              ; items_count = 0
              ; query_idents = []
              })
      | Ok src_kind ->
          let run_with_cfg cfg =
            if not (V.fetch_fresh inst gen) then ()
            else match spec_of ?page_title ~built_in cfg block_uuid src_kind with
            | Error msg -> finish (query_error msg)
            | Ok (W.Map pairs) ->
                let spec = W.Map (add_function_spec inst pairs) in
                let key = Db.key_query spec in
                Db.snapshots
                  ~on_error:fail
                  ~f:(fun snap ->
                    if V.fetch_fresh inst gen then
                      match Db.snapshot_value snap key with
                      | Some v ->
                          (* The query snapshot supplies membership dependencies in
                             place of a view catalog. Row watches alone miss new hits. *)
                          let keys, watch_all = Wr.snapshot_slot_watch snap key in
                          (* A transform can filter on attributes outside the query clauses. *)
                          let all = watch_all || Option.is_some (W.get spec "result-transform-edn") in
                          if built_in then V.set_resource_watch inst keys (all || W.get v "error" <> None)
                          else if keys <> [] && W.get v "error" = None then begin
                            let entity uuid = W.Array [W.kw "entity"; W.Uuid uuid] in
                            let keys = Hashtbl.fold (fun uuid _ acc -> entity uuid :: acc)
                              state.V.ref_titles (entity block_uuid :: keys) in
                            let keys = if state.V.query_block_uuid = "" then keys
                              else entity state.V.query_block_uuid :: keys in
                            V.set_catalog_watch inst keys all
                          end;
                          finish ?results:(W.get v "function-macros") (decode_state v)
                      | None -> finish (query_error (I.t "query/error")))
                  [ Db.resource_query spec ]
            | Ok _ -> assert false
          in
          if needs_config src_kind then
            Sdk_config.read_config (Runtime.repo ())
            |> Js.Promise.then_ (fun cfg ->
                   resume (fun () -> run_with_cfg cfg);
                   Js.Promise.resolve ())
            |> Db.catch_quiet ~on_error:fail
            |> ignore
          else run_with_cfg (W.Map []))
  | _ -> f Fun.id

(* Query source belongs to the property reference. Its storage parent can
   differ from the block that runs the query. *)
let query_value_block (b : W.t) : W.t option =
  match W.get b "logseq.property/query" with
  | Some (W.Map _ as source) when W.map_get_uuid source "block/uuid" <> None ->
      Some source
  | _ -> None

let query_block_selector =
  {|[* {:block/page [:block/title]}
       {:block/tags [:db/ident]}
       {:logseq.property/query [:block/uuid :block/title :logseq.property.node/display-type
                                {:block/refs [:block/uuid :block/title]}]}
       {:logseq.property.view/type [:db/ident]}
       :logseq.property.view/feature-type
       {:logseq.property.table/pinned-columns [:db/ident]}
       {:logseq.property.view/group-by-property [:db/ident]}
       {:logseq.property.view/sort-groups-by-property [:db/ident]}
       {:logseq.property.view/gallery-display-properties [:db/ident]}
       :logseq.property.view/gallery-asset-property-ident
       :logseq.property.view/gallery-card-size]|}

let has_results_owner inst =
  Option.exists (fun state -> !(state.V.refreshers) <> []) inst.V.query_functions

let refresh_block inst f =
  match inst.V.kind with
  | V.KQuery { block_uuid } ->
      let gen = V.new_fetch inst in
      Db.pull_many query_block_selector [ block_uuid ]
        ~on_error:(fun () ->
          if V.fetch_fresh inst gen then begin
            set_query_error inst "";
            V.update inst (fun s -> { s with V.loading = false })
          end)
        (fun ents ->
          if not (V.fetch_fresh inst gen) then ()
          else begin
          (match ents with
           | b :: _ ->
               let owner = Decode.block_of_wire b in
               let query_has_settings =
                 owner.Model.block_uuid = Some block_uuid
                 && List.mem "logseq.class/Query" owner.Model.block_tag_idents
               in
               (* A folded query can open settings before the first pull.
                  Preserve local edits only after loading the initial source. *)
               let current = V.get inst in
               let source stored =
                 if !(inst.V.pending_query_source) <> None
                    || (current.V.query_has_settings && current.V.query_editor_open)
                 then current.V.qsrc else stored in
               (match query_value_block b with
                | Some vb ->
                    let qsrc = source (Option.value (W.map_get_string vb "block/title") ~default:"") in
                    (* id-refs in the stored source resolve through the
                       value block's block/refs — collect uuid -> title
                       so clause chips can show titles (cljs page-title) *)
                    let ref_titles = Hashtbl.create 8 in
                    (match W.get vb "block/refs" with
                     | Some (W.Array xs) | Some (W.List xs)
                     | Some (W.Set xs) ->
                         List.iter
                           (fun r ->
                             match
                               ( W.map_get_uuid r "block/uuid"
                               , W.map_get_string r "block/title" )
                             with
                             | Some u, Some t ->
                                 Hashtbl.replace ref_titles u t
                             | _ -> ())
                           xs
                     | _ -> ());
                    let is_advanced =
                      match W.get vb "logseq.property.node/display-type" with
                      | Some (W.Keyword "code" | W.String "code") -> true
                      | _ -> false
                    in
                    V.update inst (fun s ->
                        { s with
                          V.query_block_uuid =
                            Option.value (W.map_get_uuid vb "block/uuid")
                              ~default:""
                        ; query_page_title = owner.Model.block_page_name
                        ; qsrc
                        ; ref_titles
                        ; is_advanced
                        ; query_has_settings
                        })
                | None ->
                    V.update inst (fun s ->
                        { s with
                          V.query_block_uuid = ""
                        ; query_page_title = owner.Model.block_page_name
                        ; query_has_settings
                        ; qsrc = source ""
                        ; is_advanced = false
                        }));
               (match Wr.decode_view_ent b with
                | Some v -> V.update inst (fun s -> V.apply_view_entity s v)
                | None -> ())
           | [] ->
               V.update inst (fun s ->
                   { s with V.query_has_settings = false; query_page_title = None }));
          f ()
          end)
  | _ -> f ()

let watch_function context inst expression =
  let scope = context.Lui_ui.ui_scope in
  let state = Option.get inst.V.query_functions in
  let repo = Runtime.repo () in
  let count = Option.value (Hashtbl.find_opt state.V.expressions expression) ~default:0 in
  Hashtbl.replace state.V.expressions expression (count + 1);
  let refresh () =
    if Runtime.repo () = repo && Hashtbl.length state.V.expressions > 0 then
      match !(state.V.refreshers) with
      | refresh :: _ -> refresh ()
      | [] -> refresh_block inst (fun () -> run inst (fun _ -> ()))
  in
  let schedule_refresh () =
    if not !(state.V.refresh_pending) then begin
      state.V.refresh_pending := true;
      ignore (Js.Promise.(resolve () |> then_ (fun () ->
        state.V.refresh_pending := false;
        refresh ();
        resolve ())))
    end
  in
  let sync = Runtime.on_sync (fun _ ->
    if !(state.V.refreshers) = [] then schedule_refresh ()) in
  if count = 0 then schedule_refresh ();
  Signal.on_dispose scope (fun () ->
    Runtime.off_sync sync;
    match Hashtbl.find_opt state.V.expressions expression with
    | Some count when count > 1 -> Hashtbl.replace state.V.expressions expression (count - 1)
    | _ -> Hashtbl.remove state.V.expressions expression);
  Signal.value state.V.results

(* persist the raw source on the hidden value block — never on the
   tagged parent. The first refresh_block may still be in flight when
   the user commits, so the uuid is resolved through the parent's
   logseq.property/query ref on demand instead of guessed. *)
let save_src ?(after = fun () -> ()) ~advanced inst src =
  let current = V.current_context () in
  let repo = Runtime.repo () in
  let same_graph () = Runtime.repo () = repo in
  let save uuid =
    let open Promise_ext in
    ignore ((let* op = Outliner_ops.save_query_source ~advanced uuid src in
      Db.apply_ops ~current:same_graph [op] (fun () -> if current () then after ());
      Js.Promise.resolve ()) |> Db.catch_write ~current)
  in
  match inst.V.kind with
  | V.KQuery { block_uuid } ->
      let s = V.get inst in
      if s.V.query_block_uuid <> "" then
        save s.V.query_block_uuid
      else
        Db.pull_many "[{:logseq.property/query [:block/uuid]}]" [ block_uuid ]
          (fun ents ->
            if same_graph () then
            match ents with
            | b :: _ -> (
                match query_value_block b with
                | Some vb -> (
                    match W.map_get_uuid vb "block/uuid" with
                    | Some u ->
                        V.update inst (fun s ->
                            { s with V.query_block_uuid = u });
                        save u
                    | None -> ())
                | None -> ())
            | [] -> ())
  | _ -> ()

let cm_host ?(advanced = false) inst : Lui_elements.t =
  Lui_elements.scoped (fun ctx ->
    let cur =
      match parse_src_result (V.get inst).V.qsrc with
      | Ok (QDsl s) -> s
      | Ok (QDatalog _) | Error _ -> (V.get inst).V.qsrc
      | Ok QBlank -> ""
    in
    (* Evaluate live results on input and debounce writes to the value block. *)
    let repo = Runtime.repo () in
    let autosave = Ui_services.timers_debounce 300 in
    let pending_save = ref None in
    let flush_save () =
      match !pending_save with
      | Some src ->
          pending_save := None;
          if Runtime.repo () = repo then save_src ~advanced inst src
      | None -> ()
    in
    Signal.on_dispose ctx.Lui_ui.ui_scope flush_save;
    let refresh_and_save src =
      let src = String.trim src in
      pending_save := Some src;
      if has_results_owner inst then (V.ops ()).V.o_refresh_src inst src
      else V.update inst (fun s -> { s with V.qsrc = src });
      autosave flush_save
    in
    let native = Lui_ui.host ctx <> Lui_protocol.WebHost in
    let editor_id = "query-source-editor-" ^ (V.get inst).V.view_uuid in
    if native then
      Ui_services.dom_subscribe_document_event ~scope:ctx.Lui_ui.ui_scope
        ~capture:true "keydown" (fun ev ->
          match ev.Ui_services.key, ev.Ui_services.target with
          | Some "Escape", target ->
              (* Native unfocuses the textarea before the shared DOM
                 keydown runs, so the event target may already have
                 moved. This scoped listener only exists while the
                 editor is mounted; flushing its own pending save is
                 safe even when Escape is routed elsewhere. *)
              if Option.exists (fun target -> target.Ui_services.id () = editor_id) target then begin
                ev.Ui_services.prevent_default ();
                ev.Ui_services.stop_propagation ()
              end;
              flush_save ()
          | _ -> ());
    let on_event ~name ~value ~key =
      match name, value, key with
      | "input", Some src, _ -> refresh_and_save src
      | "key", _, Some "Escape" -> flush_save ()
      | _ -> ()
    in
    if advanced then
      Render_code.block ~self:(V.get inst).V.query_block_uuid ~lang:"clojure"
        ~native ~id:editor_id ~source_role:"query-code" ~on_event cur
    else if native then
      Ui_components.with_props
        [ Ui_components.Prop.font_family "var(--ls-font-family-code, monospace)"
        ; Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.line_height "1.5" ]
        (Lui_elements.textarea ~key:"cm" ~style_class:"CodeMirror"
           ~accessibility_identifier:editor_id ~grow:1. ~min_height:72
           ~padding:8 ~text:cur ~autofocus:true
           ~on_input:refresh_and_save [])
    else
      Logseq_codemirror.cm ~key:"cm" ~source_role:"query" ~value:cur
        ~style_class:"CodeMirror" ~on_event ())
