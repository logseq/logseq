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
  let open_label = I18n.t "ui/open" in
  row ~key:("wvp-" ^ id) ~padding:8 ~gap:12 ~cross:`center
    ~corner_radius:6
    ~background:"var(--ls-panel-background, var(--lx-gray-02, var(--color-level-1)))"
    [ column ~key:("wvp-meta-" ^ id) ~gap:2 ~grow:1.
        [ text ~key:("wvp-name-" ^ id) ~value:instance.name ~font_weight:700 []
        ; text ~key:("wvp-id-" ^ id) ~value:id ~font_size:"12px"
            ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))" [] ]
    ; Ui_components.button ~key:("wvp-open-" ^ id) ~text:open_label ~label:open_label
        ~variant:`outline
        ~on_press:(fun () -> open_plugin id)
        [] ]

let section ~key : t =
  match Webview_host.all () with
  | [] -> spacer ~key:(key ^ "-none") []
  | plugins ->
      column ~key:(key ^ "-webview") ~gap:8
        (text ~key:(key ^ "-wvh") ~value:(I18n.t "plugin/whiteboards") ~font_weight:700 []
         :: List.map card plugins)
