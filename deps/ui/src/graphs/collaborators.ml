(* Share/members panel (the "rtc-collaborators" dialog body) + header
   .rtc-collaborators widget (user-plus button + online-user avatars).

   Mirrors:
   - components/settings.cljs settings-rtc-members (member rows, invite,
     remove-access)
   - components/header.cljs rtc-collaborators (.rtc-collaborators +
     avatar/user-avatar per online user)
   - handler/db_based/sync.cljs <rtc-invite-email / <rtc-remove-member! /
     <rtc-leave-graph! — plain REST against http-base, not worker
     endpoints (grant-graph-access is the one worker call: it needs the
     manager's decrypted graph AES key). *)

open Promise_ext
open Lui_elements
module T = I18n

let if_ = Lui_elements.if_
let fragment = Logseq_el.fragment

type member =
  { m_uuid : string
  ; m_name : string
  ; m_email : string option
  ; m_role : string
  }

(* ---------- REST (cljs fetch-json over http-base) ---------- *)

let auth_init ?body ~method_ () =
  Option.map (fun token -> Rtc_ops.request_init token ?body ~method_ ())
    (Ui_services.storage_get "id-token")

let jfield (o : Js.Json.t) (k : string) : Js.Json.t option =
  match Js.Json.classify o with
  | Js.Json.JSONObject d -> Js.Dict.get d k
  | _ -> None

let jstr o k = Option.bind (jfield o k) Js.Json.decodeString

let members_url uuid = Rtc_ops.http_base () ^ "/graphs/" ^ uuid ^ "/members"

let fetch_members (uuid : string) : member list Js.Promise.t =
  let* fetch = Rtc_ops.authenticated_fetch () in
  let* resp = fetch ~method_:Fetch.Get (members_url uuid) in
  if not (Fetch.Response.ok resp) then failwith "Could not load collaborators";
  let* json = Fetch.Response.json resp in
  let ms =
    match Option.bind (jfield json "members") Js.Json.decodeArray with
    | Some entries -> entries
    | None -> failwith "Missing collaborators in response"
  in
  Js.Promise.resolve
    (Array.to_list ms
    |> List.filter_map (fun m ->
           match jstr m "user-id" with
           | Some uuid ->
               let name =
                 match jstr m "username", jstr m "email" with
                 | Some u, _ -> u
                 | None, Some e -> e
                 | _ -> uuid
               in
               Some
                 { m_uuid = uuid; m_name = name
                 ; m_email = jstr m "email"
                 ; m_role = Option.value (jstr m "role") ~default:""
                 }
           | None -> None))

let remove_member ~uuid ~member_id : bool Js.Promise.t =
  (let* fetch = Rtc_ops.authenticated_fetch () in
   let* response = fetch ~method_:Fetch.Delete (members_url uuid ^ "/" ^ member_id) in
   if not (Fetch.Response.ok response) then Js.Promise.resolve false
   else
     let* json = Fetch.Response.json response in
     Js.Promise.resolve (Option.bind (jfield json "ok") Js.Json.decodeBoolean = Some true))
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve false)

(* cljs <rtc-invite-email: POST member -> grant-graph-access (worker
   encrypts the graph AES key for the invitee) -> refresh + toasts *)
let invite_email ~repo ~uuid ~email =
  let* fetch = Rtc_ops.authenticated_fetch () in
  let* encryption = Runtime.invoke2 "thread-api/get-key-value"
      (Wire.String repo) (Wire.kw "logseq.kv/graph-rtc-e2ee?") in
  let encrypted =
    match encryption with
    | Wire.Bool encrypted -> encrypted
    | _ -> failwith "Could not read graph encryption state"
  in
  let* has_key =
    if not encrypted then Js.Promise.resolve true
    else
      let url = Rtc_ops.http_base () ^ "/e2ee/user-public-key?email="
                ^ Ui_services.uri_encode_component email in
      let* resp = fetch ~method_:Fetch.Get url in
      if not (Fetch.Response.ok resp) then failwith "Could not check invitee encryption";
      let* json = Fetch.Response.json resp in
      Js.Promise.resolve (Option.is_some (jstr json "public-key"))
  in
  if not has_key then Js.Promise.resolve `encryption_not_ready
  else
    let body = Fetch.BodyInit.make
        (Daemon_client.json_stringify
           (Daemon_client.jobj
              [ ("email", Js.Json.string email)
              ; ("role", Js.Json.string "member") ])) in
    let* resp = fetch ~body ~method_:Fetch.Post (members_url uuid) in
    let* json = Fetch.Response.json resp in
    match Fetch.Response.ok resp, jstr json "error" with
    | false, Some "user not found" -> Js.Promise.resolve `unknown_user
    | true, None when Option.bind (jfield json "ok") Js.Json.decodeBoolean = Some true ->
        if not encrypted then Js.Promise.resolve `invited
        else
          (let* result = Runtime.invoke3 "thread-api/db-sync-grant-graph-access"
               (Wire.String repo) (Wire.String uuid) (Wire.String email) in
           if Rtc_error.is_error result then failwith "Could not grant graph access";
           Js.Promise.resolve `invited)
          |> Js.Promise.catch (fun error ->
               Ui_services.log_error ("Graph encryption key grant failed", error);
               Js.Promise.resolve `key_grant_incomplete)
    | _ -> Js.Promise.reject (Failure "Invitation request failed")

(* cljs <rtc-leave-graph!: DELETE the caller's own member row *)
let leave_graph ~uuid : bool Js.Promise.t =
  match Rtc_flows.user_uuid () with
  | None -> Js.Promise.resolve false
  | Some uid -> remove_member ~uuid ~member_id:uid

(* ---------- avatar (cljs avatar.cljs user-avatar) ---------- *)

(* cljs uuid-color via uniqolor — deterministic pastel; approximate
   with a stable hue from the uuid (no uniqolor in the bundle) *)
let uuid_color uuid =
  let h = ref 0 in
  String.iter (fun c -> h := (!h * 31 + Char.code c) land 0xffffff) uuid;
  Printf.sprintf "hsla(%d,60%%,70%%,0.314)" (!h mod 360)

(* cljs initials: 2 leading graphemes for latin/number-leading names,
   else 1 — covers the account names we render *)
let initials name =
  let s = String.trim name in
  if s = "" then ""
  else
    let first = String.get_utf_8_uchar s 0 in
    let width = Uchar.utf_decode_length first in
    let latin_or_digit = match s.[0] with
      | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true
      | _ -> false in
    let width =
      if latin_or_digit && width < String.length s then
        width + Uchar.utf_decode_length (String.get_utf_8_uchar s width)
      else width in
    String.uppercase_ascii (String.sub s 0 width)

(* cljs email-util defaults to masking unless the graph opts out. *)
let mask_emails config =
  Wire.get config "ui/mask-email?" <> Some (Wire.Bool false)

(* cljs avatar.cljs user-avatar: rounded initials chip tinted by
   uuid-color (the app-region:no-drag attr has no component equivalent;
   avatars are text-only so far) *)
let avatar_of ms (usig : Model.rtc_user Signal.signal) : t =
  let u = Signal.get usig in
  Ui_parts.string_prop Lui_protocol.AccessibilityLabel
    ~value:(reactive (fun (m : Model.t) (u : Model.rtc_user) ->
      match u.ru_email with
      | None -> ""
      | Some email -> if mask_emails m.graph_config then Page_menu.mask_email email else email)
      ms usig)
    (Ui_components.with_props [Ui_components.Prop.font_size "11px";
                               Ui_components.Prop.font_weight 600]
       (Lui_elements.avatar ~key:u.ru_uuid ~width:20 ~height:20
          ~background:(uuid_color u.ru_uuid)
          ~text:(reactive (fun u -> initials u.Model.ru_name) usig) []))

(* ---------- members panel (dialog body) ---------- *)

let member_email (ms : Model.t Signal.signal) email =
  let address = text ~as_:`Small ~foreground:"var(--ls-secondary-text-color)" in
  reactive
    ~equal:(fun a b -> mask_emails a.Model.graph_config = mask_emails b.Model.graph_config)
    (fun model ->
      if mask_emails model.Model.graph_config then
        Lui_elements.scoped (fun ctx ->
          let masked = Signal.state ctx.ui_scheduler true in
          let masked_s = Signal.value masked in
          let label masked =
            T.t (if masked then "account/show-email-address" else "account/hide-email-address")
          in
          row ~cross:`center ~gap:2
            [ address ~value:(reactive (fun masked ->
                if masked then Page_menu.mask_email email else email) masked_s) []
            ; Ui_parts.string_prop Lui_protocol.AccessibilityLabel
                ~value:(reactive label masked_s)
                (Ui_components.icon_button ~variant:`ghost ~size:`icon
                   ~width:24 ~height:24 ~padding:0
                   ~label:(label true) ~tooltip:(reactive label masked_s)
                   ~icon:(reactive (fun masked -> `app (if masked then "eye" else "eye-off")) masked_s)
                   ~on_press:(fun _ ->
                     Runtime.signal_set masked (not (Runtime.signal_get masked))) [])
            ])
      else address ~value:email [])
    ms

let member_row ms ~manager ~uuid (m : member) ~current ~refresh : t =
  row ~key:("mr-" ^ m.m_uuid) ~cross:`center ~gap:8
    ([ text ~key:("mrn-" ^ m.m_uuid) ~value:m.m_name [] ]
    @ Option.to_list (Option.map (member_email ms) m.m_email)
    @ (if m.m_role <> "" then
         [ text ~key:("mrr-" ^ m.m_uuid) ~as_:`Small
             ~foreground:"var(--ls-secondary-text-color)"
             ~value:m.m_role []
         ]
       else [])
    @
    (* cljs: remove-access only for managers, and only on member rows *)
    if manager && m.m_role = "member" then
      [ Menu_item.dots_menu ~key:("mrm-" ^ m.m_uuid)
          ~menu_cls:"collab-member-menu"
          [ ( ""
            , T.t "collaboration/remove-access"
            , false
            , fun () ->
                if current () then
                  ignore
                    (let* ok = remove_member ~uuid ~member_id:m.m_uuid in
                     if current () then begin
                       if ok then refresh ()
                       else Toast.error (T.t "collaboration/remove-access-error")
                     end;
                     Js.Promise.resolve ()) )
          ]
      ]
    else [])

let is_manager members =
  match Rtc_flows.user_uuid () with
  | None -> false
  | Some uid ->
      List.exists (fun m -> m.m_uuid = uid && m.m_role = "manager") members

let members_view ms ~in_settings ~repo ~session : t =
  Lui_elements.scoped (fun ctx ->
    let members_st = Signal.state ctx.ui_scheduler None in
    let status_st = Signal.state ctx.ui_scheduler `Loading in
    let email_st = Signal.state ctx.ui_scheduler "" in
    let inviting_st = Signal.state ctx.ui_scheduler false in
    (* Master's invite button stays enabled while empty; submit itself is
       the validation gate, so an empty click is simply a no-op. Disable
       only while an invitation request is in flight. *)
    let invite_disabled = Signal.value inviting_st in
    let current () =
      Ui_effect.alive ctx.ui_scope && Runtime.repo () = repo
      && Option.equal ( == ) (Rtc_flows.graph_session ()) (Some session)
    in
    let refresh_request = Ui_effect.request () in
    let run promise ~ok ~error =
      Ui_effect.task ~scope:ctx.ui_scope (Subs_state.task_of_promise promise)
        ~ok:(fun value -> if current () then ok value)
        ~error:(fun failure -> if current () then error failure)
    in
    let refresh () =
      let ticket = Ui_effect.issue refresh_request in
      let latest () = Ui_effect.is_current refresh_request ticket in
      Runtime.signal_set status_st
        (if Runtime.signal_get members_st = None then `Loading else `Idle);
      (* A local-only graph has no remote id: that is a setup state, not
         a fetch failure, so it resolves instead of rejecting. *)
      let request =
        let* result = Runtime.invoke1 "thread-api/get-rtc-graph-uuid" (Wire.String repo) in
        if not (current () && latest ()) then Js.Promise.reject Ui_task.Cancelled
        else match Wire.as_uuid result with
        | None -> Js.Promise.resolve `Local_graph
        | Some uuid ->
            let* members = fetch_members uuid in
            Js.Promise.resolve (`Members (uuid, members))
      in
      run request
        ~ok:(fun result ->
          if latest () then begin
            match result with
            | `Members (uuid, members) ->
                Runtime.signal_set members_st (Some (uuid, members));
                Runtime.signal_set status_st `Idle
            | `Local_graph ->
                Runtime.signal_set members_st None;
                Runtime.signal_set status_st `Local_graph
          end)
        ~error:(fun error ->
          if latest () then begin
            Ui_services.log_error ("Could not load collaborators", error);
            Runtime.signal_set status_st `Failed
          end)
    in
    let start_sync () =
      (* Same confirm-then-upload flow as the header cloud button, with
         a members refresh once the upload lands the remote id. *)
      Dialogs_state.ask
        ~title:""
        ~desc:(I18n.t1 "graph/upload-local-confirm-desc" (Graphs_ops.short_name repo))
        ~on_confirm:(fun () ->
          ignore
            ((let* () = Graphs_ops.upload repo in
              if current () then refresh ();
              Js.Promise.resolve ())
             |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())))
        ()
    in
    let submit uuid =
      let email = String.trim (Runtime.signal_get email_st) in
      if current () && email <> "" && not (Runtime.signal_get inviting_st) then begin
        Runtime.signal_set inviting_st true;
        run (invite_email ~repo ~uuid ~email)
          ~ok:(fun outcome ->
            Runtime.signal_set inviting_st false;
            match outcome with
            | `unknown_user -> Toast.warning (T.t "sync/user-doesnt-exist-yet")
            | `encryption_not_ready ->
                Toast.warning (T.t "sync/invitee-encryption-not-ready")
            | `key_grant_incomplete ->
                Toast.warning (T.t "sync/invitation-key-grant-incomplete");
                refresh ()
            | `invited ->
                Runtime.signal_set email_st "";
                Toast.success (T.t "sync/invitation-sent");
                refresh ())
          ~error:(fun error ->
            Runtime.signal_set inviting_st false;
            Ui_services.log_error ("Invitation failed", error);
            Toast.error (T.t "sync/something-wrong"))
      end
    in
    let members_section = function
      | None -> fragment []
      | Some (uuid, members) ->
          let manager = is_manager members in
          column ~gap:4
            (List.map (fun m -> member_row ms ~manager ~uuid m ~current ~refresh) members
             @ if manager then
                 [ row ~key:"collab-form" ~orientation:(if in_settings then `horizontal else `vertical)
                     ~gap:(if in_settings then 8 else 16) ~margin_top:16 ~cross:(if in_settings then `center else `stretch)
                     [ Ui_components.input ~key:"collab-in" ~style_class:"ui__input"
                         ?grow:(if in_settings then Some 1. else None) ~min_width:0
                         ?height:(if in_settings then Some Settings_controls.field_height else None)
                         ~text_signal:(Signal.value email_st)
                         ~disabled_signal:(Signal.value inviting_st)
                         ~placeholder:(T.t "collaboration/email-address")
                         ~on_input:(Runtime.signal_set email_st)
                         ~on_submit:(fun _ -> submit uuid) []
                     ; Ui_components.button ~key:"collab-invite-btn" ~variant:`primary
                         ?size:(if in_settings then Some `sm else None)
                         ~text:(T.t "collaboration/invite")
                         ~disabled_signal:invite_disabled
                         ~on_press:(fun _ -> submit uuid) []
                     ]
                 ]
               else [])
    in
    let status_section = function
      | `Idle -> fragment []
      | `Loading -> text ~value:(T.t "ui/loading") []
      | `Local_graph ->
          column ~gap:8
            [ text ~value:(T.t "collaboration/graph-not-synced") []
            ; Ui_components.button ~variant:`primary ~text:(T.t "sync/start-sync")
                ~on_press:(fun _ -> if current () then start_sync ()) []
            ]
      | `Failed ->
          column ~gap:8
            [ text ~value:(T.t "sync/something-wrong") []
            ; Ui_components.button ~variant:`outline ~text:(T.t "ui/refresh")
                ~on_press:(fun _ -> if current () then refresh ()) []
            ]
    in
    refresh ();
    column ~key:"collab" ~padding:(if in_settings then 0 else 8)
      ((if in_settings then [] else
          [ heading ~key:"collab-h" ~level:`h1 ~font_size:"1.875rem"
              ~value:(T.t "collaboration/members") [] ])
       @ [ column ~key:"collab-w" ~style_class:"panel-wrap" ~margin_bottom:32
             ?max_width:(if in_settings then Some 592 else None)
             ~margin_top:16
             [ reactive members_section (Signal.value members_st)
             ; reactive status_section (Signal.value status_st)
             ] ]))

let for_current_graph ~in_settings (ms : Model.t Signal.signal) =
  Lui_elements.scoped (fun ctx ->
    let auth = Rtc_flows.auth_signal ctx in
    reactive
      ~equal:(fun (a, auth_a) (b, auth_b) -> a.Model.repo = b.Model.repo && auth_a = auth_b)
      (fun model _ ->
        match model.Model.repo, Rtc_flows.graph_session () with
        | Some repo, Some session -> members_view ms ~in_settings ~repo ~session
        | _ -> Logseq_el.nothing)
      ms auth)

let body = for_current_graph ~in_settings:false
let settings_body = for_current_graph ~in_settings:true

(* ---------- header widget (.rtc-collaborators) ---------- *)

(* The user-plus button opens the members dialog. Each other online
   account has one avatar. *)
let widget (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let auth = Rtc_flows.auth_signal ctx in
  let resolved_repo = Rtc_flows.resolved_rtc_repo_signal ctx in
  reactive
    ~equal:(fun (a, auth_a, resolved_a) (b, auth_b, resolved_b) ->
      a.Model.repo = b.Model.repo
      && Option.is_some a.Model.rtc = Option.is_some b.Model.rtc
      && auth_a = auth_b && resolved_a = resolved_b)
    (fun model _ resolved ->
      Rtc_flows.refresh_db_rtc_uuid model.Model.repo;
      if Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
         && model.Model.repo <> None
         && (resolved = model.Model.repo || model.Model.rtc <> None)
      then row ~key:"collab" ~gap:4 ~cross:`center
       [ Ui_components.button ~variant:`ghost ~key:"collab-btn" ~size:`sm ~text:""
           ~style_class:"ui__button as-ghost"
           ~width:32 ~height:32 ~padding:0 ~main:`center ~cross:`center
           ~label:(T.t "collaboration/invite")
           ~on_press:(fun _ -> Dialogs_state.open_ "rtc-collaborators")
           [Icons.raw ~size:18. "user-plus"]
       ; keyed
           ~source:(reactive (fun (model : Model.t) ->
             match model.rtc with
             | Some r -> Rtc_flows.online_collaborators r.rtc_online_users
             | None -> []) ms)
           ~key:(fun (u : Model.rtc_user) -> u.ru_uuid)
           ~cmp:Stdlib.compare
           ~mount:(avatar_of ms)
       ]
      else box ~key:"collab-off" ~display:`none [])
    ms auth resolved_repo)
