(* Keep graph-only bindings separate so a global edit cannot export another
   binding from the current graph to every other graph. *)
let overrides = Hashtbl.create 4

let entries = function
  | Wire.Map pairs -> pairs
  | _ -> invalid_arg "Expected an EDN map"

let merge global graph =
  graph @ List.filter (fun (key, _) -> not (List.mem_assoc key graph)) global

let graph_bindings repo =
  Option.value (Hashtbl.find_opt overrides repo) ~default:[]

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
    Some (Edn.to_string (Wire.Map (merge global graph)))
  with (Sys_error _ | Edn.Parse_error _ | Invalid_argument _) as error ->
    Sdk_config.report_config_error ~path:"config/config.edn" error;
    Some (Edn.to_string (Wire.Map (graph_bindings (Runtime.repo ()))))

let set_bindings config bindings =
  Wire.Map (Settings_state.map_assoc "shortcuts" (Wire.Map bindings) (entries config))

let apply changes bindings =
  List.fold_left (fun pairs (id, _, value) ->
    match value with
    | None -> Settings_state.map_dissoc id pairs
    | Some binding -> Settings_state.map_assoc id binding pairs)
    bindings changes

let reverse bindings changes =
  List.map (fun (id, before, after) ->
    if Wire.get (Wire.Map bindings) id <> after then
      invalid_arg "Cannot undo a stale shortcut change";
    id, after, before) changes

let edit_global change =
  Global_files.update "config.edn" (fun () -> Global_files.default_config) (fun text ->
    let text = if String.trim text = "" then "{}" else text in
    let original = Edn.parse_exact text in
    ignore (Sdk_config.validate_config_content text);
    let global = global_bindings original in
    let changes, result = change global in
    if changes = [] then text, (original, result)
    else
      let config, content = Sdk_config.edit_config text (fun config ->
        set_bindings config (apply changes global)) in
      content, (config, result))

let update ~(restore : Keymap_data.sources option) ~on_saved (compute : Keymap_data.compute) =
  let repo = Runtime.repo () in
  let prepare graph global =
    let changes raw effective =
      let data, previous = compute (fst (Keymap_data.parse_user_shortcuts (Wire.Map effective))) in
      List.map (fun (id, _) ->
        id, Wire.get (Wire.Map raw) id, Wire.get data id) previous
    in
    let global, graph = match restore with
      | Some sources ->
          if sources.repo <> repo then invalid_arg "Shortcut undo belongs to another graph";
          reverse global sources.global, reverse graph sources.graph
      | None ->
          changes global global, (if repo = "" then [] else changes graph (merge global graph))
    in
    global, Keymap_data.{repo; global; graph}
  in
  let saved sources =
    !Platform_native.preferences_changed ();
    on_saved (Keymap_data.Scoped sources)
  in
  if repo = "" then begin
    let config, sources = edit_global (prepare []) in
    Sdk_config.set_global_config config;
    saved sources
  end else begin
    (* The graph mutation queue supplies fresh, unmerged bindings for each
       edit. Do not hold the profile lock while waiting for the worker. *)
    let submitted = ref None in
    let write = Sdk_config.mutate_config repo (fun graph ->
      let bindings = match Wire.get graph "shortcuts" with
        | Some value -> entries value
        | None -> [] in
      let config, sources = edit_global (prepare bindings) in
      submitted := Some sources;
      Sdk_config.set_global_config config;
      set_bindings graph (apply sources.graph bindings)) in
    let failed error =
      Ui_services.log_error ("Graph shortcut save failed", error);
      Option.iter (fun (sources : Keymap_data.sources) ->
        try
          let config, () = edit_global (fun current ->
            let undo = List.filter_map (fun (id, before, after) ->
              if Wire.get (Wire.Map current) id = after then Some (id, after, before)
              else None) sources.global in
            undo, ()) in
          Sdk_config.set_global_config config
        with rollback_error -> Ui_services.log_error ("Shortcut rollback failed", rollback_error))
        !submitted;
      Keymap_data.reload_shortcuts ();
      Toast.error (I18n.t "ui/save-changes-error");
      Js.Promise.resolve ()
    in
    ignore (Js.Promise.chain write
      (fun () -> saved (Option.get !submitted); Js.Promise.resolve ()) failed)
  end

let install () =
  Keymap_data.read_storage := read;
  Keymap_data.update_storage := update;
  Sdk_config.on_graph_shortcuts := (fun repo -> function
    | Some (Wire.Map pairs) -> Hashtbl.replace overrides repo pairs
    | _ -> Hashtbl.remove overrides repo)
