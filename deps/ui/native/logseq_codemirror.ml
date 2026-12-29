(* ported from deps/ui/src/extension/logseq_codemirror.ml — adds the
   native profiles so logseq-codemirror registers on the native
   backends *)
(* logseq-codemirror extension — host-side CodeMirror embed.

   The web adapter owns the CodeMirror mount/unmount lifecycle (block
   role mounts the vendored CM5 on an interior textarea; query role
   builds the fake-CM contenteditable surface). On the native backends
   the extension shares its event schema with the OCaml host.

   Emits one event kind:
     cm-event {name: string (required), value/key: string (optional)} *)

open Lui_protocol
open Lui_elements

let identifier = "logseq-codemirror"

let web_profile =
  { Lui_protocol.profile_os = WebOS; Lui_protocol.profile_host = WebHost }


let native_profile =
  { Lui_protocol.profile_os = MacOS; Lui_protocol.profile_host = GenericHost }

let native_profiles =
  [ native_profile
  ; { Lui_protocol.profile_os = LinuxOS; Lui_protocol.profile_host = GenericHost }
  ; { Lui_protocol.profile_os = WindowsOS
    ; Lui_protocol.profile_host = GenericHost
    }
  ]

let schema =
  Lui_extension.component identifier
    (web_profile :: native_profiles)
    false (* interior is adapter-owned; no LUI children *)
    []
    [ Lui_extension.property "uuid" Lui_extension.StringScalar false None
    ; Lui_extension.property "lang" Lui_extension.StringScalar false None
    ; Lui_extension.property "value" Lui_extension.StringScalar false None
    ; Lui_extension.property "read-only" Lui_extension.BoolScalar false
        None
    ; Lui_extension.property "source-role" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ; Lui_extension.property "instance-key" Lui_extension.StringScalar false
        None
    ]
    [ Lui_extension.event "cm-event"
        [ Lui_extension.event_field "name" Lui_extension.StringScalar
            true
        ; Lui_extension.event_field "value" Lui_extension.StringScalar
            false
        ; Lui_extension.event_field "key" Lui_extension.StringScalar
            false
        ]
    ]

let register registry =
  Lui_extension.register_component registry schema

let string_of_wire = function StringValue s -> s | _ -> ""

open Native_code_backend

let mounts = ref []

let projected_text node =
  Option.bind (current ()) (fun backend -> backend.projected_text node)

let folding ~node text =
  Option.bind (current ()) (fun backend -> backend.folding ~node text)

let highlighting ~node text =
  match current () with
  | Some backend -> backend.highlighting ~node text
  | None -> [||]

let has_focus ~node =
  Option.exists (fun backend -> backend.has_focus ~node) (current ())

let navigates node =
  Option.exists (fun backend -> backend.navigates ~node) (current ())

let bracket_marks ~node text =
  match current () with
  | Some backend -> backend.bracket_marks ~node text
  | None -> []

let sync_window_focus () =
  Option.iter (fun backend -> backend.sync_window_focus ()) (current ())

let dispose_mounted () =
  Option.iter (fun backend -> backend.dispose_mounted ()) (current ())

let layout ~rect_of ~scale ~viewport_size ~focused =
  Option.exists (fun backend -> backend.layout ~rect_of ~scale ~viewport_size ~focused)
    (current ())

let unfold_placeholder ~node ~first =
  Option.iter (fun backend -> backend.unfold_placeholder ~node ~first) (current ())

let line_count node =
  Option.bind (current ()) (fun backend -> backend.line_count node)

let wraps node =
  Option.bind (current ()) (fun backend -> backend.wraps node)

let accessibility_snapshot store node =
  Option.bind (current ()) (fun backend -> backend.accessibility_snapshot store node)

let accessibility_edit ui store node before ?edit ~anchor ~head () =
  Option.bind (current ()) (fun backend ->
    backend.accessibility_edit ui store node before ?edit ~anchor ~head ())

let accessibility_fold ui store node ~unfold =
  Option.exists (fun backend -> backend.accessibility_fold ui store node ~unfold) (current ())

let connect_mounted ?invalidate ?invalidate_layout ?pending_autosave_revision
    ~application ui store ~window_focused ~with_entry =
  let backend =
    match current () with
    | Some _ as backend -> backend
    | None ->
        if List.exists (fun mount -> mount.application == application) !mounts then
          Some (load ())
        else None
  in
  Option.iter (fun backend ->
    backend.connect_mounted !mounts ?invalidate ?invalidate_layout ?pending_autosave_revision
      ~application ui store ~window_focused ~with_entry) backend

let line_separator value =
  match String.index_opt value '\r', String.index_opt value '\n' with
  | Some cr, Some lf when lf = cr + 1 -> "\r\n"
  | Some cr, Some lf when cr < lf -> "\r"
  | Some _, None -> "\r"
  | _ -> "\n"

let mount_editor context node ~uuid ~instance_key ~lang ~value ~read_only ~publish ~mirror_source
    ~notify_focus ~key_event ~navigate =
  let application = context.Lui_ui.ui_application in
  let os = context.Lui_ui.ui_profile.profile_os in
  let mount =
    { application; node; os; uuid; instance_key; lang; value; line_separator = line_separator value;
      read_only; publish; mirror_source; notify_focus; key_event; navigate } in
  mounts := mount :: !mounts;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    mounts := List.filter (fun current -> current != mount) !mounts)

(* [cm ~source_role ...] — "block" and "query-code" use code editors. "query" edits DSL. on_event
   receives the decoded cm-event fields: ~name, ~value, ~key.

   The SDL host connects mounted block textareas to CodeMirror. Calc output
   follows accepted editor revisions as a sibling in the retained tree.
   Query sources use the extension contract. *)
let extension_cm ?key ?(uuid = "") ?(lang = "") ?(value = "")
    ?(read_only = false) ?(source_role = "block") ?(id = "")
    ?(style_class = "") ?on_event () : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_ui.extension context identifier in
  Option.iter (Lui_ui.key context node) key;
  Lui_ui.extension_property context node "uuid" (StringValue uuid);
  if lang <> "" then
    Lui_ui.extension_property context node "lang" (StringValue lang);
  Lui_ui.extension_property context node "value" (StringValue value);
  if read_only then
    Lui_ui.extension_property context node "read-only" (BoolValue true);
  Lui_ui.extension_property context node "source-role"
    (StringValue source_role);
  if id <> "" then
    Lui_ui.extension_property context node "accessibility-identifier"
      (StringValue id);
  if style_class <> "" then
    Lui_ui.extension_property context node "style-class"
      (StringValue style_class);
  Option.iter
    (fun handler ->
      Lui_ui.on_event context node (fun raw ->
          match raw with
          | ExtensionEvent (_, ident, "cm-event", values)
            when ident = identifier ->
              let field name =
                Option.map string_of_wire (String_map.find_opt name values)
              in
              handler ~name:(Option.value (field "name") ~default:"")
                ~value:(field "value") ~key:(field "key")
          | _ -> ()))
    on_event;
  (match parent with
   | Some p -> Lui_ui.append context p node
   | None -> ());
  node)

(* File-route editor surface. Unlike block code, file content is owned by
   the file controller and commits on blur; the native backend still owns
   the editor behavior inside the textarea. *)
let file_editor ?key ?(uuid = "") ?(lang = "") ?(value = "")
    ?(id = "") ?(style_class = "") ?on_input ?on_commit () =
 Lui_elements.custom (fun context parent ->
  let native = Lui_ui.host context = GenericHost in
  let source = Signal.state context.Lui_ui.ui_scheduler value in
  let accessibility_identifier = if id = "" then None else Some id in
  let style_class = if style_class = "" then None else Some style_class in
  let publish next =
    Signal.set source next;
    Option.iter (fun handler -> handler next) on_input
  in
  let data_attrs =
    (if lang = "" then [] else [ ("data-lang", lang) ])
    @ if native then [ ("data-native-code-editor", "true") ] else []
  in
  let editor =
    Lui_elements.textarea ?key ~grow:1.0 ~text:value
      ?accessibility_identifier ?style_class
      ~submit_on_blur:(Option.is_some on_commit)
      ~data_attrs ~on_input:publish ?on_submit:on_commit []
  in
  match parent with
  | Some p ->
      let node = Lui_elements.mount context ?parent:(Some p) editor in
      if native then begin
        Lui_ui.focus_shadow context node "none";
        Lui_ui.font_family context node "Fira Code, Monaco, Menlo, Consolas, monospace";
        Lui_ui.font_size context node "14px";
        Lui_ui.line_height context node "1.45";
        mount_editor context node ~uuid ~instance_key:("file-" ^ uuid ^ "-" ^ id) ~lang ~value ~read_only:false
          ~mirror_source:(fun next -> Signal.set source next)
          ~publish:(fun next -> publish next; Host.enqueue (fun () -> ()))
          ~notify_focus:(fun _ -> ())
          ~key_event:None ~navigate:None
      end;
      node
  | None -> invalid_arg "logseq-codemirror file surface requires a parent")

let cm ?key ?(uuid = "") ?(instance_key = "") ?(lang = "") ?(value = "")
    ?(read_only = false) ?(source_role = "block") ?(id = "") ?(style_class = "")
    ?on_event ()
    : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  if source_role <> "block" && source_role <> "query-code" then
    Lui_elements.mount context ?parent (extension_cm ?key ~uuid ~lang ~value ~read_only ~source_role ~id
      ~style_class ?on_event ())
  else
    let native = Lui_ui.host context = GenericHost in
    let source = Signal.state context.Lui_ui.ui_scheduler value in
    let accessibility_identifier =
      if id <> "" then Some id
      else if uuid <> "" then Some ("edit-block-" ^ uuid)
      else None
    in
    let style_class = if style_class = "" then None else Some style_class in
    let publish next =
      Signal.set source next;
      Option.iter (fun handler -> handler ~name:"input" ~value:(Some next) ~key:None)
        on_event in
    let data_attrs =
      ("data-lang", lang) ::
      (if native then [ ("data-native-code-editor", "true") ] else [])
    in
    let editor =
      Lui_elements.textarea ?key ~grow:1.0 ~text:value ~read_only
        ~autofocus:(source_role = "query-code")
        ?accessibility_identifier ?style_class
        ~data_attrs ~on_input:publish
        ~on_navigation_key:(fun nav ->
          if nav.key = "Enter" && nav.shift then
            match on_event with
            | Some handler ->
                handler ~name:"key" ~value:(Some (Signal.get_state source))
                  ~key:(Some "Shift-Enter")
            | None -> ())
        []
    in
    match parent with
    | Some p ->
        let node = Lui_elements.mount context ?parent:(Some p) editor in
        if native then begin
          Lui_ui.focus_shadow context node "none";
          Lui_ui.font_family context node "Fira Code, Monaco, Menlo, Consolas, monospace";
          Lui_ui.font_size context node "14px";
          Lui_ui.line_height context node "1.45";
          mount_editor context node ~uuid ~instance_key ~lang ~value ~read_only
            ~mirror_source:(fun next -> Signal.set source next)
            ~publish:(fun next -> publish next; Host.enqueue (fun () -> ()))
            ~notify_focus:(fun focused ->
              Option.iter (fun handler ->
                handler ~name:(if focused then "focus" else "blur") ~value:None ~key:None)
                on_event)
            ~key_event:(Option.map (fun handler ~key ~source ->
              handler ~name:"key" ~value:(Some source) ~key:(Some key)) on_event)
            ~navigate:(Option.bind on_event (fun handler ->
              if source_role <> "block" then None
              else Some (fun ~up ~line_prefix ->
                handler ~name:(if up then "navigate-up" else "navigate-down")
                  ~value:None ~key:(Some line_prefix))))
        end;
        if lang = "calc" then begin
          let output =
            reactive
              (fun source ->
                let source =
                  if String.contains source '\r' then
                    (load ()).normalize_source source
                  else source
                in
                Render_calc.output_el source)
              (Signal.value source)
          in
          ignore (Lui_elements.mount context ?parent:(Some p) output)
        end;
        p
    | None -> invalid_arg "logseq-codemirror block surface requires a parent")
