(* Sync/publish server URL editor dialogs — mirrors cljs
   sync-server-url-settings-container / publish-server-url-settings-container
   + config.cljs custom-url helpers. Storage is a plain string under
   "sync-server-url" / "publish-server-url" (removeItem clears). *)

open Promise_ext
open Lui_elements

module T = I18n

let default_sync_http = "https://api.logseq.io"
let default_sync_ws = "wss://api.logseq.io/sync/%s"
let default_publish_base = "https://logseq.io"

let get_url key =
  match Ui_services.storage_get key with
  | Some v when String.trim v <> "" -> Some (String.trim v)
  | _ -> None

let decimal_in_range limit s =
  s <> "" && String.for_all (function '0' .. '9' -> true | _ -> false) s
  && match int_of_string_opt s with Some value -> value <= limit | None -> false

let valid_ipv6 address =
  (* The longest IPv6 spelling includes six hextets and an IPv4 tail. *)
  if String.length address > 45 then false else
  let count_groups ~ipv4 s =
    let rec count = function
      | [] -> Some 0
      | [group] when ipv4 && String.contains group '.' ->
          let octets = String.split_on_char '.' group in
          if List.length octets = 4
             && List.for_all (fun octet -> String.length octet <= 3
                 && decimal_in_range 255 octet) octets
          then Some 2 else None
      | group :: rest ->
          if group = "" || String.length group > 4
             || not (String.for_all (function
                 | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false) group)
          then None
          else Option.map ((+) 1) (count rest)
    in
    count (if s = "" then [] else String.split_on_char ':' s)
  in
  match Str_util.index_of address "::" with
  | None -> count_groups ~ipv4:true address = Some 8
  | Some index ->
      let left = String.sub address 0 index in
      let right = String.sub address (index + 2) (String.length address - index - 2) in
      match count_groups ~ipv4:false left, count_groups ~ipv4:true right with
      | Some left, Some right -> left + right < 8
      | _ -> false

let valid_authority authority =
  let port s = String.length s <= 5 && decimal_in_range 65535 s in
  let host s = s <> "" && not (String.exists (function
      | '[' | ']' | '%' | '<' | '>' | '"' | '^' | '|' -> true | _ -> false) s) in
  if Str_util.starts_with authority "[" then
    match String.index_opt authority ']' with
    | None -> false
    | Some close ->
        let address = String.sub authority 1 (close - 1) in
        let suffix = String.sub authority (close + 1) (String.length authority - close - 1) in
        valid_ipv6 address && (suffix = "" ||
          (Str_util.starts_with suffix ":" && port (String.sub suffix 1 (String.length suffix - 1))))
  else match String.split_on_char ':' authority with
    | [name] -> host name
    | [name; number] -> host name && port number
    | _ -> false

let valid_url s =
  let offset =
    if Str_util.starts_with s "https://" then Some 8
    else if Str_util.starts_with s "http://" then Some 7
    else None
  in
  match offset with
  | None -> false
  | Some offset ->
      let rest = String.sub s offset (String.length s - offset) in
      let authority = List.hd (String.split_on_char '/' rest) in
      valid_authority authority && not (String.contains authority '@')
      && not (String.exists (fun c -> c <= ' ' || c = '\127'
          || c = '\\' || c = '?' || c = '#') s)

let valid_publish_url url =
  valid_url url
  && (String.starts_with ~prefix:"https://" url
      || List.exists (fun host ->
           let origin = "http://" ^ host in
           url = origin || String.starts_with ~prefix:(origin ^ ":") url
           || String.starts_with ~prefix:(origin ^ "/") url)
           ["localhost"; "127.0.0.1"; "[::1]"])

let url_to_ws s =
  let scheme =
    if String.length s >= 5 && String.sub s 0 5 = "https" then "wss"
    else "ws"
  in
  let base =
    Str_util.strip_trailing_slashes
      (if String.length s >= 7 && String.sub s 0 7 = "http://" then
         String.sub s 7 (String.length s - 7)
       else String.sub s 8 (String.length s - 8))
  in
  scheme ^ "://" ^ base ^ "/sync/%s"

(* settings.cljs push-sync-config-to-worker! *)
let push_sync_config url =
  let ws, http =
    match url with
    | Some u -> (url_to_ws u, Str_util.strip_trailing_slashes u)
    | None -> (default_sync_ws, default_sync_http)
  in
  let* result = Runtime.invoke1 "thread-api/set-db-sync-config"
    (Wire.Map
       [ (Wire.kw "enabled?", Wire.Bool true)
       ; (Wire.kw "ws-url", Wire.String ws)
       ; (Wire.kw "http-base", Wire.String http)
       ]) in
  if Rtc_error.is_error result then failwith "Failed to update sync configuration";
  Js.Promise.resolve ()

let url_editor_body ~key ~storage_key ~title ~desc ~placeholder
    ~saved_msg ~cleared_msg ~reset_label ?(validate = valid_url)
    ?(invalid_error = T.t "settings.sync-server/url-invalid-error") ?prepare ~on_saved
    (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let url = Signal.state ctx.ui_scheduler (Option.value (get_url storage_key) ~default:"") in
  let saving = Signal.state ctx.ui_scheduler false in
  let invalid = Signal.state ctx.ui_scheduler false in
  let busy = Signal.value saving in
  let close () = Dialogs_state.close_named key in
  let finish value =
    (match value with
     | Some value -> Ui_services.storage_set storage_key value
     | None -> Ui_services.storage_remove storage_key);
    on_saved ();
    Settings_state.poke ();
    if Ui_effect.alive ctx.ui_scope then begin
      Runtime.signal_set saving false;
      Toast.success (if value = None then cleared_msg else saved_msg);
      close ()
    end
  in
  let failed () =
    if Ui_effect.alive ctx.ui_scope then begin
      Runtime.signal_set saving false;
      Toast.error (T.t "ui/save-changes-error")
    end
  in
  let commit value =
    if not (Runtime.signal_get saving) then begin
      match prepare with
      | None -> (try finish value with _ -> failed ())
      | Some prepare ->
          Runtime.signal_set saving true;
          ignore
            ((let* () = Js.Promise.resolve () in
              let* () = prepare value in
              finish value;
              Js.Promise.resolve ())
             |> Js.Promise.catch (fun _ -> failed (); Js.Promise.resolve ()))
    end
  in
  let save () =
    let trimmed = String.trim (Runtime.signal_get url) in
    if trimmed = "" then commit None
    else if validate trimmed then commit (Some trimmed)
    else Runtime.signal_set invalid true
  in
  let action id variant label run =
    Ui_components.button ~key:(key ^ "-" ^ id) ~variant ~size:`sm ~min_width:76
      ~height:30 ~text:(T.t label) ~disabled_signal:busy ~on_press:(fun _ -> run ()) []
  in
  let open Ui_components in
  with_props [Prop.font_family (Settings_state.interface_font_family
      ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) ())]
    (column ~key ~padding_horizontal:4 ~gap:16 ~min_width:0 ~foreground:control_foreground
       [ column ~gap:6 ~min_width:0
           [ heading ~key:(key ^ "-h") ~level:`h2 ~margin:0 ~margin_right:28
               ~font_size:"1.0625rem" ~font_weight:600 ~line_height:"1.375rem"
               ~value:title []
           ; form_desc ~key:(key ^ "-d") ~value:desc ]
       ; column ~gap:6 ~min_width:0
           [ with_props [Prop.font_size "0.875rem"; Prop.line_height "1.25rem";
                         Prop.hover_border "hsl(var(--foreground) / 0.32)"]
               (input ~key:(key ^ "-in") ~accessibility_identifier:(key ^ "-input")
                  ~label:title ~autofocus:true ~height:34 ~min_width:0 ~padding_horizontal:10
                  ~padding_vertical:0 ~text_signal:(Signal.value url) ~placeholder
                  ~foreground:control_foreground ~disabled_signal:busy
                  ~on_input:(fun value ->
                    Runtime.signal_set invalid false;
                    Runtime.signal_set url value)
                  ~on_submit:(fun _ -> save ()) [])
           ; if_ ~test:(Signal.value invalid)
               (text ~font_size:"0.8125rem" ~line_height:"1.125rem" ~min_width:0
                  ~foreground:"var(--rx-red-11, hsl(var(--destructive)))"
                  ~value:invalid_error []) ]
       ; row ~gap:8 ~cross:`start ~min_width:0 ~padding:10 ~corner_radius:8
           ~background:row_hover
           [ icon ~name:(`app "shield-lock") ~point_size:16 ~margin_top:1
               ~foreground:control_secondary []
           ; text ~font_size:"0.8125rem" ~line_height:"1.125rem" ~grow:1. ~min_width:0
               ~value:(T.t "settings.advanced/server-url-warning") [] ]
       ; row ~key:(key ^ "-btns") ~main:`end_ ~cross:`center ~gap:8 ~flex_wrap:`wrap
           [ if_ ~test:(reactive (fun value -> String.trim value <> "") (Signal.value url))
               (action "reset" `ghost reset_label (fun () -> commit None))
           ; box ~grow:1. ~min_width:0 []
           ; action "cancel" `outline "ui/cancel" close
           ; action "save" `primary "ui/save" save ] ]))

let sync_title () = T.t "settings.sync-server/url"
let publish_title () = T.t "settings-page/publish-server-url"

let sync_body model =
  (url_editor_body ~key:"sync-server" ~storage_key:"sync-server-url"
    ~title:(sync_title ()) ~desc:(T.t "settings.sync-server/url-desc")
    ~reset_label:"settings.sync-server/reset" ~placeholder:default_sync_http ~saved_msg:(T.t "settings.sync-server/save-success")
    ~cleared_msg:(T.t "settings.sync-server/clear-success")
    ~prepare:push_sync_config ~on_saved:Rtc_flows.bump_auth) model

let publish_body model =
  (url_editor_body ~key:"publish-server" ~storage_key:"publish-server-url"
    ~title:(publish_title ()) ~desc:(T.t "settings-page/publish-server-url-desc")
    ~reset_label:"settings-page/publish-server-url-reset" ~placeholder:default_publish_base ~saved_msg:(T.t "settings-page/publish-server-url-saved")
    ~cleared_msg:(T.t "settings-page/publish-server-url-cleared")
    ~validate:valid_publish_url ~invalid_error:(T.t "publish/server-url-invalid-error")
    ~on_saved:(fun () -> ())) model
