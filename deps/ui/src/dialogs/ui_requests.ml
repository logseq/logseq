(* db-worker/ui-request handling (frontend/handler/worker.cljs
   <db-worker-ui-action): the worker asks the UI for input while a sync
   operation is in flight. request-e2ee-password shows the e2ee password
   modal (components/e2ee.cljs); native-* keychain requests resolve with
   {:supported? false} on web; anything else is rejected. *)

open Lui_elements
open Promise_ext

let if_ = Lui_elements.if_

let resolve id result =
  ignore
    (Runtime.invoke2 "thread-api/resolve-ui-request" (Wire.String id)
       result)

let reject ?(payload = Wire.Map [ (Wire.kw "code", Wire.kw "ui-request-rejected") ]) id =
  ignore
    (Runtime.invoke2 "thread-api/reject-ui-request" (Wire.String id)
       payload)

(* read-import-file is answered by the graphs importer (the only component
   holding the user's picked file handles). Registered at module init to
   avoid a circular dependency. *)
let read_import_file_handler : (string -> Wire.t Js.Promise.t) option ref =
  ref None

let register_read_import_file f = read_import_file_handler := Some f

let handle (w : Wire.t) =
  match
    ( Wire.map_get_string w "request-id"
    , Option.bind (Wire.get w "action") Wire.as_keyword )
  with
  | Some id, Some action -> (
      match action with
      | "request-e2ee-password" ->
          let reason =
            match Wire.get w "payload" with
            | Some p -> (
                match Wire.get p "reason" with
                | Some (Wire.Keyword s) | Some (Wire.String s) -> s
                | _ -> "")
            | None -> ""
          in
          Dialogs_state.open_ui_request
            { Dialogs_state.ur_id = id
            ; ur_reason = reason
            ; ur_reject = (fun () -> reject id)
            }
      | "native-save-e2ee-password" | "native-get-e2ee-password"
      | "native-delete-e2ee-password" ->
          let payload = match Wire.get w "payload" with
            | Some payload -> payload
            | None -> invalid_arg "Missing keychain request payload" in
          (let* result = Platform.keychain_request action payload in
           resolve id result;
           Js.Promise.resolve ())
          |> Js.Promise.catch (fun _ ->
               reject ~payload:(Wire.Map
                 [ Wire.kw "code", Wire.String "db-sync/keychain-error" ]) id;
               Js.Promise.resolve ())
          |> ignore
      | "read-import-file" ->
          (match !read_import_file_handler with
           | None -> reject id
           | Some handler ->
             let path =
               match Wire.get w "payload" with
               | Some p ->
                 (match Wire.map_get_string p "path" with
                  | Some path -> path
                  | None -> "")
               | None -> ""
             in
             if path = "" then reject id
             else
               (let* result = handler path in
                resolve id result;
                Js.Promise.resolve ())
               |> Js.Promise.catch (fun _error ->
                    Ui_services.log_error_message "read-import-file failed";
                    reject id;
                    Js.Promise.resolve ())
               |> ignore)
      | _ ->
          reject
            ~payload:(Wire.Map [ (Wire.kw "code", Wire.kw "unsupported-ui-action") ])
            id)
  | _ -> ()

(* -- e2ee password modal (components/e2ee.cljs) -- *)

let submit r two warn pw1 pw2 =
  let pw = Lui_elements.get_state pw1 in
  if String.length pw = 0 then ()
  else if two && pw <> Lui_elements.get_state pw2 then
    Runtime.signal_set warn true
  else (
    resolve r.Dialogs_state.ur_id
      (Wire.Map [ (Wire.kw "password", Wire.String pw) ]);
    Dialogs_state.clear_ui_request ())

(* cljs shui/toggle-password: the eye button toggles the field between
   password and text once it has content *)
let pw_input ?height ?label ctx ~key ~placeholder ~autofocus ~value ~on_enter =
  let visible = Signal.state ctx.Lui_ui.ui_scheduler false in
  let field =
    (* the kind itself switches (secure_field <-> text_field), so this
       branch is structural — a reactive prop can't express it *)
    reactive
      (fun vis ->
        let ctor = if vis then Ui_components.text_field else Ui_components.secure_field in
        ctor ~key:(key ^ "-i")
          ~style_class:"form-input" ~grow:1. ~min_width:0
          ?height ?label ~placeholder ~autofocus
          ~text_signal:(Signal.value value)
          ~on_input:(fun text -> Signal.set value text)
          ~on_submit:(fun _ -> on_enter ())
          [])
      (Signal.value visible)
  in
  Ui_components.with_props [ Ui_components.Prop.position `relative ]
    (row ~key ~style_class:"ls-toggle-password-input" ~cross:`center
       ~container_relative_frame:`horizontal
       [ field
       ; if_
           ~test:
             (Logseq_el.own ctx
                (Signal.map (fun v -> v <> "") (Signal.value value)))
           (Ui_components.with_props
              [ Ui_components.Prop.position `absolute
              ; Ui_components.Prop.inset_right 4.
              ; Ui_components.Prop.inset_top 6.
              ; Ui_components.Prop.opacity 0.6
              ; Ui_components.Prop.hover_opacity 1.
              ; Ui_components.Prop.cursor `pointer ]
              (Ui_components.icon_button ~key:(key ^ "-eye") ~variant:`ghost
                 ~style_class:"ls-eye-btn"
                 ~label:(I18n.t "encryption/toggle-password-visibility")
                 ~icon:(reactive
                          (fun vis -> if vis then `app "eye-off" else `app "eye")
                          (Signal.value visible))
                 ~on_press:(fun _ ->
                   Runtime.signal_set visible (not (Runtime.signal_get visible)))
                 []))
       ])

let view (r : Dialogs_state.ui_request) : t =
 Lui_elements.scoped (fun ctx ->
  let warn = Signal.state ctx.Lui_ui.ui_scheduler false in
  let pw1 = Signal.state ctx.Lui_ui.ui_scheduler "" in
  let pw2 = Signal.state ctx.Lui_ui.ui_scheduler "" in
  (* cljs: reason :decrypt-user-rsa-private-key -> single input *)
  let two = r.Dialogs_state.ur_reason <> "decrypt-user-rsa-private-key" in
  let submit_now () = submit r two warn pw1 pw2 in
  let title, extra =
    if two
    then ((I18n.t "encryption/set-password-title"), " encryption-password")
    else ((I18n.t "encryption/enter-password-title"), "")
  in
  (* dialog kind supplies the card chrome; the ls-dialog-layer cover
     popover supplies the scrim and Escape dispatch *)
  (* Shared typed spacing and width also reach the native host. *)
  (Ui_components.dialog ~key:"e2ee-dlg" ~padding:16 ~gap:32 ~width:(fun _ -> 672.)
    ~style_class:("e2ee-password-modal-content" ^ extra)
    ~data_attrs:
      [ ("aria-modal", "true"); ("aria-labelledby", "ls-e2ee-title") ]
    [ text ~key:"t" ~style_class:"ls-e2ee-title" ~value:title
        ~font_size:"1.5rem" ~font_weight:500
        ~accessibility_identifier:"ls-e2ee-title" []
    ; column ~key:"f" ~style_class:"ls-e2ee-form" ~gap:16
        ( [ pw_input ctx ~key:"p1" ~value:pw1 ~autofocus:true
              ~placeholder:(I18n.t "encryption/enter-password")
              ~on_enter:submit_now ]
        @ ( if two
            then
              [ pw_input ctx ~key:"p2" ~value:pw2
                  ~autofocus:false
                  ~placeholder:(I18n.t "encryption/enter-password-again")
                  ~on_enter:submit_now
              ; if_ ~test:(Signal.value (warn))
                  (text ~key:"mm"
                     ~style_class:"ls-warn-text"
                     ~font_size:"0.875rem"
                     ~foreground:"var(--lx-yellow-10, hsl(45 93% 40%))"
                     ~value:(I18n.t "encryption/password-not-matched")
                     [])
              ]
            else [] )
        @ [ row ~gap:8
              [ Ui_components.button ~key:"s" ~variant:`primary
                  ~text:(I18n.t "ui/submit")
                  ~on_press:(fun _ -> submit_now ()) []
              ; (if two then Logseq_el.nothing
                 else
                   Ui_components.button ~key:"cancel" ~variant:`outline
                     ~text:(I18n.t "ui/cancel")
                     ~on_press:(fun _ -> Dialogs_state.close_top ()) [])
              ] ]
          )
    ]))
