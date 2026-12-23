(* Keep graph-only bindings separate so a global edit cannot export another
   binding from the current graph to every other graph. *)
let overrides = Hashtbl.create 4

let entries = function
  | Wire.Map pairs -> pairs
  | _ -> invalid_arg "Expected an EDN map"

let apply changes bindings =
  List.fold_left (fun pairs (id, value) ->
    match value with
    | None -> Settings_state.map_dissoc id pairs
    | Some binding -> Settings_state.map_assoc id binding pairs)
    bindings changes

(* A graph transaction may finish after the next Keymap edit. Overlay
   outstanding edits in submission order until their own writes settle. *)
let pending = ref []

let graph_bindings repo =
  let saved = Option.value (Hashtbl.find_opt overrides repo) ~default:[] in
  List.fold_right (fun (target, changes) bindings ->
    if target = repo then apply changes bindings else bindings) !pending saved

let global_bindings config =
  match Wire.get config "shortcuts" with
  | Some value -> entries value
  | None ->
      (* Profiles created before global shortcut persistence. *)
      match Ui_services.storage_get "ls-shortcuts" with
      | None -> []
      | Some text -> entries (Edn.parse_exact text)

let read () =
  try
    let text = Global_files.config () in
    let text = if String.trim text = "" then "{}" else text in
    let global = global_bindings (Edn.parse_exact text) in
    let graph = graph_bindings (Runtime.repo ()) in
    let inherited = List.filter (fun (key, _) -> not (List.mem_assoc key graph)) global in
    Some (Edn.to_string (Wire.Map (graph @ inherited)))
  with (Sys_error _ | Edn.Parse_error _ | Invalid_argument _) as error ->
    Sdk_config.report_config_error ~path:"config/config.edn" error;
    Some (Edn.to_string (Wire.Map (graph_bindings (Runtime.repo ()))))

let set_bindings config bindings =
  Wire.Map (Settings_state.map_assoc "shortcuts" (Wire.Map bindings) (entries config))

let update ~(restore : Keymap_data.sources option) compute =
  let repo = Runtime.repo () in
  let config, changes, snapshot =
    Global_files.update "config.edn" (fun () -> Global_files.default_config) (fun text ->
      let text = if String.trim text = "" then "{}" else text in
      let original = Edn.parse_exact text in
      ignore (Sdk_config.validate_config_content text);
      let data, previous = compute () in
      let select bindings = List.map (fun (id, _) -> id, Wire.get bindings id) previous in
      let global = global_bindings original in
      let current = Keymap_data.{
        repo; global = select (Wire.Map global);
        graph = select (Wire.Map (graph_bindings repo))
      } in
      let global_changes, graph_changes = match restore with
        | Some sources ->
            if sources.repo <> repo then invalid_arg "Shortcut undo belongs to another graph";
            (* Each edit writes identical values to both scopes. A graph override
               can hide a later global edit from the effective revision check. *)
            if repo <> "" && current.global <> current.graph then
              invalid_arg "Cannot undo a stale shortcut change";
            sources.global, sources.graph
        | None ->
            let edits = select (Edn.parse_exact data) in
            edits, edits
      in
      let config, content = Sdk_config.edit_config text (fun config ->
        set_bindings config (apply global_changes global)) in
      content, (config, graph_changes, Keymap_data.{ previous; sources = Some current }))
  in
  Sdk_config.set_global_config config;
  if repo <> "" then begin
    let edit = repo, changes in
    pending := edit :: !pending;
    let finish () = pending := List.filter (fun item -> item != edit) !pending in
    let write = Sdk_config.mutate_config repo (fun graph ->
      let bindings = match Wire.get graph "shortcuts" with
        | Some value -> entries value
        | None -> [] in
      set_bindings graph (apply changes bindings)) in
    ignore (write
      |> Js.Promise.then_ (fun () -> finish (); Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
        finish ();
        Keymap_data.reload_shortcuts ();
        Ui_services.log_error ("Graph shortcut save failed", error);
        Toast.error (I18n.t "ui/save-changes-error");
        Js.Promise.resolve ()))
  end;
  !Platform_native.preferences_changed ();
  snapshot

let install () =
  Keymap_data.read_storage := read;
  Keymap_data.update_storage := update;
  Sdk_config.on_graph_shortcuts := (fun repo -> function
    | Some (Wire.Map pairs) -> Hashtbl.replace overrides repo pairs
    | _ -> Hashtbl.remove overrides repo)
