(* Keep older notifications first so the renderer stacks the newest last. *)

open Lui_elements

let toast_kind_class (k : string) : string =
  match k with
  | "success" | "error" | "warning" | "info" -> k
  | _ -> "info"

(* Canonical status assets from notification.cljs. *)
let toast_icon (k : string) : icon =
  `app (match k with
    | "success" -> "circle-check"
    | "warning" -> "alert-circle"
    | "error" -> "circle-x"
    | _ -> "info-circle")

(* status-icon colors, from the dropped .ui__toast-status-icon.<kind>
   rules *)
let toast_icon_color (k : string) : string =
  match k with
  | "success" -> "var(--rx-green-09-alpha, var(--lx-green-09, hsl(142 71% 45%)))"
  | "warning" -> "var(--rx-yellow-10-alpha, var(--lx-yellow-10, hsl(45 93% 40%)))"
  | "error" -> "var(--rx-red-10-alpha, var(--lx-red-10, hsl(359 82% 48%)))"
  | _ -> "var(--rx-blue-09-alpha, var(--lx-blue-09, hsl(208 93% 48%)))"

let toast_item (t : Model.toast) : t =
  let kind = toast_kind_class t.toast_kind in
  let reserved = t.toast_key = Some Toast.reserved_graph_name_key in
  let duration =
    Option.value t.toast_duration ~default:(
    if kind = "error" || Option.is_some t.toast_code then 0
    else if kind = "warning" then 5000
    else if t.toast_key = None then 1500 else 2000)
  in
  let dismiss () = Toast.dismiss t.toast_id in
  let status =
    icon ~key:"ti-icon" ~name:(toast_icon kind) ~width:20 ~height:20
      ~margin_top:6 ~foreground:(toast_icon_color kind) [] in
  let control key icon label action =
    Ui_components.icon_button ~key ~variant:`ghost ~size:`icon
      ~width:32 ~height:32 ~corner_radius:6
      ~foreground:"color-mix(in oklab, var(--lui-c-foreground) 50%, transparent)"
      ~label ~on_press:(fun _ -> action ()) ~icon:(`app icon) [] in
  let close =
    let dismiss_button = control "ti-close" "x" (I18n.t "ui/close") dismiss in
    match t.toast_code with
    | Some _ -> dismiss_button
    | None ->
        row ~gap:0
          [ control "ti-copy" "copy" (I18n.t "ui/copy-to-clipboard")
              (fun () -> Ui_services.clipboard_copy t.toast_text)
          ; dismiss_button ] in
  let content, body_action =
    match t.toast_code with
    | None when reserved ->
        (match String.split_on_char '\n' t.toast_text with
         | title :: rows ->
             column ~key:"ti-reserved" ~gap:8 ~margin_top:8 ~margin_bottom:4
               [ text ~line_height:"1.5" ~value:title []
               ; column ~gap:4
                   (List.mapi (fun i line ->
                      row ~key:(string_of_int i) ~gap:9 ~cross:`start
                        [ text ~value:{js|◦|js} []
                        ; text ~grow:1. ~min_width:0 ~value:line [] ])
                       rows) ], None
         | [] -> assert false)
    | None ->
        text ~key:"ti-desc" ~white_space:`pre_line
          ~foreground:"var(--ls-primary-text-color)" ~value:t.toast_text [], None
    | Some (Model.Link url) ->
        link ~url ~target:`blank ~label:t.toast_text
          [text ~grow:1. ~min_width:0 ~value:t.toast_text []], None
    | Some (Model.Code code) ->
        let code_view =
          text ~as_:`Pre ~key:"ti-data" ~style_class:"code"
            ~white_space:`pre_wrap [text ~value:t.toast_text []] in
        let copy =
          Ui_components.button ~variant:`default ~size:`sm
            ~text:(I18n.t "ui/copy-to-clipboard")
            ~on_press:(fun _ -> Ui_services.clipboard_copy code.code_text) [] in
        code_view, Some (if code.code_copy_first then `Before copy else `After copy) in
  let body = Ui_components.with_props
      [ Ui_components.Prop.font_size "0.875rem"
      ; Ui_components.Prop.line_height "1.25rem"
      ; Ui_components.Prop.user_select `text
      ; Ui_components.Prop.opacity 0.9 ] content in
  toast ~key:("toast-" ^ string_of_int t.toast_id)
    ~padding:12 ~data_attrs:["role", "dialog"] ~duration ~label:t.toast_text
    ~on_dismiss:dismiss ~style_class:kind
    [toast_content ~status ~close ?body_action [column ~padding_vertical:6 [body]]]

let render (ms : Model.t Signal.signal) : t =
  keyed ~source:(reactive (fun m -> List.rev m.Model.toasts) ms)
    ~key:(fun t -> t.Model.toast_id) ~cmp:Int.compare
    ~mount:(fun toast_signal -> toast_item (Signal.get toast_signal))
