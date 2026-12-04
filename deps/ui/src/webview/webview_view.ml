(* Full-area webview plugin surface — the routed view for
   Model.Plugin_page. The iframe is the sandbox: allow-scripts only, no
   allow-same-origin, so the artifact runs with an opaque origin and
   cannot reach host storage or DOM even if malicious. Its only channel
   is the typed postMessage bridge (webview_host.ml). *)

open Lui_elements

(* block-bound scenes deep-link as #/plugin/<id>/<scene-file> — the
   block preview click carries the scene in the route tail. The plugin
   id never contains '/', so the split is unambiguous *)
let split_scene tail =
  match String.index_opt tail '/' with
  | None -> tail, None
  | Some i ->
      ( String.sub tail 0 i
      , Some (String.sub tail (i + 1) (String.length tail - i - 1)) )

let view ~id:tail : t =
  let id, scene = split_scene tail in
  match Webview_host.find id with
  | None ->
      column ~key:"wv-missing" ~grow:1. ~main:`center ~cross:`center
        [ text ~key:"wv-missing-t" ~value:("Unknown plugin: " ^ id) [] ]
  | Some instance ->
      (* sandbox without allow-same-origin: the artifact loads fine (it
         is a static bundle) but executes with an opaque origin — no
         localStorage, no host cookies, no DOM reach-back. allow-scripts
         is required for the bridge itself *)
      let entry = Webview_host.entry_url instance in
      let entry =
        match scene with
        | None -> entry
        | Some scene -> entry ^ "?scene=" ^ scene
      in
      let attrs =
        [ "src", entry
        ; "sandbox", "allow-scripts"
        ; "style", "border:0;width:100%;height:100%;display:block;flex:1;min-height:0"
        ]
      in
      column ~key:("wv-" ^ id) ~grow:1. ~min_height:0 ~style_class:"ls-webview-plugin"
        [ Logseq_el.el ~key:("wv-frame-" ^ id) ~tag:"iframe"
            ~attrs
            ~style_class:"ls-webview-plugin-frame"
            [] ]
