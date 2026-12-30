(* Create-a-new-graph dialog body (.new-graph): name input, Logseq Sync /
   E2EE checkboxes for RTC-eligible environments, Submit. Mirrors
   components/repo.cljs new-db-graph-inner: validation toasts +
   create-or-open-db via Graph.create_graph; the sync path calls the
   worker db-sync endpoints like the cljs flow does. *)

open Promise_ext
open Lui_elements

let if_ = Lui_elements.if_
module T = I18n

let toggle st =
  Signal.set st (not (Runtime.signal_get st));
  Runtime.flush ()

(* shui/checkbox — the kind draws its own check indicator *)
let checkbox ~key ~id ~checked ~on_toggle =
  Ui_components.checkbox ~key ~accessibility_identifier:id
    ~style_class:"ui__checkbox" ~checked_signal:checked
    ~on_toggle:(fun _ -> on_toggle ()) []

let checkbox_label ~key ~value ~on_press =
  Ui_components.with_props [Ui_components.Prop.opacity 0.7]
    (text ~key ~font_size:"0.875rem" ~value ~on_press [])

let key_session () =
  match Rtc_flows.user_uuid (), Ui_services.storage_get "refresh-token" with
  | Some _, Some token when token <> "" ->
      Option.map (fun session -> session, Rtc_ops.http_base ()) (Rtc_flows.graph_session ())
  | _ -> None

let same_session (a, base_a) (b, base_b) = a == b && base_a = base_b

let keys_ready = function
  | `Ready prepared ->
      Option.fold ~none:false ~some:(same_session prepared) (key_session ())
  | `Missing | `Preparing _ -> false

let needs_key_preparation cloud e2ee = Platform.desktop && cloud && e2ee

let submit name_st cloud e2ee keys creating prepare =
  let name = String.trim (Runtime.signal_get name_st) in
  let cloud = Runtime.signal_get cloud and e2ee = Runtime.signal_get e2ee in
  if name = "" || Runtime.signal_get creating
     || (needs_key_preparation cloud e2ee
         && match Runtime.signal_get keys with `Preparing _ -> true | _ -> false) then ()
  else if Graphs_ops.invalid_name name then
    Graphs_ops.warn_invalid_name name
  else if Graphs_ops.already_exists name then (
    Toast.error (T.already_exists name);
    Dialogs_state.close_named "new-graph")
  else (
    Signal.set creating true;
    Runtime.flush ();
    ignore
      (let* rsa_keys_ready =
         if cloud && e2ee then
           if Platform.desktop then
             if keys_ready (Runtime.signal_get keys) then Js.Promise.resolve true
             else prepare ()
           else Rtc_ops.prepare_rsa_keys ()
         else Js.Promise.resolve true
       in
       if not rsa_keys_ready then begin
         Signal.set creating false;
         Runtime.flush ();
         Js.Promise.resolve ()
       end else
         let* repo =
           if cloud then Graphs_ops.create_remote name e2ee
           else Graph.create_graph name
         in
         Graphs_ops.remember_open repo;
         Dialogs_state.close_named "new-graph";
         ignore (Graphs_ops.navigate_journal repo);
         Js.Promise.resolve ()))

let body (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let cloud = Signal.state ctx.ui_scheduler false in
  (* cljs new-db-graph-inner: graph-e2ee? defaults to true *)
  let e2ee = Signal.state ctx.ui_scheduler true in
  let creating = Signal.state ctx.ui_scheduler false in
  let name_st = Signal.state ctx.ui_scheduler "" in
  let keys = Signal.state ctx.ui_scheduler `Missing in
  let alive = ref true in
  Signal.on_dispose ctx.ui_scope (fun () -> alive := false);
  let prepare () =
    if needs_key_preparation (Runtime.signal_get cloud) (Runtime.signal_get e2ee) then
      match key_session (), Runtime.signal_get keys with
      | None, _ -> Js.Promise.resolve false
      | Some current, `Ready session when same_session current session ->
          Js.Promise.resolve true
      | Some current, `Preparing session when same_session current session ->
          Js.Promise.resolve false
      | Some session, _ ->
          Runtime.signal_set keys (`Preparing session);
          let* ready = Rtc_ops.prepare_rsa_keys () in
          if !alive then begin
            match Runtime.signal_get keys with
            | `Preparing current when same_session current session ->
                Runtime.signal_set keys (if ready then `Ready session else `Missing)
            | _ -> ()
          end;
          Js.Promise.resolve ready
    else Js.Promise.resolve true
  in
  let auth = Rtc_flows.auth_signal ctx in
  ignore (Signal.own ctx.ui_scope (Signal.subscribe ~emit_initial:false auth (fun _ -> ignore (prepare ()))));
  let select st () = toggle st; ignore (prepare ()) in
  let submit_now () = submit name_st cloud e2ee keys creating prepare in
  (Ui_components.with_props [Ui_components.Prop.padding_top 8;Ui_components.Prop.padding_bottom 4]
    (column ~key:"new-graph" ~style_class:"new-graph" ~gap:16 ~padding_horizontal:4
      [ (* cljs shui/input is h-10; .ui__input defaults to the 29px
           compact variant *)
        Ui_components.input ~key:"ng-in" ~style_class:"ui__input" ~height:40
          ~placeholder:(T.t "graph/name-placeholder")
          ~autofocus:true
          ~text_signal:(Signal.value name_st)
          ~on_input:(fun ev ->
            match ev with
            | v ->
                Runtime.signal_set name_st v)
          ~on_submit:(fun _ -> submit_now ())
          []
      ; (* cljs new-db-graph-inner gates this row on rtc-group? only —
           rtc-test mode must not invent a Sync checkbox master hides. *)
        (if Rtc_flows.rtc_group () then
           column ~key:"ng-rtc"
             [ row ~key:"ng-rtc-row" ~cross:`center ~gap:4
                 [ checkbox ~key:"rtc" ~id:"rtc-sync"
                     ~checked:(Signal.value cloud)
                     ~on_toggle:(select cloud)
                 ; checkbox_label ~key:"rtc-lbl"
                     ~value:(T.t "graph/use-sync-label")
                     ~on_press:(fun _ -> select cloud ())
                 ; if_ ~test:(Signal.value cloud)
                     (row ~key:"ng-e2ee-row"
                        ~margin_left:12 ~cross:`center ~gap:4
                        [ checkbox ~key:"e2ee" ~id:"rtc-graph-e2ee"
                            ~checked:(Signal.value e2ee)
                            ~on_toggle:(select e2ee)
                        ; checkbox_label ~key:"e2ee-lbl"
                            ~value:(T.t "graph/encrypt-data-label")
                            ~on_press:(fun _ -> select e2ee ())
                        ])
                 ]
             ]
         else box ~key:"ng-no-rtc" ~display:`none [])
      ; Ui_components.button ~key:"ng-submit" ~variant:`primary
             ~text:(T.t "ui/submit")
             ~disabled:(reactive (fun creating cloud e2ee keys _ ->
                 creating
                 || (needs_key_preparation cloud e2ee
                     && match keys with `Preparing _ -> true | _ -> false))
               (Signal.value creating) (Signal.value cloud) (Signal.value e2ee) (Signal.value keys) auth)
             ~on_press:(fun _ -> submit_now ())
             []
      ])))
