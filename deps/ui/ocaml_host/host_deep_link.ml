open Promise_ext

let invalid_link () =
  Toast.error (I18n.t "deeplink/invalid-link-error");
  Js.Promise.resolve ()

let new_window repo page block =
  let encode = Ui_services.uri_encode_component in
  let param key = Option.fold ~none:"" ~some:(fun value -> "&" ^ key ^ "=" ^ encode value) in
  Ui_services.env_open_url ("#/?graph-repo=" ^ encode repo ^ param "page" page ^ param "block-id" block);
  Js.Promise.resolve ()

let open_graph graph ~page ~block ~force_new =
  match Graphs_ops.resolve_link ~uuid_of:Graphs_meta.uuid_of (Graphs_ops.repos ()) graph with
  | None ->
      Toast.error (I18n.t1 "deeplink/open-graph-error" graph);
      Js.Promise.resolve ()
  | Some repo when force_new -> new_window repo page block
  | Some repo ->
      let* () =
        if Runtime.repo () = repo then Js.Promise.resolve ()
        else Graphs_ops.navigate_journal repo
      in
      if Runtime.repo () <> repo then Js.Promise.resolve ()
      else match page, block with
      | None, None -> Js.Promise.resolve ()
      | Some target, _ | None, Some target ->
          let* entity = Sdk_util.get_entity_for_repo repo target in
          if Runtime.repo () = repo then (
            match Sdk_util.block_uuid_of entity with
            | Some uuid ->
                let anchor = match page, block with
                  | Some _, Some id -> Some ("ls-block-" ^ id)
                  | _ -> None in
                let current = Option.bind (Runtime.model ()).route_page (fun p -> p.page_uuid) in
                if current = Some uuid then Option.iter Router.jump_to_anchor anchor
                else begin
                  let query = Option.fold ~none:"" ~some:(fun a -> "?anchor=" ^ a) anchor in
                  Runtime.mark_nav ();
                  Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ uuid ^ query))
                end
            | None ->
                Toast.error (if Option.is_some page then I18n.t1 "deeplink/open-page-error" target
                             else I18n.t1 "deeplink/open-block-error" target));
          Js.Promise.resolve ()

let graph_link ~force_new graph page block =
  match block with
  | Some id when not (Wire.is_canonical_uuid_string id) -> invalid_link ()
  | _ -> open_graph graph ~page ~block ~force_new

let plugin_action action =
  let rec find parts = function
    | ("models" | "commands" as group) :: rest when parts <> [] ->
        let id = String.concat "." (List.rev parts) and key = String.concat "." rest in
        if id = "" || key = "" then None else Some (id, group, key)
    | part :: rest -> find (part :: parts) rest
    | [] -> None in
  match String.split_on_char '.' action with
  | "plugin" :: rest -> find [] rest
  | _ -> None

let handle raw =
  let uri = Uri.of_string raw in
  let param = Uri.get_query_param uri in
  let path = Uri.path uri in
  let rec target i =
    if i < String.length path && path.[i] = '/' then target (i + 1)
    else Uri.pct_decode (String.sub path i (String.length path - i)) in
  match Uri.scheme uri, Uri.host uri, path with
  | Some "logseq", Some "x-callback-url", "/quickCapture" ->
      Host_quick_capture.capture ~url:(param "url") ~title:(param "title")
        ~content:(param "content") ~page:(param "page") ~append:(param "append" = Some "true")
  | Some "logseq", Some "x-callback-url", "/invokeCommand" ->
      (match Option.bind (param "action") plugin_action with
       | Some (id, group, key) ->
           let* () = Native_embed.plugins_ready in
           Plugin_host.invoke_external ~id ~group ~key ~payload:(param "payload");
           Js.Promise.resolve ()
       | _ -> invalid_link ())
  | Some "logseq", Some "handbook", _ ->
      Handbook.open_link (target 0);
      Js.Promise.resolve ()
  | Some "logseq", Some (("graph" | "new-window") as host), path when String.length path > 1 ->
      graph_link ~force_new:(host = "new-window") (target 0) (param "page") (param "block-id")
  | _ -> invalid_link ()

(* In-app links can reach the graph resolver without an OS protocol handler. *)
let open_from_ui url =
  Host.enqueue (fun () ->
    ignore (handle url |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("Opening Logseq link failed", error);
      invalid_link ())))

external install : unit -> unit = "logseq_install_url_handler"
external pending : unit -> bool = "logseq_url_pending"
external take_url : unit -> string = "logseq_take_url"

(* Let the child check the destination in its own graph before routing.
   Routing directly to a missing journal would create it. *)
let startup_target =
  let param = Platform_native.hash_query_param in
  ref (match param "graph-repo", param "page", param "block-id" with
    | Some repo, page, block when page <> None || block <> None -> Some (repo, page, block)
    | _ -> None)

let dispatch () =
  match !startup_target with
  | None -> handle (take_url ())
  | Some (repo, page, block) ->
      startup_target := None;
      graph_link ~force_new:false repo page block

let busy = ref false

let pump () =
  if Option.is_some !startup_target || pending () then
    Native_embed.with_entry_lock (fun () ->
      if not !busy && (Runtime.model ()).phase = Model.Ready
         && not (Plugin_host.command_pending ())
         && not (Router.navigation_pending ()) then begin
        busy := true;
        ignore (Js.Promise.resolve ()
                |> Js.Promise.then_ dispatch
                |> Js.Promise.catch (fun error ->
                    Ui_services.log_error ("Opening Logseq link failed", error);
                    invalid_link ())
                |> Js.Promise.then_ (fun () -> busy := false; Js.Promise.resolve ()))
      end)
