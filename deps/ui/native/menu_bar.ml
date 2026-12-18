(* Native menubar commands. The native host posts platform_event
   "menu-*" envelopes; each is routed to the same reducer action or
   dialog the in-app keymap and sidebar buttons already use. *)

let install () =
  let route name action =
    Platform.add_event_listener name (fun _ -> Runtime.send action)
  in
  route "menu-toggle-left-sidebar" Action.Toggle_left_sidebar;
  (* Mouse X1/X2 navigation buttons arrive as dedicated platform events
     rather than key events, so keymap shortcut recording cannot capture
     them as keystrokes. *)
  (* mouse X1/X2 navigation: per-pane history of the focused leaf when
     it has entries (the tiling model owns navigation inside panes);
     otherwise the browser-style route history still handles non-pane
     navigation *)
  let pane_nav backward =
    match !Layout_state.st_ref with
    | Some lst ->
        if backward then Layout_state.nav_back lst else Layout_state.nav_fwd lst
    | None ->
        if backward then Ui_services.nav_back () else Ui_services.nav_forward ()
  in
  Platform.add_event_listener "nav-back" (fun _ -> pane_nav true);
  Platform.add_event_listener "nav-forward" (fun _ -> pane_nav false);
  Platform.add_event_listener "menu-toggle-right-sidebar" (fun _ ->
      Runtime.send Action.Toggle_right_sidebar;
      Option.iter Sidebar_state.ensure_contents !Sidebar_state.st_ref);
  Platform.add_event_listener "menu-reload" (fun _ -> Router.reload ());
  Platform.add_event_listener "menu-new-window" (fun _ ->
      match !(Runtime.current_graph_uuid) with
      | Some uuid -> Platform.open_url ("#/?graph-id=" ^ uuid)
      | None -> ());
  Platform.add_event_listener "menu-toggle-search" (fun _ ->
      Cmdk_state.open_latest ());
  Platform.add_event_listener "menu-toggle-wide-mode" (fun _ ->
      Settings_state.toggle_wide_mode ());
  Platform.add_event_listener "menu-open-settings" (fun payload ->
      let tab =
        match payload with
        | Js.Json.JObject kvs -> (
            match List.assoc_opt "tab" kvs with
            | Some v -> Js.Json.decodeString v
            | None -> None)
        | _ -> None
      in
      (match tab with
      | Some t ->
          let already_open = Dialogs_state.is_open "settings" in
          (* A closed dialog consumes pending_tab in its mount-time
             activate. Consuming it here instead lets that activation
             overwrite the requested tab with the general default when
             the platform event runs inside an outer flush. *)
          Settings_state.open_at t;
          Dialogs_state.open_ "settings";
          if already_open then (
            Settings_state.set_tab t;
            Settings_state.clear_pending_tab ())
      | None ->
          Settings_state.note_menu_open ();
          Dialogs_state.open_ "settings";
          if Dialogs_state.is_open "settings" && Settings_state.ready () then Settings_state.set_tab "general"))
