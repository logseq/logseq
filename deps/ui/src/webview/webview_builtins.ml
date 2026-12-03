(* Built-in webview reference plugins (ADR
   2026-12-04-webview-island-plugins.md): the artifacts are static
   bundles served from /plugins/<id>/, registered at startup. v1 ships
   them in-repo; marketplace installation of webview plugins is a
   separate designed step — the registry here is deliberately the same
   shape a package store would feed. *)

let capabilities =
  Plugin_protocol.[ Editor_read; Graph_read; Db_query; Assets ]

let register () =
  Webview_host.register_builtin ~id:"logseq-excalidraw" ~name:"Excalidraw"
    ~entry:"plugins/excalidraw/index.html" capabilities;
  Webview_host.register_builtin ~id:"logseq-tldraw" ~name:"tldraw"
    ~entry:"plugins/tldraw/index.html" capabilities;
  Plugins_view.webview_section_hook := Some Webview_launcher.section;
  Page.webview_view_hook := Some Webview_view.view
