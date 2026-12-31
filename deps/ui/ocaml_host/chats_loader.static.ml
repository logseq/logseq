let load ~exe_dir:_ =
  Native_chats_backend.register
    {
      view = Chats_pane.view;
      observe_layout = Chats_pane.observe_layout;
      shutdown = Chats_pane.shutdown;
      loopback = Chats_endpoint.create;
      deliver_files = Chats_host.deliver_files;
      deliver = Chats_host.deliver;
      confirm_paths = Chats_host.confirm_paths;
      pasted = Chats_draft.pasted;
    }
