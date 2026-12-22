(* Webview-island plugin host — see
   docs/agent-guide/proposed/architecture/2026-12-04-webview-island-plugins.md.

   A webview plugin is a self-contained HTML/JS artifact running in a
   sandboxed iframe (web/Electron) or platform webview island (native,
   future). Its only host contact is the typed broker protocol over
   postMessage, in the same numeric op/payload encoding the QuickJS
   bridge uses. This module owns:

   - the registry of webview plugins (v1: built-in reference plugins
     served as static artifacts under /plugins/<id>/)
   - one broker session per plugin, opened with the manifest capabilities
   - request routing: fresh broker invocation per request, replies back
     through the transport
   - event fan-in for subscribed plugins (graph/theme/settings changed)

   Transport binding: the plugin artifact embeds its plugin id and sends
   a "ready" envelope on load; the host records the message source as the
   instance's transport target. Replies and events go only to that
   source, so a frame can never receive another plugin's traffic. *)


type instance = {
  id : string;
  name : string;
  entry : string;
  capabilities : Plugin_protocol.capability list;
  asset_types : Plugin_manifest.asset_type list;
  broker : Plugin_broker.t;
  session : Plugin_broker.session;
}

external post_message : Js.Json.t -> Js.Json.t -> string -> unit = "postMessage"
  [@@mel.send]

let instances : (string, instance) Hashtbl.t = Hashtbl.create 4

(* frame windows by plugin id. A cross-origin WindowProxy can never
   pass through an OCaml option anywhere — melange's some() reads a
   sentinel property off any object it wraps, which the browser blocks
   cross-origin — so windows live in a raw js array indexed by small
   integer handles; only handles and ids cross the OCaml boundary *)
let source_windows : Js.Json.t Js.Array.t = [%mel.raw "[]"]
let source_slots : (string, int) Hashtbl.t = Hashtbl.create 4

let bind_source id (source : Js.Json.t) =
  match Hashtbl.find_opt source_slots id with
  | Some slot -> Js.Array.unsafe_set source_windows slot source
  | None ->
      let slot = Js.Array.length source_windows in
      ignore (Js.Array.push ~value:source source_windows);
      Hashtbl.replace source_slots id slot

let unbind_source id = Hashtbl.remove source_slots id

(* strict object identity without touching any property — a cross-origin
   WindowProxy throws on any member access, so this must compile to a
   bare === comparison *)
let same_object : Js.Json.t -> Js.Json.t -> bool =
  [%mel.raw "function (a, b) { return a === b; }"]

let bound_source_matches id (source : Js.Json.t) =
  match Hashtbl.find_opt source_slots id with
  | None -> false
  | Some slot ->
      slot < Js.Array.length source_windows
      && same_object (Js.Array.unsafe_get source_windows slot) source

let envelope fields =
  Json.Object (("ns", Json.String "logseq-plugin") :: fields)

let send instance json =
  match Hashtbl.find_opt source_slots instance.id with
  | None -> ()
  | Some slot ->
      post_message
        (Js.Array.unsafe_get source_windows slot)
        (Sdk_json.to_js json) "*"

let send_event instance kind args =
  let name =
    match kind with
    | Plugin_protocol.Event_graph_changed -> "graph"
    | Event_theme_changed -> "theme"
    | Event_settings_changed -> "settings"
    | Event_key -> "key"
    | Event_network -> "network"
    | Event_link_hover -> "link-hover"
    | Event_db_changed -> "db"
    | Event_macro_render -> "macro-render"
    | Event_external_model -> "external-model"
  in
  send instance
    (envelope
       [ "type", Json.String "event"; "event", Json.String name; "args", args ])

(* fan-in for host events: plugin subscriptions live in the broker
   session; webview instances never carry quickjs callback slots, so the
   slot half of the subscription pair is ignored here *)
let fire_event kind args =
  Hashtbl.iter
    (fun _id instance ->
      let subscriptions = Plugin_broker.events instance.broker instance.session in
      if List.exists (fun (subscribed, _) -> subscribed = kind) subscriptions then
        send_event instance kind args)
    instances

let fire_graph_changed () = fire_event Plugin_protocol.Event_graph_changed (Json.Object [])

(* one broker invocation per request: editing context is captured fresh,
   so per-request staleness rules match the quickjs lifecycle. The
   invocation is retired as soon as the reply resolves — requests are
   independent, unlike quickjs's activation-scoped rounds *)
let serve instance ~id op payload =
  let reply ok value =
    send instance
      (envelope
         [ "type", Json.String "reply"
         ; "id", Json.Number (float_of_int id)
         ; "ok", Json.Bool ok
         ; "value", value ])
  in
  let decoded =
    if op = 45 then
      (* event subscriptions carry a quickjs callback slot in the
         engine-native encoding; the webview transport has no slots, so
         the bridge substitutes a placeholder identity — fan-in never
         invokes it, it only scopes which events reach this instance *)
      match payload with
      | Json.Array [| Json.String name; _ |] -> (
          match Plugin_protocol.event_kind_of_string name with
          | Ok kind ->
              Ok (Plugin_protocol.Subscribe_event (kind, Plugin_protocol.callback_id ~owner:0))
          | Error error -> Error error)
      | _ -> Error Plugin_protocol.Invalid_request
    else Plugin_protocol.decode_request ~operation:op payload
  in
  match decoded with
  | Error error -> reply false (Json.String (Plugin_protocol.error_name error))
  | Ok request -> (
      match Plugin_protocol.plugin_id instance.id with
      | Error _ -> reply false (Json.String "invalid-request")
      | Ok pid ->
          let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
          let invocation =
            Plugin_broker.begin_invocation ~reads ~writes instance.broker instance.session services
          in
          let task = Plugin_broker.dispatch instance.broker instance.session invocation request in
          ignore
            (Ui_task.bind task (fun result ->
               Plugin_broker.cancel instance.broker invocation;
               (match result with
                | Ok typed -> reply true (Plugin_protocol.reply_value typed)
                | Error error -> reply false (Json.String (Plugin_protocol.error_name error)));
               Ui_task.resolve ())))

(* incoming postMessage payloads: parse loosely, validate strictly. The
   plugin id inside the envelope must match a registered instance — the
   source check on "ready" then pins the transport for all later
   traffic. *)
let handle_incoming (data : Js.Json.t) (source : Js.Json.t) =
  match Sdk_json.of_js data with
  | Json.Object fields -> (
      let get_string key =
        match List.assoc_opt key fields with
        | Some (Json.String s) -> Some s
        | _ -> None
      in
      match get_string "ns", get_string "type" with
      | Some "logseq-plugin", Some "request" -> (
          match get_string "plugin" with
          | None -> ()
          | Some plugin -> (
              match Hashtbl.find_opt instances plugin with
              | None -> ()
              | Some instance when not (bound_source_matches plugin source) ->
                  (* the envelope claims a plugin id but did not come from
                     the frame that plugin bound on ready — drop it *)
                  ignore instance
              | Some instance -> (
                  let number key =
                    match List.assoc_opt key fields with
                    | Some (Json.Number n) when Float.is_finite n -> int_of_float n
                    | _ -> -1
                  in
                  let id = number "id" and op = number "op" in
                  let payload =
                    match List.assoc_opt "payload" fields with
                    | Some v -> v
                    | None -> Json.Null
                  in
                  if id >= 0 && op >= 0 then serve instance ~id op payload)))
      | _ -> ())
  | _ -> ()

(* the ready source must be the contentWindow of a host-rendered iframe
   whose src is this plugin's entry — otherwise any frame in the page
   could post a forged ready envelope, rebind the plugin's transport to
   itself and wipe its event subscriptions *)
let frame_owns_source : Js.Json.t -> string -> bool =
  [%mel.raw
    "function (source, entry) { var frames = document.querySelectorAll('iframe'); for (var i = 0; i < frames.length; i++) { if (frames[i].contentWindow === source) { var src = (frames[i].getAttribute('src') || '').split('?')[0]; return src === entry || src.slice(-(entry.length + 1)) === '/' + entry; } } return false; }"]

(* ready needs the raw event source — the frame window becomes the
   reply/event transport for that instance *)
let handle_ready (data : Js.Json.t) (source : Js.Json.t) =
  match Sdk_json.of_js data with
  | Json.Object fields -> (
      match
        ( List.assoc_opt "ns" fields
        , List.assoc_opt "type" fields
        , List.assoc_opt "plugin" fields )
      with
      | Some (Json.String "logseq-plugin"), Some (Json.String "ready"), Some (Json.String id) -> (
          match Hashtbl.find_opt instances id with
          | None -> ()
          | Some instance ->
              if frame_owns_source source instance.entry then begin
                (* a fresh frame is always a new subscription lifecycle:
                   the previous frame (if any) can never receive events
                   again, so release its subscriptions before the new one
                   subscribes — otherwise remounting collides with the
                   zombie registrations and the plugin errors out *)
                Plugin_broker.clear_events instance.broker instance.session;
                bind_source id source
              end)
      | _ -> ())
  | _ -> ()

(* ---------- registry ---------- *)

let register_builtin ~id ~name ~entry ?(asset_types = []) capabilities =
  match Plugin_protocol.plugin_id id with
  | Error _ -> invalid_arg ("webview plugin id: " ^ id)
  | Ok pid ->
      let broker = Plugin_broker.create () in
      let session = Plugin_broker.open_session broker pid capabilities in
      (* headless quickjs plugins end `registering` when activation
         finishes; a webview plugin has no activation round — its
         manifest is the registration, so the session leaves the
         registering phase immediately *)
      ignore (Plugin_broker.activate_commands broker session);
      Hashtbl.replace instances id
        { id; name; entry; capabilities; asset_types; broker; session }

let all () =
  Hashtbl.fold (fun _ instance acc -> instance :: acc) instances []
  |> List.sort (fun a b -> String.compare a.id b.id)

let find id = Hashtbl.find_opt instances id

(* ext -> owning plugin, driven purely by manifest declarations *)
let plugin_for_ext ext =
  Hashtbl.fold
    (fun _ instance acc ->
      match acc with
      | Some _ -> acc
      | None ->
          if List.exists (fun a -> a.Plugin_manifest.asset_ext = ext) instance.asset_types
          then Some instance
          else None)
    instances None

(* creation commands declared across all registered webview plugins:
   (plugin_id, ext, slash label, description) *)
let slash_asset_creators () =
  Hashtbl.fold
    (fun _ instance acc ->
      List.fold_left
        (fun acc a ->
          match a.Plugin_manifest.asset_slash with
          | Some slash -> (instance.id, a.Plugin_manifest.asset_ext, slash, a.asset_slash_desc) :: acc
          | None -> acc)
        acc instance.asset_types)
    instances []
  |> List.rev
let entry_url instance = instance.entry
let name instance = instance.name

(* close the transport when the view unmounts so a later mount rebinds
   cleanly through ready; the broker session survives — scene state is
   in assets, not the runtime *)
let detach id =
  match Hashtbl.find_opt instances id with
  | None -> ()
  | Some instance ->
      unbind_source id;
      (* a detached frame can never receive events again; release the
         subscriptions so a remount subscribes cleanly instead of being
         rejected as a duplicate *)
      Plugin_broker.clear_events instance.broker instance.session

(* ---------- web wiring ---------- *)

external add_window_listener : string -> (Js.Json.t -> unit) -> unit = "addEventListener"
  [@@mel.scope "window"]
external event_data : Js.Json.t -> Js.Json.t = "data" [@@mel.get]
external event_source : Js.Json.t -> Js.Json.t = "source" [@@mel.get]

let is_ready_envelope data =
  match Sdk_json.of_js data with
  | Json.Object fields ->
      List.assoc_opt "ns" fields = Some (Json.String "logseq-plugin")
      && List.assoc_opt "type" fields = Some (Json.String "ready")
  | _ -> false

let install_message_listener () =
  add_window_listener "message" (fun event ->
    let data = event_data event in
    if is_ready_envelope data then handle_ready data (event_source event)
    else handle_incoming data (event_source event))

(* ---------- asset services (web lightning-fs) ---------- *)

external atob : string -> string = "atob" [@@mel.scope "window"]

let u8_to_string (u8 : Js.Typed_array.Uint8Array.t) =
  String.init
    (Js.Typed_array.Uint8Array.length u8)
    (fun i -> Char.chr (Js.Typed_array.Uint8Array.unsafe_get u8 i))

(* read resolves to Json.Null when the file is absent — a missing file
   is data, not an error, so plugins can probe without tripping failure
   paths *)
let read_task repo path =
  Ui_task.create (fun ~resolve ~reject:_ ->
    ignore
      (Js.Promise.catch
        (fun _ -> resolve (Ok Json.Null); Js.Promise.resolve ())
        (Js.Promise.then_
          (fun u8 ->
            let text = u8_to_string u8 in
            resolve
              (Ok (Json.Object [ "encoding", Json.String "utf8"; "data", Json.String text ]));
            Js.Promise.resolve ())
          (Asset_store.read_asset ~repo ~name:path))))

(* asset sync keys off checksum datoms: after every plugin write the
   owning asset block's checksum/size must be updated in the db or the
   rewrite never uploads. Best-effort — a missing owning block (picker
   boards, non-asset files) silently skips *)
let update_asset_checksum repo path (u8 : Js.Typed_array.Uint8Array.t) =
  match String.index_opt path '.' with
  | Some i when i >= 36 ->
      let stem = String.sub path 0 i in
      if String.length stem = 36 then begin
        let u8len = Js.Typed_array.Uint8Array.length u8 in
        ignore
          ((let ( let* ) p f = Js.Promise.then_ f p in
            let* checksum = Asset_store.sha256_hex u8 in
            let op name args = Wire.Array [ Wire.Keyword name; Wire.Array args ] in
            let* _r = Outliner_request.submit ~origin:Maintenance Runtime.invoke3
              (Wire.String repo)
              (Wire.Array
                 [ op "set-block-property"
                     [ Wire.Uuid stem; Wire.Keyword "logseq.property.asset/checksum"
                     ; Wire.String checksum ]
                 ; op "set-block-property"
                     [ Wire.Uuid stem; Wire.Keyword "logseq.property.asset/size"
                     ; Wire.Int u8len ] ])
              (Wire.Map [ Wire.Keyword "outliner-op", Wire.Keyword "asset-write" ])
            in
            Js.Promise.resolve ())
           |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))
      end
  | _ -> ()

let write_task repo path encoding data =
  let raw =
    match encoding with
    | Plugin_protocol.Asset_utf8 -> data
    | Asset_base64 -> ( try atob data with _ -> data )
  in
  Ui_task.create (fun ~resolve ~reject:_ ->
    ignore
      (Js.Promise.catch
        (fun _ -> resolve (Error Plugin_protocol.Runtime_failure); Js.Promise.resolve ())
        (Js.Promise.then_
          (fun () ->
            resolve (Ok ());
            Js.Promise.resolve ())
          (let u8 = Str_util.binary_to_u8 raw in
           let ( let* ) p f = Js.Promise.then_ f p in
           let* () = Asset_store.write_asset ~repo ~name:path ~u8 in
           update_asset_checksum repo path u8;
           Js.Promise.resolve ()))))

let delete_task repo path =
  Ui_task.create (fun ~resolve ~reject:_ ->
    ignore
      (Js.Promise.catch
        (fun _ -> resolve (Error Plugin_protocol.Runtime_failure); Js.Promise.resolve ())
        (Js.Promise.then_
          (fun () -> resolve (Ok ()); Js.Promise.resolve ())
          (Asset_store.delete_asset ~repo ~name:path))))

let list_task repo path =
  Ui_task.create (fun ~resolve ~reject:_ ->
    ignore
      (Js.Promise.catch
        (fun _ -> resolve (Ok []); Js.Promise.resolve ())
        (Js.Promise.then_
          (fun names ->
            resolve (Ok (Array.to_list names));
            Js.Promise.resolve ())
          (Asset_store.list_assets ~repo ~path))))

let install_asset_services () =
  Plugin_broker.asset_services_hook :=
    fun () ->
      let repo = Runtime.repo () in
      if repo = "" then None
      else
        Some
          {
            Plugin_broker.asset_read = (fun path -> read_task repo path);
            asset_write = (fun path encoding data -> write_task repo path encoding data);
            asset_list = (fun path -> list_task repo path);
            asset_delete = (fun path -> delete_task repo path);
          }

(* ---------- host projection ---------- *)

let host_info () =
  let theme_mode =
    match Ui_services.theme_mode () with
    | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
    | mode -> mode
  in
  Json.Object
    [ "graph", Json.Object [ "repo", Json.String (Runtime.repo ()) ]
    ; "preferences", Json.Object [ "themeMode", Json.String theme_mode ]
    ; "viewport", Json.Object
        [ "width", Json.Number (Ui_services.dom_viewport_width ())
        ; "height", Json.Number (Ui_services.dom_viewport_height ()) ] ]

let install_host_info () =
  Plugin_broker.host_info_hook := Some host_info

(* ---------- plugin navigation ---------- *)

(* main-pane navigation matches the native hook: uuids route through the
   page router, journals by materialized title. Sidebar intents open in
   the main pane in v1 — the web sidebar item api is host-routed rather
   than plugin-routed; recorded as a gap in the ADR. *)
let navigation_hook (target : Plugin_protocol.navigation_target) ~in_sidebar:_ =
  match target with
  | Navigate_journal date ->
      (* same shape as the native hook: journal routes materialize the
         page on the fly, so navigation goes by title, not uuid lookup *)
      (try
         let y = int_of_string (String.sub date 0 4) in
         let m = int_of_string (String.sub date 5 2) in
         let d = int_of_string (String.sub date 8 2) in
         if Runtime.repo () <> "" then
           Sidebar_state.navigate_to_page (Dates.journal_title_ymd ~y ~m ~d)
       with _ -> ())
  | Navigate_page (Uuid uuid) | Navigate_block (Uuid uuid) ->
      if Runtime.repo () <> "" then Sidebar_state.navigate_to_page uuid
  | Navigate_page (Page_name title) ->
      if Runtime.repo () <> "" then Sidebar_state.navigate_to_page title
  | Navigate_block (Page_name _) | Navigate_page (Entity_id _) | Navigate_block (Entity_id _) -> ()

(* ---------- initialization ---------- *)

let installed = ref false

let install () =
  if not !installed then begin
    installed := true;
    install_message_listener ();
    install_asset_services ();
    install_host_info ();
    (match !(Plugin_broker.navigation_hook) with
     | Some _ -> ()
     | None -> Plugin_broker.navigation_hook := Some navigation_hook);
    (* compose with any existing fan-out instead of replacing it *)
    let previous = !(Runtime.graph_changed_hook) in
    Runtime.graph_changed_hook := fun () -> previous (); fire_graph_changed ()
  end
