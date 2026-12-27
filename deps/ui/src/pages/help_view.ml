open Lui_elements

let t = I18n.t

let open_shortcuts () = Dialogs_state.open_ "shortcuts"

let build_details () = scoped (fun ctx ->
  let scope = ctx.Lui_ui.ui_scope in
  let version = I18n.tf "help/version" [Version.app] in
  let revision = Version.revision () in
  let label, revision_line = match revision with
    | "" -> t "help/copy-version", None
    | rev -> t "help/copy-version-and-revision", Some (I18n.tf "help/revision" [rev]) in
  let payload = String.concat "\n" (version :: Option.to_list revision_line) in
  let copied = Signal.state ctx.ui_scheduler false in
  let request = Ui_effect.request () in
  let copy () =
    let ticket = Ui_effect.issue request in
    let current () = Ui_effect.is_current request ticket in
    Runtime.signal_set copied false;
    let write = try Ui_services.clipboard_write_text payload with exn -> Ui_task.reject exn in
    Ui_effect.task ~scope write
      ~ok:(fun () -> if current () then begin
        Runtime.signal_set copied true;
        ignore (Ui_effect.timeout ~scope 1600 (fun () ->
          if current () then Runtime.signal_set copied false))
      end)
      ~error:(fun _ -> if current () then Toast.error (t "help/copy-version-error")) in
  let action id ~label ~tooltip ~on_press icon_el value =
    Ui_components.with_props
      [Ui_components.Prop.hover_background "var(--ls-tertiary-background-color, var(--rx-gray-05))"]
      (Ui_components.button ~key:id ~accessibility_identifier:id
         ~text:"" ~label ~tooltip ~variant:`ghost ~on_press
         ~min_width:0 ~height:32 ~min_height:32 ~main:`start ~cross:`center
         ~gap:12 ~padding_horizontal:12 ~corner_radius:7
         [icon_el; text ~value ~font_size:"12px" ~font_weight:400 ~line_height:"16px"
            ~foreground:Ui_components.control_secondary ~text_alignment:`start ~truncate:true []]) in
  let copy_icon = icon ~point_size:18
      ~foreground:(reactive (fun ok -> if ok then "var(--rx-green-11)" else Ui_components.control_secondary)
        (Signal.value copied))
      ~name:(reactive (fun ok -> Icons.name_ref (if ok then "check" else "copy")) (Signal.value copied)) [] in
  let copy_button = action "hm-copy-version" ~label:(label ^ " " ^ payload)
      ~tooltip:label ~on_press:copy copy_icon version in
  column ~key:"hm-ft" ~min_width:0
    (copy_button :: Option.to_list (Option.map (fun line ->
       let url = "https://github.com/logseq/logseq/commit/" ^ revision in
       action "hm-revision" ~label:line ~tooltip:url ~on_press:(fun () -> Ui_services.env_open_url url)
         (icon ~point_size:18 ~name:(`app "arrow-up-right") ~foreground:Ui_components.control_secondary [])
         line) revision_line)))

let resources ?open_handbook ~shortcuts () =
  let bug_report () =
    match !Layout_state.st_ref with
    | Some st when st.enabled -> Layout_state.open_in_new_workspace st (Layout_model.Screen Bug_report)
    | _ -> Ui_services.nav_set_hash "#/bug-report" in
  let item ?trailing key title icon_name action =
    Ui_components.with_props
      [Ui_components.Prop.font_size "15px";Ui_components.Prop.line_height "22px";
       Ui_components.Prop.font_weight 400;Ui_components.Prop.foreground "var(--ls-primary-text-color)";
       Ui_components.Prop.hover_background "var(--ls-tertiary-background-color, var(--rx-gray-05))"]
      (Ui_components.button ~text:"" ~key ~variant:`ghost ~label:title
        ~accessibility_identifier:key ~height:40 ~min_height:40 ~corner_radius:7 ~min_width:0
        ~padding_horizontal:12 ~main:`start ~cross:`center ~gap:12
        ~on_press:action
        ([row ~opacity:0.68 [Icons.icon ~size:18. icon_name];
          text ~value:title ~grow:1. ~min_width:0 ~truncate:true ~text_alignment:`start []] @
         match trailing with
         | None -> []
         | Some name -> [row ~opacity:0.45 [Icons.icon ~size:15. name]])) in
  let external_item key label icon_name url =
    item ~trailing:"arrow-up-right" key (t label) icon_name (fun () -> Ui_services.env_open_url url) in
  let separator key=box ~key ~height:1 ~margin_vertical:8 ~margin_horizontal:12
    ~background:"hsl(var(--border))" [] in
  column ~key:"help-resources" ~padding:12 ~min_width:0
    [column ~key:"hm-wrap" ~accessibility_identifier:"help-resources" ~min_width:0
       (Option.to_list (Option.map (item ~trailing:"chevron-right" "hm-handbook"
          (t "help/handbook") "book-2") open_handbook) @
        (if shortcuts then [item "hm-shortcuts" (t "help.shortcuts/label") "command" open_shortcuts] else []) @
        [external_item "hm-docs" "help/docs" "book" "https://docs.logseq.com/";
           separator "hm-hr1";
           item ~trailing:"chevron-right" "hm-bug" (t "help/bug") "bug" bug_report;
           external_item "hm-feature" "help/feature" "git-pull-request"
             "https://discuss.logseq.com/c/feedback/feature-requests/";
           external_item "hm-feedback" "help/submit-feedback" "messages" "https://discuss.logseq.com/c/feedback/13";
           separator "hm-hr2";
           external_item "hm-discord" "help/ask-community" "brand-discord" "https://discord.com/invite/KpN4eHY";
           external_item "hm-forum" "help/support-forum" "message" "https://discuss.logseq.com/";
           separator "hm-hr3";
           external_item "hm-notes" "help/release-notes" "asterisk" "https://docs.logseq.com/#/page/changelog"]);
       build_details ()]

(* Shortcut reference shares rich rendering and the interactive Keymap with
   Settings; the enclosing dialog is its only scrolling surface. *)
let shortcut_help () =
  let open Ui_components in
  let table_view ~key title trailing rows =
    let cell ~header ~right child =
      table_cell ~padding_horizontal:10 ~padding_vertical:7 ~min_width:0 ~grow:1.
        ~font_size:(if header then "0.8125rem" else "0.875rem") ~line_height:"1.25rem"
        ~font_weight:(if header && not right then 600 else 400)
        ~foreground:(if header && right then control_secondary else control_foreground)
        ~border_width:0 ~background:"transparent"
        ~text_alignment:(if right then `end_ else `start) [child] in
    let pair ~key ~header (left,right) =
      table_row ~key ~background:"transparent"
        [cell ~header ~right:false left;cell ~header ~right:true right] in
    Settings_controls.group ~key ~padding:0
      [table ~min_width:0 ~margin:0 ~border_width:0 ~style_class:"cp__shortcut-reference-table"
         (pair ~key:"header" ~header:true (text ~value:title [],trailing) ::
          List.mapi (fun i -> pair ~key:(string_of_int i) ~header:false) rows)] in
  let keycap = Settings_shortcuts.reference_keycap in
  let gesture key = text ~font_size:"0.8125rem" ~foreground:control_secondary ~value:(t key) [] in
  let triggers =
    [t "help/slash-autocomplete",keycap "/";
     t "help/search",row ~main:`end_ [Settings_shortcuts.shortcut_hint
       ~render:Settings_shortcuts.reference_binding ~key:"search-shortcut" "go/search"];
     t "help/reference-autocomplete",keycap "[[]]";
     t "help/context-menu",gesture "help/context-menu-action"] in
  let mono="ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace" in
  let code value = text ~as_:`Code ~font_family:mono ~font_size:"0.8125rem"
    ~line_height:"1.125rem" ~padding:0 ~background:"transparent" ~foreground:control_secondary ~value [] in
  let syntax =
    ["**" ^ t "format/bold" ^ "**";
     "_" ^ t "format/italics" ^ "_";
     "~~" ^ t "format/strikethrough" ^ "~~";
     "^^" ^ t "format/highlight" ^ "^^";
     t "help/inline-math-example-prefix" ^ " $E = mc^2$"] in
  let example_row raw=code raw,text (Render_inline.parse raw) in
  let link_label=t "ui/link" in
  let syntax=List.map example_row syntax @
    [code "$$E = mc^2$$",text [Render_inline.katex_el ~block:false ~display:false "E = mc^2"]] @
    List.map example_row ["`" ^ t "format/code" ^ "`"] @
    [code "[Link](https://www.example.com)",
     text [Render_inline.external_link ~label:link_label "https://www.example.com"
       [row ~display:`contents [text ~value:link_label []]]]] in
  let example="(println \"Hello world!\")" in
  let pre ?style_class children =
    text ~as_:`Pre ?style_class ~white_space:`pre_wrap ~padding:0 ~margin:0
      ~background:"transparent" ~font_family:mono ~font_size:"0.8125rem" ~line_height:"1.125rem" children in
  let raw_block=pre
    [text ~foreground:control_secondary ~value:("```clojure\n  " ^ example ^ "\n```") []] in
  let preview_block=pre ~style_class:"code"
    [text ~as_:`Code ~font_family:mono ~font_size:"0.8125rem" ~padding:0
      ~data_attrs:["data-lang","clojure"] ~value:example []] in
  let image_url="https://asset.logseq.com/static/img/logo.png" in
  let syntax=syntax @ [raw_block,preview_block;
    code ("![image](" ^ image_url ^ ")"),
    row ~main:`end_ [image ~url:image_url ~alt:(t "ui/image") ~width:32 ~height:32 []]] in
  scoped (fun ctx ->
    with_props [Prop.font_family (Settings_state.interface_font_family
                  ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) ());
                Prop.font_size "0.875rem";Prop.line_height "1.25rem"]
    (column ~key:"shortcut-help" ~min_width:0 ~padding_horizontal:10 ~gap:14
      ~foreground:control_foreground ~style_class:"cp__shortcut-page"
      [table_view ~key:"shortcut-triggers" (t "help.shortcuts/triggers")
        (text ~value:(t "help.shortcuts/shortcut-column") [])
        (List.map (fun (label,value) -> text ~value:label [],value) triggers);
       table_view ~key:"shortcut-syntax" (t "help/markdown-syntax")
         (Ui_components.with_props [Ui_components.Prop.white_space `nowrap]
           (link ~url:"https://www.markdownguide.org/basic-syntax"
             ~text:(t "help/learn-more" ^ {js| →|js}) [])) syntax;
       Settings_shortcuts.keymap_pane ~placement:`Reference ()]))
