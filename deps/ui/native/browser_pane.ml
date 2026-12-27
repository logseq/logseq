(* Trusted browser pane chrome and its typed native extension contract. *)

open Lui_protocol
open Lui_elements

let identifier = "logseq-browser"

let request_page_focus : (int -> unit) ref = ref ignore

let compact_url url =
  let uri = Uri.of_string url in
  match Uri.host uri, Uri.port uri with
  | Some host, Some port -> Printf.sprintf "%s:%d" host port
  | Some host, None -> host
  | _ -> url

let native_profiles =
  [ { profile_os = MacOS; profile_host = GenericHost }
  ; { profile_os = LinuxOS; profile_host = GenericHost }
  ; { profile_os = WindowsOS; profile_host = GenericHost }
  ]

let schema =
  Lui_extension.component identifier native_profiles false []
    [ Lui_extension.property "leaf-id" Lui_extension.IntScalar true None
    ; Lui_extension.property "repo" Lui_extension.StringScalar false None
    ; Lui_extension.property "url" Lui_extension.StringScalar true None
    ; Lui_extension.property "command" Lui_extension.StringScalar false None
    ; Lui_extension.property "grow" Lui_extension.FloatScalar false None
    ; Lui_extension.property "width" Lui_extension.StringScalar false None
    ; Lui_extension.property "min-height" Lui_extension.FloatScalar false None
    ; Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ]
    [ Lui_extension.event "browser-event"
        [ Lui_extension.event_field "kind" Lui_extension.StringScalar true
        ; Lui_extension.event_field "url" Lui_extension.StringScalar true
        ; Lui_extension.event_field "committed-url" Lui_extension.StringScalar true
        ; Lui_extension.event_field "can-back" Lui_extension.BoolScalar true
        ; Lui_extension.event_field "can-forward" Lui_extension.BoolScalar true
        ; Lui_extension.event_field "loading" Lui_extension.BoolScalar true
        ; Lui_extension.event_field "error" Lui_extension.StringScalar false
        ]
    ]

let register registry = Lui_extension.register_component registry schema

type navigation = {
  can_back : bool;
  can_forward : bool;
  loading : bool;
}

let ascii_whitespace value =
  String.exists
    (function ' ' | '\t' | '\r' | '\n' | '\011' | '\012' -> true | _ -> false)
    value

let valid_http_url value =
  if value = "" || ascii_whitespace value then false
  else
    let uri = Uri.of_string value in
    match Option.map String.lowercase_ascii (Uri.scheme uri), Uri.host uri with
    | Some ("http" | "https"), Some host -> host <> ""
    | _ -> false

let normalize_url raw =
  let input = String.trim raw in
  if input = "" then Error `Empty
  else
    let candidate =
      if Str_util.starts_with_ci input "http://"
         || Str_util.starts_with_ci input "https://"
         || Str_util.contains input "://"
      then input
      else "https://" ^ input
    in
    if valid_http_url candidate then Ok candidate else Error `Invalid

let initial_url value =
  if value = "" then ""
  else match normalize_url value with Ok url -> url | Error _ -> ""

module L = Layout_model

let commit_url repo leaf_id url =
  if valid_http_url url then
    Option.iter (fun (st : Layout_state.t) ->
      if st.repo = Some repo && !Runtime.current_repo = Some repo then
        let layout = Runtime.signal_get st.layout in
        match L.find_leaf_in layout leaf_id with
        | Some { payload = L.Browser previous; _ } when previous <> url ->
            Runtime.signal_set st.layout (L.replace_payload layout leaf_id (L.Browser url));
            Layout_state.flush_persist st
        | _ -> ()) !Layout_state.st_ref

let retains_leaf leaf_id =
  let matches (leaf : L.leaf) =
    leaf.leaf_id = leaf_id &&
    match leaf.payload with L.Browser _ -> true | _ -> false in
  match !Layout_state.st_ref with
  | Some st when Core_plugins.enabled Browser (Runtime.model ()) ->
    let layout = Runtime.signal_get st.Layout_state.layout in
    List.exists (fun (w : L.workspace) ->
      List.exists matches (L.workspace_leaves w) ||
      List.exists (fun (f : L.floating) -> matches f.flo_leaf) w.floating)
      layout.workspaces
  | _ -> false

let string_of_wire = function StringValue value -> value | _ -> ""

let bool_of_wire = function BoolValue value -> value | _ -> false

let wire_string_signal context source =
  Logseq_el.own context (Signal.map (fun value -> StringValue value) source)

let browser_surface leaf_id repo target command_s navigation failure =
  Lui_elements.custom (fun context parent ->
    let node = Lui_ui.extension context identifier in
    Lui_ui.key context node (Printf.sprintf "browser-%d-webview" leaf_id);
    Lui_ui.extension_property context node "leaf-id" (IntValue leaf_id);
    if repo <> "" then
      Lui_ui.extension_property context node "repo" (StringValue repo);
    Lui_ui.extension_property_signal context node "url"
      (wire_string_signal context (Signal.value target));
    Lui_ui.extension_property_signal context node "command"
      (wire_string_signal context command_s);
    Lui_ui.extension_property context node "grow" (FloatValue 1.);
    Lui_ui.extension_property context node "min-height" (FloatValue 0.);
    Lui_ui.extension_property context node "width" (StringValue "100%");
    Lui_ui.extension_property context node "accessibility-identifier"
      (StringValue (Printf.sprintf "browser-%d-webview" leaf_id));
    Lui_ui.on_event context node (fun raw ->
      match raw with
      | ExtensionEvent (_, event_identifier, "browser-event", values)
        when event_identifier = identifier ->
        let field name = String_map.find_opt name values in
        let string_field name =
          Option.value (Option.map string_of_wire (field name)) ~default:""
        in
        let bool_field name =
          Option.fold ~none:false ~some:bool_of_wire (field name)
        in
        let kind = string_field "kind" in
        let url = string_field "url" in
        Signal.set navigation
          { can_back = bool_field "can-back"
          ; can_forward = bool_field "can-forward"
          ; loading = bool_field "loading"
          };
        (match kind with
         | "commit" when valid_http_url url ->
           Signal.set target url;
           Signal.set failure None;
           commit_url repo leaf_id url
         | "error" ->
           Signal.set failure (Some (if valid_http_url url then url else Runtime.signal_get target));
           Signal.set target (string_field "committed-url")
         | "stop" -> Signal.set target url
         | "navigate" -> Signal.set failure None
         | _ -> ())
      | _ -> ());
    (match parent with
     | Some parent -> Lui_ui.append context parent node
     | None -> ());
    node)

let nav_button key icon label ~accessibility_identifier ?disabled_signal on_press =
  Ui_navigation.toolbar_button ~key ~accessibility_identifier ~label ~icon
    ?disabled_signal (fun () -> on_press ())

let view ~frame leaf_id initial =
  Lui_elements.scoped (fun context ->
    let initial = initial_url initial in
    let draft = Signal.state context.Lui_ui.ui_scheduler None in
    let failure = Signal.state context.Lui_ui.ui_scheduler None in
    let target = Signal.state context.Lui_ui.ui_scheduler initial in
    let command = Signal.state context.Lui_ui.ui_scheduler "0" in
    let navigation =
      Signal.state context.Lui_ui.ui_scheduler
        { can_back = false; can_forward = false; loading = false }
    in
    let error = Signal.state context.Lui_ui.ui_scheduler "" in
    let draft_s = Signal.value draft in
    let target_s = Signal.value target in
    let command_s = Signal.value command in
    let navigation_s = Signal.value navigation in
    let error_s = Signal.value error in
    let command_seq = ref 0 in
    let send_command action =
      incr command_seq;
      Signal.set command (Printf.sprintf "%d:%s" !command_seq action)
    in
    let navigate url =
      Signal.set failure None;
      Signal.set error "";
      Signal.set draft None;
      if Runtime.signal_get target = url then send_command "navigate"
      else Signal.set target url;
      !request_page_focus leaf_id
    in
    let submit () =
      let input = match Runtime.signal_get draft with
        | Some value -> value
        | None -> Runtime.signal_get target in
      match normalize_url input with
      | Ok url -> navigate url
      | Error _ -> Signal.set error (I18n.t "browser/invalid-url")
    in
    let edit focused =
      Signal.set draft (if focused then Some (Runtime.signal_get target) else None);
      Signal.set error ""
    in
    let surface () =
      browser_surface leaf_id
        (Option.value !Runtime.current_repo ~default:"")
        target command_s navigation failure
    in
    let start =
      column ~key:"browser-start" ~grow:1. ~min_height:0 ~main:`center ~cross:`center
        [ if_ ~test:(reactive Option.is_none (Signal.value failure))
          (text ~key:"browser-start-copy" ~value:(I18n.t "browser/start") ~padding_horizontal:16
            ~foreground:"hsl(var(--muted-foreground))" ~font_size:"0.875rem" []) ]
    in
    let toolbar =
      row ~key:"browser-toolbar" ~grow:1. ~min_width:0 ~height:32 ~gap:2
          ~padding_horizontal:2 ~cross:`center
          ~style_class:"cp__browser-toolbar"
          [ nav_button "back" "arrow-left" (I18n.t "browser/back")
              ~accessibility_identifier:(Printf.sprintf "browser-%d-back" leaf_id)
              ~disabled_signal:(reactive (fun nav -> not nav.can_back) navigation_s)
              (fun () -> send_command "back")
          ; nav_button "forward" "arrow-right" (I18n.t "browser/forward")
              ~accessibility_identifier:(Printf.sprintf "browser-%d-forward" leaf_id)
              ~disabled_signal:(reactive (fun nav -> not nav.can_forward) navigation_s)
              (fun () -> send_command "forward")
          ; reactive ~equal:(fun a b -> a.loading = b.loading) (fun nav ->
              if nav.loading then
                nav_button "stop" "x" (I18n.t "browser/stop")
                  ~accessibility_identifier:(Printf.sprintf "browser-%d-stop" leaf_id)
                  (fun () -> send_command "stop")
              else
                nav_button "reload" "refresh" (I18n.t "browser/reload")
                  ~accessibility_identifier:(Printf.sprintf "browser-%d-reload" leaf_id)
                  ~disabled_signal:(reactive (fun url -> url = "") target_s)
                  (fun () -> send_command "reload")) navigation_s
          ; Ui_components.with_props [Ui_components.Prop.overflow `hidden]
              (row ~on_focus_within:edit ~grow:1. ~min_width:0 ~width:0 ~height:32 ~cross:`center ~padding_horizontal:2
                [Ui_components.with_props
              [Ui_components.Prop.focus_shadow Ui_navigation.field_focus;
               Ui_components.Prop.focus_within_background Ui_navigation.field_active]
              (Ui_components.input ~key:"address" ~autofocus:(initial = "") ~grow:1. ~min_width:0 ~height:28
              ~padding_horizontal:12 ~padding_vertical:0 ~corner_radius:14
              ~style:(Slot_style.typography ~font_size:"0.8125rem" ()) ~border_width:0 ~background:Ui_navigation.field_background
              ~accessibility_identifier:(Printf.sprintf "browser-%d-address" leaf_id)
              ~label:(I18n.t "browser/address-label")
              ~placeholder:(I18n.t "browser/address-placeholder")
              ~text:(reactive (fun edit url -> match edit with Some value -> value | None -> compact_url url) draft_s target_s)
              ~on_input:(fun value ->
                Signal.set draft (Some value);
                if Runtime.signal_get error <> "" then Signal.set error "")
              ~on_submit:submit [])])
          ]
    in
    frame (Some toolbar) (
    column ~key:(Printf.sprintf "browser-pane-%d" leaf_id) ~grow:1. ~min_height:0
      ~style_class:"cp__browser-pane"
      [ if_ ~test:(reactive (fun message -> message <> "") error_s)
          (text ~key:"browser-url-error" ~foreground:"hsl(var(--destructive))"
             ~font_size:"0.75rem" ~padding_horizontal:8 ~padding_vertical:2
             ~value:(reactive Fun.id error_s) [])
      ; reactive (function
          | None -> box ~display:`none []
          | Some url ->
            row ~cross:`center ~padding_horizontal:8 ~gap:6
              [ text ~grow:1. ~min_width:0 ~font_size:"0.8125rem"
                  ~foreground:"hsl(var(--destructive))"
                  ~value:(I18n.t1 "browser/load-error" (compact_url url)) []
              ; Ui_components.button ~key:"retry" ~variant:`ghost ~size:`sm
                  ~text:(I18n.t "browser/retry")
                  ~accessibility_identifier:(Printf.sprintf "browser-%d-retry" leaf_id)
                  ~on_press:(fun () -> navigate url) [] ]) (Signal.value failure)
      ; reactive
          ~equal:(fun a b -> (a = "") = (b = ""))
          (fun url -> if url = "" then start else surface ())
          target_s
      ]))
