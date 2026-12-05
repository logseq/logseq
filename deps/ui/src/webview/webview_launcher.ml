(* Launcher section for webview-island plugins, rendered in the plugins
   page above the portable/legacy sections. Each card opens the plugin's
   full-area surface through the #/plugin/<id> route. *)

open Lui_elements

let open_plugin id =
  Runtime.mark_nav ();
  Ui_services.nav_set_hash ("#/plugin/" ^ id);
  Ui_services.dom_dispatch "ls:navigate"

let card instance : t =
  let id = instance.Webview_host.id in
  row ~key:("wvp-" ^ id) ~padding:8 ~gap:12 ~cross:`center
    ~corner_radius:6
    ~background:"var(--ls-sidebar-panel-background, var(--lx-gray-02, var(--color-level-1)))"
    [ column ~key:("wvp-meta-" ^ id) ~gap:2 ~grow:1.
        [ text ~key:("wvp-name-" ^ id) ~value:instance.name ~font_weight:700 []
        ; text ~key:("wvp-id-" ^ id) ~value:id ~font_size:"12px"
            ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))" [] ]
    ; Ui_components.button ~key:("wvp-open-" ^ id) ~text:"Open" ~label:"Open"
        ~variant:`outline
        ~on_press:(fun () -> open_plugin id)
        [] ]

let section ~key : t =
  match Webview_host.all () with
  | [] -> spacer ~key:(key ^ "-none") []
  | plugins ->
      column ~key:(key ^ "-webview") ~gap:8
        (text ~key:(key ^ "-wvh") ~value:"Whiteboards" ~font_weight:700 []
         :: List.map card plugins)

(* web plugin pane island for tiling-layout panes — same sandboxed
   iframe as the routed plugin view *)
let () =
  Layout_view.plugin_pane_renderer := (fun key id scene ->
    let open Lui_elements in
    match Webview_host.find id with
    | Some instance ->
        let entry = Webview_host.entry_url instance in
        let entry = match scene with Some s -> entry ^ "?scene=" ^ s | None -> entry in
        column ~key ~grow:1. ~min_height:0 ~style_class:"ls-webview-plugin"
          [ Logseq_el.el ~key:(key ^ "-frame") ~tag:"iframe"
              ~attrs:
                [ "src", entry
                ; "sandbox", "allow-scripts"
                ; "style", "border:0;width:100%;height:100%;display:block;flex:1;min-height:0" ]
              ~style_class:"ls-webview-plugin-frame"
              [] ]
    | None ->
        box ~key ~grow:1. ~padding:16
          [ text ~value:("Unknown plugin: " ^ id) [] ])
