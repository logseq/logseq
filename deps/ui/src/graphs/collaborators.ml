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

let request_init token ?body ~method_ () =
  Fetch.RequestInit.make ~method_
    ~headers:(Fetch.HeadersInit.makeWithArray
      [| ("Authorization", "Bearer " ^ token)
       ; ("content-type", "application/json") |])
    ?body ()

let auth_init ?body ~method_ () =
  Option.map (fun token -> request_init token ?body ~method_ ())
    (Ui_services.storage_get "id-token")

let authenticated_fetch () =
  match Ui_services.storage_get "id-token" with
  | Some saved_token when saved_token <> "" ->
      let refresh_token = Ui_services.storage_get "refresh-token" in
      let session_current () =
        Ui_services.storage_get "id-token" = Some saved_token
        && Ui_services.storage_get "refresh-token" = refresh_token
      in
      let* outcome = Runtime.invoke1 "thread-api/ensure-id&access-token"
          (Rtc_ops.sync_app_state_payload None) in
      (match Wire.get outcome "id-token" with
       | Some (Wire.String token) when token <> "" ->
           Js.Promise.resolve (fun ?body ~method_ url ->
             if session_current () then
               Fetch.fetchWithInit url (request_init token ?body ~method_ ())
             else Js.Promise.reject (Failure "Collaborator session changed"))
       | _ -> Js.Promise.reject (Failure "Could not renew collaborator session"))
  | _ -> Js.Promise.reject (Failure "Missing collaborator session")

let jfield (o : Js.Json.t) (k : string) : Js.Json.t option =
  match Js.Json.classify o with
  | Js.Json.JSONObject d -> Js.Dict.get d k
  | _ -> None

let jstr o k = Option.bind (jfield o k) Js.Json.decodeString

let members_url uuid = Rtc_ops.http_base () ^ "/graphs/" ^ uuid ^ "/members"

let fetch_members (uuid : string) : member list Js.Promise.t =
  let* fetch = authenticated_fetch () in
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
  (let* fetch = authenticated_fetch () in
   let* response = fetch ~method_:Fetch.Delete (members_url uuid ^ "/" ^ member_id) in
   Js.Promise.resolve (Fetch.Response.ok response))
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve false)

(* cljs <rtc-invite-email: POST member -> grant-graph-access (worker
   encrypts the graph AES key for the invitee) -> refresh + toasts *)
let invite_email ~repo ~uuid ~email =
  let* fetch = authenticated_fetch () in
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
  | Some uid ->
      let* left = remove_member ~uuid ~member_id:uid in
      if left then
        Graphs_ops.remote_graphs :=
          List.filter (fun graph -> graph.Graphs_ops.uuid <> uuid)
            !Graphs_ops.remote_graphs;
      Js.Promise.resolve left

(* ---------- avatar (cljs avatar.cljs user-avatar) ---------- *)

(* cljs uuid-color via uniqolor — deterministic pastel; approximate
   with a stable hue from the uuid (no uniqolor in the bundle) *)
let uuid_color uuid =
  let h = ref 0 in
  String.iter (fun c -> h := (!h * 31 + Char.code c) land 0xffffff) uuid;
  Printf.sprintf "hsl(%d,60%%,70%%)" (!h mod 360)

(* cljs initials: 2 leading graphemes for latin/number-leading names,
   else 1 — covers the account names we render *)
let initials name =
  let s = String.trim name in
  if s = "" then ""
  else if String.length s >= 2 then String.uppercase_ascii (String.sub s 0 2)
  else String.uppercase_ascii s

(* cljs avatar.cljs user-avatar: rounded initials chip tinted by
   uuid-color (the app-region:no-drag attr has no component equivalent;
   avatars are text-only so far) *)
let avatar_of (usig : Model.rtc_user Signal.signal) : t =
  let u = Signal.get usig in
  Lui_elements.avatar ~key:u.ru_uuid ~width:20 ~height:20
     ~background:(uuid_color u.ru_uuid)
    ~text:(reactive (fun u -> initials u.Model.ru_name) usig)
    ~label:(Option.value u.ru_email ~default:"") []

(* ---------- members panel (dialog body) ---------- *)

(* cljs settings-rtc-members masks via :ui/mask-email? (default true) *)
let mask_emails () =
  match Wire.get (Runtime.model ()).Model.graph_config "ui/mask-email?" with
  | Some (Wire.Bool false) -> false
  | _ -> true

let member_row ~manager ~uuid (m : member) ~refresh : t =
  row ~key:("mr-" ^ m.m_uuid) ~cross:`center ~gap:8
    ([ text ~key:("mrn-" ^ m.m_uuid) ~value:m.m_name [] ]
    @ (match m.m_email with
       | Some e ->
           let shown =
             if mask_emails () then Page_menu.mask_email e else e
           in
           [ text ~key:("mre-" ^ m.m_uuid) ~as_:`Small
               ~foreground:"var(--ls-secondary-text-color)"
               ~value:shown []
           ]
       | None -> [])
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
                ignore
                  (let* ok = remove_member ~uuid ~member_id:m.m_uuid in
                   if ok then refresh ()
                   else Toast.error (T.t "collaboration/remove-access-error");
                   Js.Promise.resolve ()) )
          ]
      ]
    else [])

let is_manager members =
  match Rtc_flows.user_uuid () with
  | None -> false
  | Some uid ->
      List.exists (fun m -> m.m_uuid = uid && m.m_role = "manager") members

let members_view ~in_settings : t =
  Lui_elements.scoped (fun ctx ->
    let members_st = Signal.state ctx.ui_scheduler Ui_effect.Loading in
    let email_st = Signal.state ctx.ui_scheduler "" in
    let inviting_st = Signal.state ctx.ui_scheduler false in
    let invite_disabled = Logseq_el.own ctx
        (Signal.map2 (fun email inviting -> String.trim email = "" || inviting)
           (Signal.value email_st) (Signal.value inviting_st)) in
    let repo = Runtime.repo () in
    let run promise ~ok ~error =
      Ui_effect.task ~scope:ctx.ui_scope (Subs_state.task_of_promise promise)
        ~ok ~error
    in
    let refresh () =
      Runtime.signal_set members_st Ui_effect.Loading;
      let request =
        let* result = Runtime.invoke1 "thread-api/get-rtc-graph-uuid" (Wire.String repo) in
        match Wire.as_uuid result with
        | None -> Js.Promise.reject (Failure "Missing remote graph ID")
        | Some uuid ->
            let* members = fetch_members uuid in
            Js.Promise.resolve (uuid, members)
      in
      run request
        ~ok:(fun result -> Runtime.signal_set members_st (Ui_effect.Ready result))
        ~error:(fun error ->
          Ui_services.log_error ("Could not load collaborators", error);
          Runtime.signal_set members_st (Ui_effect.Failed error))
    in
    let submit uuid =
      let email = String.trim (Runtime.signal_get email_st) in
      if Runtime.repo () = repo && email <> "" && not (Runtime.signal_get inviting_st) then begin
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
      | Ui_effect.Loading ->
          text ~value:(T.t "ui/loading") []
      | Ui_effect.Failed _ ->
          column ~gap:8
            [ text ~value:(T.t "sync/something-wrong") []
            ; Ui_components.button ~variant:`outline ~text:(T.t "ui/refresh")
                ~on_press:(fun _ -> refresh ()) []
            ]
      | Ui_effect.Ready (uuid, members) ->
          let manager = is_manager members in
          column ~gap:4
            (List.map (fun m -> member_row ~manager ~uuid m ~refresh) members
             @ if manager then
                 [ column ~key:"collab-form" ~gap:16 ~margin_top:16
                     [ Ui_components.input ~key:"collab-in" ~style_class:"ui__input"
                         ?height:(if in_settings then Some 40 else None)
                         ~text_signal:(Signal.value email_st)
                         ~disabled_signal:(Signal.value inviting_st)
                         ~placeholder:(T.t "collaboration/email-address")
                         ~on_input:(Runtime.signal_set email_st)
                         ~on_submit:(fun _ -> submit uuid) []
                     ; Ui_components.button ~key:"collab-invite-btn" ~variant:`primary
                         ~text:(T.t "collaboration/invite")
                         ~disabled_signal:invite_disabled
                         ~on_press:(fun _ -> submit uuid) []
                     ]
                 ]
               else [])
    in
    refresh ();
    column ~key:"collab" ~padding:(if in_settings then 0 else 8)
      ((if in_settings then [] else
          [ heading ~key:"collab-h" ~level:`h1 ~font_size:"1.875rem"
              ~value:(T.t "collaboration/members") [] ])
       @ [ column ~key:"collab-w" ~style_class:"panel-wrap" ~margin_bottom:32
             ?max_width:(if in_settings then Some 592 else None)
             ~margin_top:16
             [ reactive members_section (Signal.value members_st) ] ]))

let body (_ms : Model.t Signal.signal) = members_view ~in_settings:false
let settings_body = members_view ~in_settings:true

(* ---------- header widget (.rtc-collaborators) ---------- *)

(* The user-plus button opens the members dialog. Each other online
   account has one avatar. *)
let widget (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let model_sig =
    Logseq_el.own ctx
      (Signal.map (fun (m : Model.t) -> (m.repo, m.rtc)) ms)
  in
  let vis_sig =
    Logseq_el.own ctx
      (Signal.map
         (fun ((repo : string option), (r : Model.rtc option)) ->
           Rtc_flows.refresh_db_rtc_uuid repo;
           Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
           && repo <> None
           && (!Rtc_flows.db_rtc_uuid <> None || r <> None))
         model_sig)
  in
  (fragment
     [ if_ ~test:(Logseq_el.own ctx (Signal.map not vis_sig))
         (box ~key:"collab-off" ~display:`none [])
     ; if_ ~test:vis_sig
         (row ~key:"collab" ~gap:4 ~cross:`center
            [ Ui_components.icon_button ~variant:`ghost ~key:"collab-btn" ~size:`icon
                ~style_class:"ui__button as-ghost"
                ~icon:(`app "user-plus")
                ~label:"rtc collaborators"
                ~on_press:(fun _ ->
                  Dialogs_state.open_ "rtc-collaborators")
                []
            ; keyed
                ~source:
                  (reactive (fun (_, r) ->
                     match r with
                     | Some (r : Model.rtc) ->
                         Rtc_flows.online_collaborators r.rtc_online_users
                     | None -> [])
                     model_sig)
                ~key:(fun (u : Model.rtc_user) -> u.ru_uuid)
                ~cmp:Stdlib.compare
                ~mount:avatar_of
            ])
     ]))
