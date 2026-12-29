open Lui_elements
open Promise_ext
module Prop = Ui_components.Prop
module Data = Handbook_data

type loader = {catalog:unit -> Data.t Js.Promise.t;online:unit -> int option Js.Promise.t}
type pane = Dashboard | Topics of string | Topic of string
type entry = {pane:pane;title:string}
type loading = Loading | Loaded of Data.t | Failed

let t = I18n.t
let load_catalog () =
  let* response=Fetch.fetch (Data.asset_url "handbooks.edn") in
  if not (Fetch.Response.ok response) then failwith "Could not load Handbook content";
  let* source=Fetch.Response.text response in
  Js.Promise.resolve (Data.parse source)

let load_online () =
  let* response=Fetch.fetch "https://plugins.logseq.io/ds" in
  if not (Fetch.Response.ok response) then failwith "Could not load community presence";
  let* json=Fetch.Response.json response in
  let count=Option.bind (Js.Json.decodeObject json) (fun fields ->
    Option.bind (Js.Dict.get fields "approximate_presence_count") Js.Json.decodeNumber) in
  Js.Promise.resolve (Option.map int_of_float count)

let default_loader={catalog=load_catalog;online=load_online}
let background="var(--lx-handbook-bg)"
let foreground="var(--lx-handbook-body-fg)"
let state context initial =
  let value=Signal.state context.Lui_ui.ui_scheduler initial in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal (Signal.value value));value

let typography size line weight child = Ui_components.with_props
  [Prop.font_size size;Prop.line_height line;Prop.font_weight weight] child

let icon_button ?identifier label name action =
  Ui_components.button ~text:"" ~variant:`ghost ~label:(t label) ?accessibility_identifier:identifier
    ~width:18 ~height:18 ~min_width:18 ~min_height:18 ~padding:0 ~gap:0
    ~background:"transparent" ~foreground:"var(--lx-handbook-heading-fg)"
    ~on_press:(fun _ -> action ()) [Icons.icon ~size:18. name]

let category_title (node:Data.node) = match node.key with
  | "1.getting_started" -> t "help/start"
  | "2.sync" -> t "help.handbook/sync"
  | _ -> node.title

let rich_block_tag = function
  | "p" | "pre" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6"
  | "ul" | "ol" | "hr" | "div" | "blockquote" -> true
  | _ -> false

let paragraph_attrs nodes =
  if List.exists (function
    | Render_html.Elem (("strong" | "b" | "em" | "i" | "code" | "a"),_,_) -> true
    | _ -> false) nodes
  then [Render_inline.formatted_line_attr, "true"]
  else []

let section_id anchor = "handbook-section-" ^ anchor

let video_url url =
  List.exists (fun suffix -> String.ends_with ~suffix url) [".mp4";".webm";".mov"]

let article_link catalog from navigate href children =
  let url,follow=match Data.resolve catalog ~from href with
    | Data.External url -> url,(fun () -> Ui_services.env_open_url url)
    | Data.Internal key -> "logseq://handbook/" ^ key,(fun () -> navigate key) in
  link ~url ~foreground:"var(--ls-link-text-color)" ~on_press:follow children

let rec rich_inline catalog from navigate nodes = List.concat_map (function
  | Render_html.Text value -> [text ~value:(Render_html.decode_entities value) []]
  | Render_html.Elem ("p",_,[Render_html.Elem ("img",_,_) as image]) ->
      [column ~min_width:0 ~border_width:1 ~border_color:"var(--ls-border-color)"
         ~padding:4 ~corner_radius:8 (rich_inline catalog from navigate [image])]
  | Render_html.Elem ("p",_,[Render_html.Elem ("code",_,code)]) ->
      [column ~min_width:0 ~background:"var(--ls-secondary-background-color)" ~corner_radius:8
         ~padding_horizontal:12 ~padding_vertical:10
         [text ~as_:`Code ~font_family:Bug_report.mono ~font_size:"14px" ~line_height:"22px"
            ~white_space:`pre_wrap ~min_width:0 ~padding:0 ~background:"transparent"
            ~foreground (rich_inline catalog from navigate code)]]
  | Render_html.Elem ("p",_,[Render_html.Elem ("a",attrs,caption)])
    when video_url (List.assoc "href" attrs) ->
      [article_link catalog from navigate (List.assoc "href" attrs)
         [row ~min_width:0 ~gap:8 ~cross:`center
            [Icons.icon ~size:17. "player-play";
             paragraph ~grow:1. ~min_width:0 ~margin:0 ~foreground:"var(--ls-link-text-color)"
               ~font_size:"14px" ~line_height:"21px"
               (rich_inline catalog from navigate caption)]]]
  | Render_html.Elem (tag,attrs,children) ->
    let content ()=rich_inline catalog from navigate children in
    match tag with
    | "p" -> [paragraph ~data_attrs:(paragraph_attrs children) ~margin:0 ~font_size:"16px" ~line_height:"26px" (content ())]
    | "strong" | "b" -> [text ~font_weight:700 (content ())]
    | "em" | "i" -> [text ~font_style:`italic (content ())]
    | "code" -> [text ~as_:`Code ~font_family:Bug_report.mono ~font_size:"14px"
        ~background:"var(--ls-secondary-background-color)" ~corner_radius:4 ~padding_horizontal:4 (content ())]
    | "pre" -> [text ~as_:`Pre ~white_space:`pre_wrap ~margin:0 (content ())]
    | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" ->
      let level=int_of_string (String.sub tag 1 1) in
      let size,line,weight=match level with
        | 1 -> "24px","32px",700
        | 2 -> "20px","28px",700
        | 3 -> "18px","28px",600
        | 4 -> "16px","24px",600
        | 5 -> "14px","20px",600
        | _ -> "12px","16px",600 in
      let heading_level = match level with
        | 1 -> `h1 | 2 -> `h2 | 3 -> `h3 | 4 -> `h4 | 5 -> `h5 | 6 -> `h6
        | _ -> assert false in
      let identifier=Option.map section_id (List.assoc_opt "id" attrs) in
      let attrs=match identifier with None -> [] | Some _ -> ["tabindex","-1";"data-handbook-section","true"] in
      [heading ?accessibility_identifier:identifier ~data_attrs:attrs ~level:heading_level ~margin:0 ~padding_vertical:0
        ~font_size:size ~line_height:line ~font_weight:weight (content ())]
    | "ul" | "ol" ->
      let ordered=tag="ol" in
      let first=match List.assoc_opt "start" attrs with None -> 1 | Some value -> int_of_string value in
      let _,items=List.fold_left (fun (number,items) -> function
        | Render_html.Text value when String.trim value="" -> number,items
        | Render_html.Elem ("li",attrs,children) ->
          let number=match List.assoc_opt "value" attrs with
            | Some value when ordered -> int_of_string value | _ -> number in
          let marker=if ordered then string_of_int number ^ "." else {js|•|js} in
          let item=row ~as_:`Li ~gap:8 ~margin:0 ~padding:0 ~cross:`start ~min_width:0
            [text ~min_width:16 ~text_alignment:`end_ ~font_weight:500
               ~foreground:"var(--lx-gray-11)" ~font_size:"14px" ~line_height:"26px"
               ~white_space:`nowrap ~value:marker [];
             column ~grow:1. ~min_width:0 (rich_flow ~compact:true catalog from navigate children)] in
          number+1,item::items
        | _ -> invalid_arg "Handbook list children must be list items") (first,[]) children in
      [column ~as_:(if ordered then `Ol else `Ul) ~gap:14 ~margin:0
        ~padding:0 ~min_width:0 (List.rev items)]
    | "div" | "blockquote" -> [column ~min_width:0 (rich_flow ~compact:false catalog from navigate children)]
    | "br" -> [text ~value:"\n" []]
    | "hr" -> [divider ~height:1 ~margin:0 ~background:"var(--ls-border-color)" []]
    | "a" -> [article_link catalog from navigate (List.assoc "href" attrs) (content ())]
    | "img" -> [image ~url:(Data.asset_url (List.assoc "src" attrs))
        ~container_relative_frame:`horizontal ?label:(List.assoc_opt "alt" attrs) []]
    | "video" ->
      let source=match List.assoc_opt "src" attrs with Some value -> value | None ->
        List.find_map (function Render_html.Elem ("source",attrs,_) -> List.assoc_opt "src" attrs | _ -> None) children
        |> Option.get in
      [Logseq_el.el ~tag:"video" ~attrs:["src",Data.asset_url source;"controls","";"width","100%"] []]
    | "source" -> []
    | _ -> content ()) nodes

and rich_flow ~compact catalog from navigate nodes =
  let flush inline blocks=match inline with
    | [] -> blocks
    | _ -> `Inline (List.rev inline)::blocks in
  let inline,blocks=List.fold_left (fun (inline,blocks) node -> match node with
    | Render_html.Elem (tag,_,_) when rich_block_tag tag -> [],`Block node::flush inline blocks
    | Render_html.Text value when inline=[] && String.trim value="" -> inline,blocks
    | _ -> node::inline,blocks) ([],[]) nodes in
  let blocks=List.rev (flush inline blocks) in
  let kind = function
    | `Block (Render_html.Elem (("h1"|"h2"|"h3"|"h4"|"h5"|"h6"),_,_)) -> `Heading
    | `Block (Render_html.Elem (("ul"|"ol"),_,_)) -> `List
    | `Block (Render_html.Elem ("hr",_,_)) -> `Rule
    | _ -> `Body in
  let gap previous current = match previous,current with
    | None,_ -> 0
    | _,`Heading -> 36
    | Some `Heading,_ -> 16
    | _ when compact -> 10
    | Some `List,_ | _,`List -> 22
    | Some `Rule,_ | _,`Rule -> 24
    | _ -> 18 in
  let rec render previous = function
    | [] -> []
    | node::rest ->
      let current=kind node in
      let props=[Prop.margin_top (gap previous current)] in
      let elements=match node with
        | `Block node -> rich_inline catalog from navigate [node]
        | `Inline nodes -> [paragraph ~data_attrs:(paragraph_attrs nodes) ~margin:0 ~font_size:"16px" ~line_height:"26px"
            (rich_inline catalog from navigate nodes)] in
      List.map (Ui_components.with_props props) elements @ render (Some current) rest in
  render None blocks

let rich_nodes catalog from navigate nodes = rich_flow ~compact:false catalog from navigate nodes

let media url =
  let url=Data.asset_url url in
  if video_url url then
    Logseq_el.el ~tag:"video" ~attrs:["src",url;"controls","";"width","100%"] []
  else image ~url ~container_relative_frame:`horizontal []

type workspace = {
  visit : query:string -> string -> unit;
  scroller : Lui_elements.t list -> Lui_elements.t;
  scroll_id : unit -> string;
  loaded : unit -> unit;
}

let panel ~workspace ~loader ~close ~online ~key = Lui_elements.custom (fun context parent ->
  let key,initial_query = match workspace,String.split_on_char '?' key with
    | Some _,path::parts -> path,String.concat "?" parts
    | _ -> key,"" in
  let loaded=state context Loading and current=state context {pane=Dashboard;title=t "help.handbook/title"}
  and history=state context [] and query=state context initial_query and selected=state context None in
  let contents_open=state context false in
  let alive=ref true in
  let set signal value=Runtime.signal_set signal value in
  let commit ()=Runtime.flush () in
  let timer=Ui_services.timers_timeout (fun () ->
    ignore (Js.Promise.catch (fun error ->
      Ui_services.log_error error;
      if !alive then (set loaded Failed;commit ());
      Js.Promise.resolve ())
      (let* catalog=loader.catalog () in
       if !alive then begin
         (match workspace, Data.get catalog key with
          | Some _, Some node when List.exists (fun (category:Data.node) -> category.key=key) (Data.categories catalog) ->
              set current {pane=Topics key;title=category_title node}
          | _ ->
         (match Data.reading_node catalog (Data.normalize_key key) with
          | Some node when key <> "" ->
              let dashboard=Signal.get_state current in
              if Option.is_none workspace then set history [dashboard];
              set current {dashboard with pane=Topic node.key}
          | _ -> ()));
         set loaded (Loaded catalog);commit ();
         Option.iter (fun w -> w.loaded ()) workspace
       end;
       Js.Promise.resolve ()))) 0 in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive:=false;Ui_services.timers_clear_timeout timer);
  let scroll_element () =
    Ui_services.dom_by_id (match workspace with None -> "handbook-scroll" | Some w -> w.scroll_id ()) in
  let control id = match workspace with
    | None -> Ui_services.dom_by_id id
    | Some _ ->
        Option.bind (scroll_element ()) (fun scroller ->
          Option.bind (scroller.closest "#handbook-panel") (fun panel -> panel.query ("#" ^ id))) in
  let collapse () =
    set contents_open false;commit ();
    Option.iter (fun el -> el.Ui_services.focus ()) (control "handbook-contents") in
  Ui_services.dom_subscribe_document_event ~scope:context.Lui_ui.ui_scope ~capture:true "keydown"
    (fun event ->
      if event.Ui_services.key=Some "Escape" && Option.exists
        (fun target -> match target.Ui_services.closest "#handbook-panel", workspace with
          | None, _ -> false
          | Some _, None -> true
          | Some panel, Some _ -> Option.exists panel.contains (scroll_element ())) event.target then begin
        event.prevent_default ();event.stop_immediate ();
        if Signal.get_state contents_open then collapse ()
        else if String.trim (Signal.get_state query)<>"" then (set query "";set selected None;commit ()) else if Option.is_none workspace then close ()
      end);
  let clear ()=set query "";set selected None;set contents_open false in
  let back ()=match Signal.get_state history with
    | previous::rest -> set current previous;set history rest;clear ();commit ()
    | [] -> set current {pane=Dashboard;title=t "help.handbook/title"};clear ();commit () in
  let home ()=set current {pane=Dashboard;title=t "help.handbook/title"};set history [];clear ();commit () in
  let navigate catalog pane title =
    match workspace with
    | Some w -> w.visit ~query:(Signal.get_state query) (match pane with Topic key | Topics key -> key | Dashboard -> "")
    | None ->
    let previous=Signal.get_state current in
    let same_chapters=match previous.pane,pane with
      | Topic from,Topic target ->
          List.assoc_opt from catalog.Data.parents=List.assoc_opt target catalog.parents ||
          String.starts_with ~prefix:(from ^ "/") target
      | _ -> false in
    if not same_chapters then set history (previous::Signal.get_state history);
    set current {pane;title};clear ();commit () in
  let copy ()=match (Signal.get_state current).pane with
    | Topic key ->
        let task=Ui_services.clipboard_write_text ("logseq://handbook/" ^ key) in
        Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Ui_task.cancel task);
        ignore (Ui_task.catch
          (Ui_task.bind task (fun () -> if !alive then Toast.success (t "help.handbook/link-copied");Ui_task.resolve ()))
          (fun _ -> if !alive then Toast.error (t "help.handbook/copy-link-error");Ui_task.resolve ()))
    | _ -> () in
  let loaded_view catalog =
    let open_topic key =
      let node=Data.require catalog key in
      let node=Option.get (Data.reading_node catalog node.key) in
      navigate catalog (Topic node.key) (Signal.get_state current).title in
    let matches=Logseq_el.own context (Signal.map2 (fun entry value -> match entry.pane with
      | Topics key -> Data.search ~within:key catalog value
      | Dashboard -> Data.search catalog value
      | Topic _ -> []) (Signal.value current) (Signal.value query)) in
    let results () =Signal.get matches in
    let chosen ()=let values=results () in match Signal.get_state selected with
      | Some key -> List.find_opt (fun (node:Data.node) -> node.key=key) values
      | None -> List.nth_opt values 0 in
    let move direction=let values=results () in
      let count=List.length values in
      if count>0 then begin
        let previous=match chosen () with None -> 0 | Some node ->
          let rec index i=function [] -> 0 | (item:Data.node)::rest -> if item.key=node.key then i else index (i+1) rest in
          index 0 values in
        set selected (Some (List.nth values ((previous+direction+count) mod count)).Data.key);commit ()
      end in
    let topic_card ?selected_signal (node:Data.node) =
      Ui_components.with_props
        [Prop.height_auto;Prop.hover_background "var(--lx-handbook-hover-bg)";Prop.font_size "14px";
         Prop.line_height "20px";Prop.font_weight 400;Prop.white_space `normal]
        (button ~text:"" ~key:node.key ~accessibility_identifier:("handbook-topic-" ^ node.key)
          ~label:node.title ~variant:`ghost ~main:`start ~cross:`center ~gap:0
          ~min_width:0 ~min_height:64 ~padding_horizontal:12 ~padding_vertical:10 ~margin_bottom:8 ~corner_radius:8
          ~border_width:1 ~border_color:"var(--ls-border-color)" ~text_alignment:`start
          ~background:"var(--ls-secondary-background-color)" ~foreground
          ?selected_signal ~on_press:(fun _ -> open_topic node.key)
          ((match node.cover with None -> [] | Some url ->
            [Ui_components.with_props [Prop.padding_right 10]
              (row ~width:80 ~min_width:80 ~min_height:64 ~cross:`center
                [image ~url:(Data.asset_url url) ~width:70 ~margin_vertical:4 []])]) @
           [column ~grow:1. ~min_width:0 ~gap:0
             ([Ui_components.with_props [Prop.padding_top 2;Prop.padding_bottom 1]
                 (text ~font_weight:500 ~value:node.title [])] @
              match node.description with None -> [] | Some value -> [text ~font_size:"12px" ~line_height:"16px" ~value []])])) in
    let category_card ~id ~title ~subtitle ~color ~icon action =
      Ui_components.with_props [Prop.hover_background "var(--lx-handbook-hover-bg)";
        Prop.font_size "16px";Prop.line_height "24px";Prop.font_weight 400;Prop.overflow `hidden;Prop.white_space `normal]
        (button ~text:"" ~accessibility_identifier:id ~label:(title ^ " " ^ subtitle) ~variant:`ghost
          ~padding:0 ~min_height:72 ~min_width:0 ~main:`start ~cross:`stretch ~gap:0
          ~text_alignment:`start
          ~corner_radius:4 ~background:"var(--ls-secondary-background-color)" ~foreground
          ~on_press:(fun _ -> action ())
          [box ~width:4 ~min_width:4 ~background:color [];
           row ~padding_horizontal:8 ~padding_vertical:12 ~gap:8 ~cross:`end_ ~grow:1. ~min_width:0
             [Ui_components.with_props [Prop.padding_bottom 2]
                (row ~opacity:0.2 [Icons.icon ~size:20. icon]);
              column ~min_width:0 ~min_height:48 ~grow:1. ~main:`end_ ~gap:0
                [text ~font_size:"14px" ~line_height:"17.5px" ~font_weight:500 ~value:title [];
                 Ui_components.with_props [Prop.padding_top 4]
                   (text ~font_size:"12px" ~line_height:"16px" ~font_weight:400
                     ~foreground:"var(--ls-primary-text-color)" ~value:subtitle [])]]]) in
    let section key=heading ~level:`h2 ~font_size:"16px" ~line_height:"24px" ~font_weight:500
      ~padding_vertical:8 ~foreground:"var(--lx-handbook-section-fg)" ~value:(t key) [] in
    let dashboard () = column ~padding_vertical:4 ~padding_horizontal:16 ~min_width:0
      [section "help.handbook/popular-topics";
       column (List.map topic_card (Data.popular catalog));
       section "help.handbook/help-categories";
       grid ~columns:2 ~gap:12
         (List.map (fun (node:Data.node) -> category_card ~id:("handbook-category-" ^ node.key)
           ~title:(category_title node) ~subtitle:(I18n.tf "help.handbook/topics-count" [string_of_int (List.length node.children)])
           ~color:(Option.value ~default:"var(--ls-secondary-background-color)" node.color)
           ~icon:(Option.value ~default:"chart-bubble" node.icon)
           (fun () -> navigate catalog (Topics node.key) (category_title node))) (Data.categories catalog) @
          [category_card ~id:"handbook-shortcuts" ~title:(t "help.shortcuts/label")
            ~subtitle:(I18n.tf "help.handbook/shortcuts-count"
              [string_of_int (Keymap_data.Command_map.cardinal Keymap_data.default_shortcuts)])
            ~color:"#2563EB" ~icon:"command" (fun () -> close ();Help_view.open_shortcuts ())]) ] in
    let footer () =
      let card title description icon url extra = Ui_components.with_props
        [ Prop.white_space `normal
        ; Prop.hover_background "var(--ls-tertiary-background-color)"
        ; Prop.hover_border "var(--ls-secondary-border-color)" ]
        (typography "14px" "20px" 400
        (button ~text:"" ~variant:`ghost ~label:(t title) ~padding_horizontal:12 ~padding_vertical:10
          ~margin_bottom:8 ~corner_radius:8 ~border_width:1 ~border_color:"var(--ls-tertiary-border-color)"
          ~gap:4 ~min_width:0 ~grow:1. ~main:`start ~cross:`start ~text_alignment:`start
          ~background:"var(--ls-secondary-background-color)" ~foreground
          ~on_press:(fun _ -> Ui_services.env_open_url url)
          [column ~min_width:0 ~gap:4 [row ~opacity:0.3 [Icons.icon ~size:26. icon];
             text ~font_weight:500 ~value:(t title) [];
             Ui_components.with_props [Prop.opacity 0.4]
               (text ~font_size:"12px" ~line_height:"16px" ~value:(t description) []);
             extra]])) in
      Ui_components.with_props [Prop.padding_top 20;Prop.padding_bottom 8]
        (row ~gap:12 ~cross:`stretch ~padding_horizontal:16
        ~background:"var(--lx-handbook-footer-bg)"
        [card "help.handbook/chat-on-discord" "help.handbook/chat-on-discord-desc" "brand-discord"
           "https://discord.gg/KpN4eHY"
           (row ~gap:8 ~margin_top:6 ~cross:`center
             [box ~width:8 ~height:8 ~corner_radius:4 ~background:"#22c55e" [];
              Ui_components.with_props [Prop.opacity 0.7] (text ~font_size:"12px" ~line_height:"16px"
                ~value:(reactive (fun value -> (match value with None -> "?" | Some value -> string_of_int value) ^
                  " " ^ t "help.handbook/users-online") (Signal.value online)) [])]);
         card "help.handbook/visit-the-forum" "help.handbook/visit-the-forum-desc" "message-dots"
           "https://discuss.logseq.com/"
           (row ~gap:4 ~margin_top:6 ~cross:`center [Icons.icon ~size:14. "bolt";
             Ui_components.with_props [Prop.opacity 0.7] (text ~font_size:"12px" ~line_height:"16px"
               ~value:("800+ " ^ t "help.handbook/monthly-posts") [])])]) in
    let search ()=Ui_components.with_props [Prop.padding_bottom 6] (column ~min_width:0
      [Ui_components.with_props [Prop.position `relative;
         Prop.focus_within_background "var(--lx-handbook-search-focus-bg)";
         Prop.focus_within_border "var(--lx-gray-10, var(--ls-secondary-text-color))"]
        (row ~cross:`center ~margin_horizontal:16 ~margin_top:8 ~margin_bottom:10
          ~border_width:1 ~border_color:"var(--ls-border-color)" ~corner_radius:10
          ~background:"var(--lx-handbook-search-bg)"
          [Ui_components.with_props
             [Prop.position `absolute;Prop.inset_left 10.;Prop.opacity 0.6;Prop.pointer_enabled false]
             (box [Icons.icon ~size:16. "search"]);
           Ui_components.with_props [Prop.focus_shadow "none"]
             (typography "14px" "20px" 400
               (Ui_components.input ~grow:1. ~min_width:0 ~height:34 ~padding_horizontal:34 ~padding_vertical:0
                 ~background:"transparent" ~border_width:0 ~corner_radius:0
                 ~foreground:"var(--lx-handbook-search-fg)"
                 ~placeholder:(t "help.handbook/search-placeholder") ~label:(t "help.handbook/search-placeholder")
                 ~autofocus:(Option.is_none workspace || key="" || initial_query<>"") ~accessibility_identifier:"handbook-search"
                 ~text:(reactive Fun.id (Signal.value query))
                 ~on_input:(fun event -> match event with value ->
                   set query value;set selected None;commit ())
                 ~on_navigate:(function Previous -> move (-1)
                   | Next -> move 1 | _ -> ())
                 ~on_submit:(fun _ -> Option.iter (fun (node:Data.node) -> open_topic node.key) (chosen ())) []));
           if_ ~test:(reactive (fun value -> String.trim value<>"") (Signal.value query))
             (Ui_components.with_props [Prop.position `absolute;Prop.inset_right 5.;
                Prop.opacity 0.6;Prop.hover_opacity 1.]
               (Ui_components.button ~text:"" ~variant:`ghost ~label:(t "help.handbook/clear-search")
                 ~width:24 ~height:24 ~min_width:0 ~min_height:0 ~padding:0 ~gap:0
                 ~background:"transparent" ~on_press:(fun _ ->
                   clear ();commit ();
                   let field=Option.get (control "handbook-search") in
                   field.Ui_services.focus ())
                 [Icons.icon ~size:14. "x"]))]);
       if_ ~test:(reactive (fun value -> String.trim value<>"") (Signal.value query))
         (column ~padding_horizontal:18
           [if_ ~test:(reactive (fun nodes -> nodes=[]) matches)
              (text ~font_size:"14px" ~value:(t "help.handbook/no-results") []);
            keyed ~source:matches
             ~key:(fun (node:Data.node) -> node.key) ~cmp:String.compare
             ~mount:(fun node_signal -> Lui_elements.scoped (fun _ ->
               let node=Signal.get node_signal in
               (topic_card ~selected_signal:(reactive (fun selection nodes -> match selection,nodes with
                 | Some key,_ -> key=node.key | None,first::_ -> first.Data.key=node.key | None,[] -> false)
                   (Signal.value selected) matches) node)))])]) in
    let contents nodes =
      match Data.sections nodes with
      | [] | [_] -> []
      | sections ->
        let expanded=Signal.value contents_open in
        let jump anchor =
          let scope=context.Lui_ui.ui_scope in
          let scroller=Option.get (scroll_element ()) in
          let target=List.find (fun el -> el.Ui_services.id () = section_id anchor)
              (scroller.query_all "[data-handbook-section]") in
          let measure=Ui_services.dom_measure_element in
          Ui_effect.task ~scope (Ui_task.all [|measure scroller;measure target|])
            ~ok:(fun rects ->
              let _,top,_,_=rects.(0) and _,y,_,_=rects.(1) in
              if Signal.get_state contents_open then begin
                let offset=scroller.scroll_top () +. y -. top in
                set contents_open false;commit ();
                target.focus ();
                scroller.set_scroll_top offset
              end)
            ~error:(fun error -> Ui_services.log_error ("Handbook section",error)) in
        [column ~min_width:0 ~padding_horizontal:14 ~padding_vertical:4
          [Ui_components.button ~text:"" ~label:(t "help.handbook/on-this-page")
             ~accessibility_identifier:"handbook-contents" ~variant:`ghost ~size:`sm
             ~data_attrs:(reactive (fun open_ -> ["aria-expanded",string_of_bool open_]) expanded)
             ~main:`start ~height:32 ~gap:8 ~padding_horizontal:6
             ~on_press:(fun _ -> set contents_open (not (Signal.get_state contents_open));commit ())
             [Icons.icon ~size:16. "list";
              text ~grow:1. ~text_alignment:`start ~value:(t "help.handbook/on-this-page") [];
              reactive (fun open_ -> Icons.icon ~size:15. (if open_ then "chevron-up" else "chevron-down")) expanded];
           if_ ~test:expanded
             (scroll ~max_height:208 ~min_height:0
                [column ~min_width:0 (List.map (fun (anchor,label,nested) ->
                  Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label ~main:`start
                    ~accessibility_identifier:("handbook-jump-" ^ anchor)
                    ~min_height:32 ~padding_horizontal:(if nested then 28 else 10)
                    ~on_press:(fun _ -> jump anchor)
                    [text ~min_width:0 ~text_alignment:`start ~white_space:`normal ~value:label []])
                  sections)])]] in
    let detail key nodes =
      let node=Data.require catalog key in
      let navigate key=open_topic key in
      let title=heading ~grow:1. ~min_width:0 ~level:`h1 ~font_size:"24px" ~line_height:"32px" ~font_weight:600
        ~margin:0 ~padding_vertical:0 ~value:node.title [] in
      let title=match workspace with
        | None -> title
        | Some _ -> row ~cross:`center ~gap:8
            [title;icon_button ~identifier:"handbook-copy-link" "help.handbook/copy-topic-link" "copy" copy] in
      let practice=match Importer.practice_graph key with
        | None -> []
        | Some start ->
            [row [Ui_components.button ~variant:`secondary ~size:`sm ~icon:(`app "database-plus")
               ~accessibility_identifier:"handbook-practice" ~text:(t "help.handbook/practice")
               ~on_press:(fun _ -> close ();start ()) []]] in
      column ~padding_horizontal:20 ~padding_vertical:16 ~min_width:0 ~gap:24
        ([title] @ practice @
         List.map media node.demos @
         [typography "16px" "26px" 400
           (column ~min_width:0 (rich_nodes catalog key navigate nodes));
          divider ~height:1 ~margin_top:8 ~background:"var(--ls-border-color)" [];
          row ~main:`space_between
            (List.map (fun (direction,label,icon) -> match Data.adjacent catalog key direction with
              | None -> spacer []
              | Some target -> Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label:(t label)
                  ~on_press:(fun _ -> open_topic target.key)
                  [Icons.icon ~size:16. icon;text ~value:(t label) []])
              [`Prev,"help.handbook/prev-chapter","arrow-left";`Next,"help.handbook/next-chapter","arrow-right"])]) in
    column ~grow:1. ~min_height:0 [reactive (fun entry ->
      let nodes=match entry.pane with
        | Topic key -> (match (Data.require catalog key).content with
            | None -> []
            | Some source -> fst (Render_html.parse_nodes source 0 (String.length source) []))
        | _ -> [] in
      let scroller = match workspace with
        | Some w -> w.scroller
        | None -> fun children -> scroll ~key:(match entry.pane with Topic key -> key | Topics key -> key | Dashboard -> "dashboard")
        ~accessibility_identifier:"handbook-scroll" ~grow:1. ~min_height:0 children in
      column ~grow:1. ~min_height:0 (contents nodes @ [scroller [column ~min_width:0
          (match entry.pane with
           | Topic key -> [detail key nodes]
           | Topics key ->
               (if Option.is_some workspace then
                  [heading ~level:`h1 ~font_size:"20px" ~line_height:"28px" ~font_weight:600
                     ~padding_horizontal:16 ~value:entry.title []] else []) @ [search ();if_ ~test:(reactive (fun value -> String.trim value="") (Signal.value query))
               (column ~padding_horizontal:18 (List.map topic_card (Data.require catalog key).children))]
           | Dashboard -> [search ();if_ ~test:(reactive (fun value -> String.trim value="") (Signal.value query))
               (column (match workspace with
                | Some _ -> [dashboard ()]
                | None -> [dashboard ();Help_view.resources ~shortcuts:false ();footer ()]))])]]) ) (Signal.value current)] in
  let body = column ~grow:1. ~min_height:0 [reactive (function
         | Loading -> Ui_components.with_props [Prop.padding_top 128]
             (column ~cross:`center [text ~value:(t "ui/loading") []])
         | Failed -> scroll ~grow:1. ~min_height:0 [column ~padding:18 [text ~accessibility_identifier:"handbook-load-error"
             ~value:(t "help.handbook/load-error") []];Help_view.resources ~shortcuts:true ()]
         | Loaded catalog -> loaded_view catalog) (Signal.value loaded)] in
  match workspace with
  | Some _ ->
      Lui_elements.mount context ?parent
        (column ~accessibility_identifier:"handbook-panel" ~grow:1. ~min_width:0 ~min_height:0
           ~background ~foreground [body])
  | None ->
  let viewport=Ui_services.viewport_width_signal ~scheduler:context.Lui_ui.ui_scheduler ~scope:context.Lui_ui.ui_scope in
  Lui_elements.mount context ?parent (Ui_parts.int_prop Lui_protocol.WidthValue
    ~value:(reactive (fun width -> min 420 (max 0 (int_of_float (width-.64.)))) viewport)
  (Ui_components.with_props
    [Prop.position `fixed;Prop.inset_right 32.;Prop.inset_bottom 58.;
     Prop.max_height_viewport 0.86;Prop.overflow `hidden;
     Prop.shadow "0 10px 30px rgb(0 0 0 / 0.16)";Prop.font_size "16px";Prop.line_height "24px"]
    (popover ~role:`dialog ~accessibility_identifier:"handbook-panel" ~style_class:"cp__handbooks-popup"
      ~on_dismiss:(fun _ -> close ())
      ~transition:Ui_components.popover_transition
      ~max_width:(reactive (fun width -> max 0 (int_of_float (width-.64.))) viewport)
      ~height:686 ~padding:0 ~gap:0 ~corner_radius:8 ~border_width:1 ~border_color:"var(--ls-border-color)"
      ~background ~foreground
      [Ui_components.with_props [Prop.padding_top 12;Prop.padding_bottom 8]
        (row ~height:48 ~min_height:48 ~padding_horizontal:12 ~gap:12 ~main:`space_between ~cross:`center
         ~accessibility_identifier:"handbook-header"
         ~background ~foreground:"var(--lx-handbook-heading-fg)"
         [reactive (fun entry -> match entry.pane with
            | Dashboard -> heading ~level:`h1 ~font_size:"20px" ~line_height:"28px" ~font_weight:700
                ~grow:1. ~min_width:0 ~value:entry.title []
            | _ -> typography "20px" "28px" 700
                (button ~text:"" ~variant:`ghost ~accessibility_identifier:"handbook-back" ~label:entry.title
                  ~grow:1. ~max_width:292 ~min_width:0 ~height:28 ~min_height:28 ~main:`start ~padding:0 ~gap:8 ~background:"transparent"
                  ~foreground:"var(--lx-handbook-heading-fg)" ~on_press:(fun _ -> back ())
                  [Icons.icon ~size:18. "chevron-left";text ~grow:1. ~min_width:0
                    ~text_alignment:`start
                    ~white_space:`nowrap ~text_overflow:`ellipsis ~value:entry.title []]))
            (Signal.value current);
          row ~gap:12 ~cross:`center
            [if_ ~test:(reactive (fun entries -> List.length entries>1) (Signal.value history))
               (icon_button "help.handbook/home" "home" home);
             if_ ~test:(reactive (fun entry -> match entry.pane with Topic _ -> true | _ -> false) (Signal.value current))
               (icon_button ~identifier:"handbook-copy-link" "help.handbook/copy-topic-link" "copy" copy);
             icon_button ~identifier:"handbook-close" "ui/close" "x" close]]);
       body]))))

(* The catalog is shared across visits. Each visit owns its search input and scroll position. *)
let cached_catalog = ref None
let topic_title key =
  Option.bind !cached_catalog (fun catalog ->
    Option.map (fun (node:Data.node) -> node.title) (Data.get catalog (Data.normalize_key key)))

let pane_catalog () = match !cached_catalog with
  | Some catalog -> Js.Promise.resolve catalog
  | None ->
      let* catalog = load_catalog () in
      cached_catalog := Some catalog;
      Js.Promise.resolve catalog

let pane ~key ~scroller ~scroll_id ~visit ~loaded = Lui_elements.scoped (fun context ->
  panel ~workspace:(Some {scroller;scroll_id;visit;loaded}) ~loader:{default_loader with catalog=pane_catalog}
    ~close:ignore ~online:(state context None) ~key)

let link_handler = ref (fun (_ : string option) -> ())
let open_help () = !link_handler None
let open_link key = !link_handler (Some key)

let host ?(open_pane=fun _ -> false) ?(loader=default_loader) ~controls () = Lui_elements.scoped (fun context ->
  let target=state context None and online=state context None in
  let close ()=Runtime.signal_set target None;Runtime.flush () in
  let alive=ref true and online_requested=ref false in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive:=false);
  let show destination=if not (open_pane destination) then begin
    let key = Option.value destination ~default:"" in
    (* The reader may have navigated away from the last external link. *)
    let request=match Signal.get_state target with None -> 0 | Some (n,_) -> n+1 in
    Runtime.signal_set target (Some (request,key));Runtime.flush ();
    if not !online_requested then begin
      online_requested:=true;
      ignore (Js.Promise.catch (fun _ -> Js.Promise.resolve ())
        (let* count=loader.online () in
         if !alive then (Runtime.signal_set online count;Runtime.flush ());Js.Promise.resolve ()))
    end end in
  link_handler := show;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    if !link_handler == show then link_handler := (fun _ -> ()));
  Logseq_el.fragment [controls (fun () -> show None) close;
    reactive (function None -> Logseq_el.fragment []
      | Some (_,key) -> panel ~workspace:None ~loader ~close ~online ~key) (Signal.value target)])
