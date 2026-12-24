open Logseq_tui

let () =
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
      let on_key = Session.key ~save:(Graph.save config) ~reload terminal app in
      let on_resize ~cols ~rows = ignore (Lui_app.send app (Outline.Resize (cols, rows))) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app))
        (fun () -> Lui_tui.run ~on_key ~on_resize terminal app)
