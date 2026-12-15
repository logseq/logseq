(* Read-only page-history dialog. The worker reconstructs historical DB
   values in memory; this view only lists versions and renders their trees. *)

open Promise_ext
open Lui_elements

module U = I18n

type target =
  { page_uuid : string
  ; page_title : string
  }

type version =
  { version_t : int
  ; created_at : float
  }

type versions_state =
  | Versions_loading
  | Versions_error
  | Versions_ready of version list

type detail_state =
  | Detail_empty
  | Detail_loading of int
  | Detail_error
  | Detail_ready of int * Model.block list

let current_target : target option ref = ref None

let open_dialog ~page_uuid ~page_title =
  current_target := Some { page_uuid; page_title };
  Dialogs_state.open_ "page-history"

let close_dialog () = Dialogs_state.close_named "page-history"

let int_of_wire = function
  | Wire.Int n -> Some n
  | Wire.Int64 n -> Some (Int64.to_int n)
  | Wire.Float n -> Some (int_of_float n)
  | _ -> None

let float_of_wire = function
  | Wire.Int n -> Some (float_of_int n)
  | Wire.Int64 n -> Some (Int64.to_float n)
  | Wire.Float n -> Some n
  | _ -> None

let versions_of_wire w =
  match w with
  | Wire.Array rows ->
      List.filter_map
        (fun row ->
          match int_of_wire (Option.value (Wire.get row "t") ~default:Wire.Nil) with
          | Some version_t ->
              Some
                { version_t
                ; created_at =
                    Option.value
                      (float_of_wire (Option.value (Wire.get row "created-at") ~default:Wire.Nil))
                      ~default:0.
                }
          | None -> None)
        rows
  | _ -> []

let wire_args repo uuid extra =
  [ Wire.String repo; Wire.Uuid uuid ] @ extra

let fetch_versions target =
  let* w =
    Runtime.invoke "thread-api/list-page-history"
      (wire_args (Runtime.repo ()) target.page_uuid
         [ Wire.Nil; Wire.Int 100 ])
  in
  Js.Promise.resolve (versions_of_wire w)

let fetch_version target version =
  let* w =
    Runtime.invoke "thread-api/get-page-history-version"
      (wire_args (Runtime.repo ()) target.page_uuid [ Wire.Int version ])
  in
  match Wire.get w "tree" with
  | Some tree -> Js.Promise.resolve (Decode.blocks_of_wire tree)
  | None -> Js.Promise.reject (Invalid_argument "missing history tree")

let version_label v =
  let date = if v.created_at > 0. then Platform.fmt_time v.created_at else "" in
  if date = "" then U.tf "page.history/version" [ string_of_int v.version_t ]
  else U.tf "page.history/version" [ string_of_int v.version_t ] ^ {js| · |js} ^ date

let rec history_block depth index (b : Model.block) : t =
  let uuid = Option.value b.Model.block_uuid ~default:("row-" ^ string_of_int depth ^ "-" ^ string_of_int index) in
  column ~key:("hb-" ^ uuid ^ "-" ^ string_of_int index) ~min_width:0
    [ row ~key:("hbr-" ^ uuid) ~cross:`start ~gap:8 ~min_width:0
        [ text ~key:("hbb-" ^ uuid) ~foreground:"hsl(var(--muted-foreground))" ~font_size:"8px" ~value:{js|●|js} []
        ; column ~key:("hbc-" ^ uuid) ~grow:1. ~min_width:0
            (Render.title_block ~self:uuid ~editable:false ~resolved:b.Model.block_title b) ]
    ; (match b.Model.block_children with
       | [] -> Logseq_el.nothing
       | children ->
           column ~key:("hbs-" ^ uuid) ~margin_left:18 ~min_width:0
             (List.mapi (history_block (depth + 1)) children)) ]

let detail_view detail =
  match detail with
  | Detail_empty -> column ~key:"ph-detail-empty" []
  | Detail_loading _ ->
      column ~key:"ph-detail-loading" ~padding:16
        [ text ~key:"ph-loading" ~foreground:"hsl(var(--muted-foreground))" ~value:(U.t "ui/loading") [] ]
  | Detail_error ->
      column ~key:"ph-detail-error" ~padding:16
        [ text ~key:"ph-error" ~foreground:"hsl(var(--destructive))" ~value:(U.t "page.history/load-error") [] ]
  | Detail_ready (_, blocks) ->
      column ~key:"ph-blocks" ~gap:0 ~padding_vertical:8
        (List.mapi (history_block 0) blocks)

let body (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  match !current_target with
  | None -> column ~key:"ph-no-target" []
  | Some target ->
      let versions = Signal.state ctx.Lui_ui.ui_scheduler Versions_loading in
      let selected = Signal.state ctx.Lui_ui.ui_scheduler None in
      let detail = Signal.state ctx.Lui_ui.ui_scheduler Detail_empty in
      let alive = ref true in
      Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> alive := false);
      let load_version v =
        Runtime.signal_set selected (Some v.version_t);
        Runtime.signal_set detail (Detail_loading v.version_t);
        ignore
          ((let* blocks = fetch_version target v.version_t in
            if !alive && Runtime.signal_get selected = Some v.version_t then
              Runtime.signal_set detail (Detail_ready (v.version_t, blocks));
            Js.Promise.resolve ())
           |> Js.Promise.catch (fun _ ->
                  if !alive then Runtime.signal_set detail Detail_error;
                  Js.Promise.resolve ()))
      in
      ignore
        ((let* rows = fetch_versions target in
          if !alive then begin
            Runtime.signal_set versions (Versions_ready rows);
            match rows with
            | first :: _ -> load_version first
            | [] -> ()
          end;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ ->
                if !alive then Runtime.signal_set versions Versions_error;
                Js.Promise.resolve ()));
      column ~key:"page-history" ~gap:12 ~min_width:0
        [ row ~key:"ph-head" ~main:`space_between ~cross:`center
            [ column ~key:"ph-title" ~gap:2
                [ heading ~key:"ph-h" ~level:`h3 ~font_size:"1rem" ~font_weight:600
                    ~value:target.page_title []
                ; text ~key:"ph-readonly" ~font_size:"0.8125rem"
                    ~foreground:"hsl(var(--muted-foreground))"
                    ~value:(U.t "page.history/read-only") [] ] ]
        ; row ~key:"ph-main" ~gap:16 ~cross:`start ~min_width:0
            [ scroll ~key:"ph-versions-scroll" ~orientation:`vertical ~width:270 ~max_height:520
                [ reactive
                    (fun state ->
                      match state with
                      | Versions_loading ->
                          text ~key:"ph-vloading" ~foreground:"hsl(var(--muted-foreground))"
                            ~value:(U.t "ui/loading") []
                      | Versions_error ->
                          text ~key:"ph-verror" ~foreground:"hsl(var(--destructive))"
                            ~value:(U.t "page.history/load-error") []
                      | Versions_ready [] ->
                          text ~key:"ph-vempty" ~foreground:"hsl(var(--muted-foreground))"
                            ~value:(U.t "page.history/no-versions") []
                      | Versions_ready rows ->
                          column ~key:"ph-vlist" ~gap:2
                            (List.map
                               (fun v ->
                                 reactive
                                   (fun current ->
                                     Ui_components.button ~key:("phv-" ^ string_of_int v.version_t)
                                       ~size:`sm
                                       ~variant:(if current = Some v.version_t then `secondary else `ghost)
                                       ~text:(version_label v)
                                       ~on_press:(fun _ -> load_version v) [])
                                   (Signal.value selected))
                               rows))
                    (Signal.value versions) ]
            ; scroll ~key:"ph-detail-scroll" ~orientation:`vertical ~grow:1. ~min_width:0 ~max_height:520
                [ reactive detail_view (Signal.value detail) ] ] ])
