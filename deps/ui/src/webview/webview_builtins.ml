(* Built-in webview reference plugins (ADR
   2026-12-04-webview-island-plugins.md): the artifacts are static
   bundles served from /plugins/<dir>/, each with a manifest.json
   declaring its capabilities, owned asset types and slash creation
   commands. The host knows nothing about concrete plugins — the stage
   script generates plugins/index.json listing the bundled directories
   and registration is driven entirely by the manifests, the same shape
   a package store would feed for marketplace installation. *)

let ( let* ) p f = Js.Promise.then_ f p

let fetch_json url =
  let* response = Fetch.fetch url in
  if not (Fetch.Response.ok response) then
    failwith ("webview plugin registry fetch failed: " ^ url)
  else
    let* json = Fetch.Response.json response in
    Js.Promise.resolve (Ui_dom_web.json_of_js json)

let register_one dir =
  let* manifest_json = fetch_json ("plugins/" ^ dir ^ "/manifest.json") in
  match Plugin_manifest.validate manifest_json with
  | Error e ->
      Ui_services.log_error
        ("webview plugin manifest invalid", dir, Plugin_manifest.error_name e);
      Js.Promise.resolve ()
  | Ok manifest -> (
      match manifest.Plugin_manifest.kind with
      | Plugin_manifest.Headless | Plugin_manifest.Theme _ ->
          Ui_services.log_error ("webview plugin manifest kind must be webview", dir, "");
          Js.Promise.resolve ()
      | Plugin_manifest.Webview { entry } ->
          Webview_host.register_builtin ~id:manifest.Plugin_manifest.id
            ~name:manifest.Plugin_manifest.name
            ~entry:("plugins/" ^ dir ^ "/" ^ entry)
            ~asset_types:manifest.Plugin_manifest.asset_types
            manifest.Plugin_manifest.capabilities;
          Js.Promise.resolve ())

let register () =
  ignore
    ((let* index = fetch_json "plugins/index.json" in
      let dirs =
        match Json.get "plugins" index with
        | Some (Json.Array items) ->
            Array.to_list items
            |> List.filter_map (fun item ->
                   match item with
                   | Json.String s when s <> "" -> Some s
                   | _ -> None)
        | _ -> []
      in
      (* sequential: registration order is deterministic for the slash
         menu and the plugins view *)
      List.fold_left
        (fun acc dir ->
          let* () = acc in
          register_one dir)
        (Js.Promise.resolve ()) dirs)
     |> Js.Promise.catch (fun e ->
            Ui_services.log_error ("webview plugin registry failed to load", e, "");
            Js.Promise.resolve ()));
  Popups_state.webview_asset_creators_hook := Webview_host.slash_asset_creators;
  Asset_dom.whiteboard_plugin_lookup := (fun ext ->
      match Webview_host.plugin_for_ext ext with
      | Some instance -> Some instance.Webview_host.id
      | None -> None);
  Plugins_view.webview_section_hook := Some Webview_launcher.section;
  Page.webview_view_hook := Some Webview_view.view
