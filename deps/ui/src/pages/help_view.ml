(* The Help button, its menu, and the shortcut reference it opens. *)

open Lui_elements

let t = I18n.t

let help_trigger ~on_press () =
  let background="var(--lx-gray-02, var(--ls-secondary-background-color))" in
  Ui_components.with_props
    [Ui_components.Prop.opacity 0.7;Ui_components.Prop.hover_opacity 1.;
     Ui_components.Prop.font_weight 700;
     Ui_components.Prop.hover_background background;
     Ui_components.Prop.hover_foreground "hsl(var(--foreground))";
     Ui_components.Prop.pressed_opacity 1.]
    (Ui_components.button ~text:"" ~key:"help" ~variant:`ghost ~label:(t "help/toggle-menu")
      ~data_attrs:["data-tooltip", t "help.shortcuts/desc"]
      ~accessibility_identifier:"help-menu-trigger" ~style_class:"cp__sidebar-help-btn"
      ~width:32 ~height:32 ~min_width:32 ~min_height:32 ~padding:0 ~gap:0
      ~main:`center ~cross:`center ~corner_radius:16 ~background
      ~foreground:"hsl(var(--foreground))"
      ~on_press:(fun _ -> on_press ())
      [icon ~name:(Icons.name_ref "help-small") ~point_size:30 ~style_class:"ui__icon" []])

let open_shortcuts () = Dialogs_state.open_ "shortcuts"

let help_menu ~close ~open_handbook ~open_bug_report () =
  let item key title icon_name action =
    Ui_components.with_props
      [Ui_components.Prop.font_size "16px";Ui_components.Prop.line_height "24px";
       Ui_components.Prop.font_weight 400;Ui_components.Prop.foreground "var(--ls-primary-text-color)";
       Ui_components.Prop.hover_background "var(--ls-tertiary-background-color, var(--rx-gray-05))"]
      (Ui_components.button ~text:"" ~key ~variant:`ghost ~label:title
        ~height:32 ~min_height:32 ~corner_radius:0 ~min_width:0
        ~padding_horizontal:16 ~padding_vertical:4 ~main:`start ~cross:`center ~gap:8
        ~on_press:(fun _ -> close ();action ())
        [row ~opacity:0.4 [Icons.icon ~size:20. icon_name];text ~value:title []]) in
  let external_item key label icon_name url =
    item key (t label) icon_name (fun () -> Ui_services.env_open_url url) in
  let separator key=divider ~key ~height:1 ~margin_vertical:8
    ~background:"hsl(var(--border))" [] in
  Ui_components.with_props
    [Ui_components.Prop.shadow "0 1px 3px 0 rgb(0 0 0 / 0.1), 0 1px 2px -1px rgb(0 0 0 / 0.1)"]
    (popover ~key:"help-menu" ~style_class:"cp__sidebar-help-menu-popup"
      ~accessibility_identifier:"help-menu"
      ~data_attrs:["data-app-menu", "true"]
      ~transition:Ui_components.popover_transition ~role:`dialog
      ~target:(Anchor { side = `above; source = Target "help-menu-trigger";
        align = `end_; offset = 8.; align_offset = 0. })
      ~width:260 ~padding:0 ~border_width:1 ~border_color:"hsl(var(--border))"
      ~corner_radius:8 ~background:"var(--ls-secondary-background-color, var(--rx-gray-03))"
      ~on_dismiss:(fun _ -> close ())
      [Ui_components.with_props [Ui_components.Prop.padding_top 12]
        (column ~key:"hm-wrap"
          [item "hm-handbook" (t "help/handbook") "book-2" open_handbook;
           item "hm-shortcuts" (t "help.shortcuts/label") "command" open_shortcuts;
           external_item "hm-docs" "help/docs" "help" "https://docs.logseq.com/";
           separator "hm-hr1";
           item "hm-bug" (t "help/bug") "bug" open_bug_report;
           external_item "hm-feature" "help/feature" "git-pull-request"
             "https://discuss.logseq.com/c/feedback/feature-requests/";
           external_item "hm-feedback" "help/submit-feedback" "messages" "https://discuss.logseq.com/c/feedback/13";
           separator "hm-hr2";
           external_item "hm-discord" "help/ask-community" "brand-discord" "https://discord.com/invite/KpN4eHY";
           external_item "hm-forum" "help/support-forum" "message" "https://discuss.logseq.com/";
           separator "hm-hr3";
           external_item "hm-notes" "help/release-notes" "asterisk" "https://docs.logseq.com/#/page/changelog"]);
       Ui_components.with_props
         [Ui_components.Prop.padding_left 44;Ui_components.Prop.padding_bottom 12;
          Ui_components.Prop.font_size "12px";Ui_components.Prop.line_height "16px"]
         (column ~key:"hm-ft" ~gap:4 ~opacity:0.3
           ([text ~value:("Logseq " ^ Version.app) []] @
            match Version.revision () with
            | "" -> [] | revision -> [text ~value:(I18n.tf "help/revision" [revision]) []]))])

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
