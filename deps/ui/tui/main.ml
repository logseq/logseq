open Logseq_tui

(* Only the terminal thread touches the app. Replay typeahead after the
   write and refresh establish which block owns the next keystroke. *)
let run config terminal app =
  let pending = ref None and keys = Queue.create () in
  let submit job =
    let result = Atomic.make None in
    let work () =
      let outcome = try Ok (job ()) with exn -> Error exn in
      Atomic.set result (Some outcome)
    in
    pending := Some (Thread.create work (), result)
  in
  let dispatch = Session.key ~submit ~save:(Graph.save config)
      ~reload:(Graph.load config) terminal app in
  let on_key k =
    match !pending with
    | Some _ -> Queue.add k keys; true
    | None -> dispatch k
  in
  let on_tick () =
    match !pending with
    | None -> ()
    | Some (thread, result) ->
        match Atomic.get result with
        | None -> ()
        | Some outcome ->
            Thread.join thread;
            pending := None;
            let next : Outline.t = match outcome with Ok m -> m | Error exn -> raise exn in
            let cols, rows = Lui_tui.size terminal in
            ignore (Lui_app.send app (Outline.Replace { next with cols; rows }));
            ignore (Lui_app.flush app);
            if Option.is_some next.error then Queue.clear keys;
            while Option.is_none !pending && not (Queue.is_empty keys) do
              let k = Queue.take keys in
              if dispatch k then ignore (Lui_app.flush app)
              else Lui_tui.handle terminal app k
            done
  in
  let on_resize ~cols ~rows = ignore (Lui_app.send app (Outline.Resize (cols, rows))) in
  Fun.protect ~finally:(fun () ->
    Option.iter (fun (thread, _) -> Thread.join thread) !pending;
    ignore (Lui_app.dispose app))
    (fun () -> Lui_tui.run ~on_tick ~on_key ~on_resize terminal app)

let () =
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let cli = ref "logseq" and graph = ref "" and page = ref "" and root = ref None in
  let usage = "logseq-tui --graph NAME --page TITLE [--root-dir DIR] [--cli PATH]" in
  let options = [
    "--graph", Arg.Set_string graph, "Name of an existing Logseq graph";
    "--page", Arg.Set_string page, "Page to open";
    "--root-dir", Arg.String (fun dir -> root := Some dir), "Logseq CLI root";
    "--cli", Arg.Set_string cli, "Logseq executable"
  ] in
  Arg.parse options (fun arg -> raise (Arg.Bad arg)) usage;
  if !graph = "" || !page = "" then (Arg.usage options usage; exit 2);
  let config = Graph.{ cli = !cli; graph = !graph; page = !page; root = !root } in
  let reload = Graph.load config in
  match reload () with
  | Error message -> prerr_endline message; exit 1
  | Ok blocks ->
      let terminal = Lui_tui.create ~cols:80 ~rows:24 () in
      let app = Session.create terminal !page blocks in
      run config terminal app
