(* "ls:editor-command" document event — context-menu and slash command
   actions. detail = {command : string, block? : uuid, value? : string}.
   Command ids are stable strings emitted by Popups_state; labels stay
   purely presentational.

   One implementation runs on every host: clipboard writes, sidebar /
   dialog dispatch, file picking and plugin context execution are
   installed per runtime as capabilities; a capability the host does
   not provide reports unavailable instead of faking success. *)

open Promise_ext
module W = Wire
module S = String

(* a capability the host may or may not provide *)
type 'a capability =
  | Supported of 'a
  | Unavailable

type host =
  { (* write text to the system clipboard *)
    clipboard_write : string -> unit
  ; (* open the host file picker for asset upload *)
    pick_files : unit -> unit
  ; (* reveal a local asset file in the host file manager *)
    show_file_in_folder : (string -> unit) capability
  ; (* run "plugin-ctx:<plugin-id>/<command-key>" — absent where no
       plugin runtime exists *)
    exec_plugin_ctx :
      (uuid:string -> plugin:string -> key:string -> unit) capability
  ; (* developer-facing error log (console / stderr) *)
    report_error : string -> string -> unit
  }

type outcome =
  | Handled
  | Unavailable_command of string (* recognized, host lacks the capability *)
  | Unimplemented of string (* recognized, not built on any host yet *)
  | Unknown of string
  | No_target

let installed : host option ref = ref None

let install_host h = installed := Some h

let host () =
  match !installed with
  | Some h -> h
  | None -> invalid_arg "editor command host not installed"

let repo = Runtime.repo

let batch_set uuids prop v =
  Outliner_ops.op "batch-set-property"
    [ Outliner_ops.uuids_list uuids; W.Keyword prop; v; W.Map [] ]
;;

let batch_remove uuids prop =
  Outliner_ops.op "batch-remove-property"
    [ Outliner_ops.uuids_list uuids; W.Keyword prop ]
;;

let apply ops = ignore (Outliner_ops.apply_and_refresh ops)

(* cosmetic property writes: while an editor is open the apply's
   sync-db-changes broadcast already arms the debounced reload *)
let apply_soft ops =
  ignore (Outliner_ops.apply_and_refresh_deferred ops)

(* cljs batch-set-property-closed-value!: find the closed-value entity
   whose content matches, then set it by db/id. *)
let set_closed_value (h : host) targets prop content =
  ignore
    (let* w =
      Runtime.invoke2 "thread-api/get-property-closed-values"
        (W.String (repo ())) (W.Keyword prop)
    in
    let rows =
      match w with
      | W.Array xs | W.List xs -> xs
      | _ -> []
    in
    let hit =
      List.find_opt
        (fun r ->
          let eq s =
            S.equal (S.lowercase_ascii s) (S.lowercase_ascii content)
          in
          (match W.get r "logseq.property/value" with
           | Some (W.String s) -> eq s
           | _ -> false)
          ||
          (match W.get r "block/title" with
           | Some (W.String s) -> eq s
           | _ -> false))
        rows
    in
    (match hit with
     | Some r -> (
         match W.map_get_int r "db/id" with
         | Some id ->
             apply_soft [ batch_set targets prop (W.Int id) ]
         | None -> ())
     | None ->
         h.report_error "closed value not found" content);
    Js.Promise.resolve ())
;;

let current_block fallback =
  match fallback with
  | Some u -> Some u
  | None -> Editor_state.editing_uuid ()
;;

(* The menu anchor only represents the selection in its own outline. *)
let selection_target ~scope uuid =
  Editor_state.selection_scope () = scope && Editor_state.is_selected uuid

let target_uuids ~scope uuid =
  if selection_target ~scope uuid then Editor_actions.selected_uuids ()
  else [uuid]

let get_blocks repo_name uuids =
  let request uuid =
    W.Map [ W.String "id", W.Uuid uuid
          ; W.String "opts", W.Map [W.kw "children?", W.Bool false] ]
  in
  let* result = Runtime.invoke2 "thread-api/get-blocks" (W.String repo_name)
      (W.Array (List.map request uuids)) in
  Js.Promise.resolve (List.filter_map W.block_of_pair (W.elems result))

let toggle_numbered_list uuids =
  let prop = "logseq.property/order-list-type" in
  match (Runtime.model ()).Model.repo, uuids with
  | None, _ | _, [] -> ()
  | Some graph, _ ->
      ignore (let* blocks = get_blocks graph uuids in
        if graph = repo () && List.length blocks = List.length uuids then begin
          let numbered block = Decode.order_list_type_of_wire block = Some "number" in
          apply_soft [if List.for_all numbered blocks then batch_remove uuids prop
                      else batch_set uuids prop (W.String "number")]
        end;
        Js.Promise.resolve ())

(* A long-form block shows everything below it as paragraphs. Toggle the
   whole selection together: all on unless every block is already on. *)
let toggle_long_form uuids =
  let prop = "logseq.property/long-form?" in
  match (Runtime.model ()).Model.repo, uuids with
  | None, _ | _, [] -> ()
  | Some graph, _ ->
      ignore (let* blocks = get_blocks graph uuids in
        if graph = repo () && List.length blocks = List.length uuids then begin
          let long_form block = W.get block prop = Some (W.Bool true) in
          apply_soft [if List.for_all long_form blocks then batch_remove uuids prop
                      else batch_set uuids prop (W.Bool true)]
        end;
        Js.Promise.resolve ())

(* Cycle each block from its own current status. Group identical writes so
   the whole selection produces a single transaction and undo entry. *)
let cycle_todos uuids =
  let prop = "logseq.property/status" in
  match (Runtime.model ()).Model.repo, uuids with
  | None, _ | _, [] -> ()
  | Some graph, _ ->
      ignore (let* blocks = get_blocks graph uuids in
        let* values = Runtime.invoke2 "thread-api/get-property-closed-values"
            (W.String graph) (W.Keyword prop) in
        let status name =
          List.find_map (fun row ->
            let row = Properties_data.untag row in
            if Properties_data.getk row "db/ident" = Some (prop ^ "." ^ name)
            then Properties_data.geti row "db/id" else None) (W.elems values)
        in
        (match status "todo", status "doing", status "done" with
         | Some todo, Some doing, Some done_
           when repo () = graph && List.length uuids = List.length blocks ->
             let next block =
               match Option.bind (W.get block prop) Properties_data.entity_id_of with
               | Some id when id = todo -> Some doing
               | Some id when id = doing -> Some done_
               | Some id when id = done_ -> None
               | _ -> Some todo
             in
             let updates = List.map2 (fun u b -> u, next b) uuids blocks in
             let group value =
               let ids = List.filter_map (fun (u, v) ->
                 if v = value then Some u else None) updates in
               match ids, value with
               | [], _ -> None
               | _, None -> Some (batch_remove ids prop)
               | _, Some id -> Some (Outliner_ops.batch_set_property ids prop
                   (W.Int id) ~entity_id:true)
             in
             apply (List.filter_map group [Some todo; Some doing; Some done_; None])
         | _ -> ());
        Js.Promise.resolve ())

(* "upload" needs no block target — dispatch it before the uuid check
   like the event listeners it replaces did. *)
let run ~scope ~command ~block ~value ~occurrence_id ~occurrence_type : outcome =
  let h = host () in
  match command with
  | "upload" ->
      h.pick_files ();
      Handled
  | ("copy" | "cut" | "delete" | "cut-from-block-menu" | "delete-from-block-menu")
    when Option.exists (selection_target ~scope) block ->
      (match command with
       | "copy" -> Editor_actions.copy_selection_text ()
       | "cut" -> Editor_actions.cut_selection_text ()
       | "cut-from-block-menu" -> Editor_actions.cut_selection_from_block_menu ()
       | "delete-from-block-menu" -> Editor_actions.delete_selection_from_block_menu ()
       | _ -> Editor_actions.delete_selection ());
      Handled
  | _ -> (
      match current_block block with
      | None -> No_target
      | Some uuid -> (
          let targets = target_uuids ~scope uuid in
          match command with
          | "copy-ref" ->
              h.clipboard_write
                (String.concat "\n"
                   (List.map (fun target -> "[[" ^ target ^ "]]") targets));
              Handled
          | "copy-block-url" ->
              Page_ops.copy_url ~block:true (Some uuid);
              Handled
          | "show-file-in-folder" -> (
              match h.show_file_in_folder with
              | Supported show ->
                  show uuid;
                  Handled
              | Unavailable ->
                  h.report_error "editor command unavailable on this host" command;
                  Unavailable_command command)
          | "copy" ->
              let title =
                match Editor_state.find uuid with
                | Some b -> b.Model.block_title
                | None -> ""
              in
              h.clipboard_write title;
              Handled
          | "cut" | "cut-from-block-menu" ->
              Editor_actions.cut_block_text uuid;
              Handled
          | "delete" | "delete-from-block-menu" ->
              apply [ Outliner_ops.delete_blocks [ uuid ] ];
              Handled
          (* text-level editing commands — act on the edit model's
             selection inside .block-editor, not on block entities. The
             edit context menu emits these; neither web nor native shows
             a native edit menu over our overlay selection *)
          | "edit-copy" -> (
              match Editor_actions.edit_model uuid with
              | Some m -> (
                  match Edit_model.selection_range m with
                  | Some (lo, hi) ->
                      h.clipboard_write
                        (String.sub m.Edit_model.source lo (hi - lo));
                      Handled
                  | None -> Handled)
              | None -> No_target)
          | "edit-cut" -> (
              match Editor_actions.edit_model uuid with
              | Some m -> (
                  match Edit_model.selection_range m with
                  | Some (lo, hi) ->
                      h.clipboard_write
                        (String.sub m.Edit_model.source lo (hi - lo));
                      Editor_actions.splice_range uuid lo hi "";
                      Outliner_ops.schedule_save uuid
                        (Editor_actions.live_buffer uuid);
                      Handled
                  | None -> Handled)
              | None -> No_target)
          | "edit-paste" -> (
              match Editor_actions.edit_model uuid with
              | Some _ ->
                  ignore (Editor_actions.paste_clipboard_structured uuid);
                  Handled
              | None -> No_target)
          | "edit-select-all" -> (
              match Editor_actions.edit_model uuid with
              | Some _ ->
                  Editor_actions.update_model uuid Edit_model.select_all;
                  ignore (Editor_actions.refresh_overlay uuid);
                  Handled
              | None -> No_target)
          | "expand-children" | "collapse-children" ->
              let collapsed = command = "collapse-children" in
              Runtime.publish_together (fun () ->
                List.iter (fun target -> Editor_state.set_collapsed ~scope target collapsed) targets);
              apply [Outliner_ops.collapse_expand (List.map (fun u -> u, collapsed) targets)];
              Handled
          | "set-color" -> (
              match value with
              | Some c when c <> "" ->
                  (* the worker's set-block-property resolves a string
                     value into the property's closed-value entity
                     (creating it when missing), the same call cljs
                     set-block-property! makes *)
                  apply_soft
                    [ batch_set targets
                        "logseq.property/background-color" (W.String c) ];
                  Handled
              | _ ->
                  apply_soft
                    [ batch_remove targets "logseq.property/background-color" ];
                  Handled)
          | "set-heading" -> (
              (match value with
               | Some "auto" ->
                   apply_soft
                     [ batch_set targets "logseq.property/heading" (W.Bool true) ]
               | Some v ->
                   (try
                      apply_soft
                        [ batch_set targets "logseq.property/heading"
                            (W.Int (int_of_string v)) ]
                    with _ ->
                      apply_soft
                        [ batch_remove targets "logseq.property/heading" ])
               | None ->
                   apply_soft
                     [ batch_remove targets "logseq.property/heading" ]);
              Handled)
          | "toggle-numbered-list" ->
              toggle_numbered_list targets;
              Handled
          | "toggle-long-form" ->
              toggle_long_form targets;
              Handled
          | "make-flashcard" ->
              ignore
                (let* w =
                  Runtime.invoke2 "thread-api/get-case-page" (W.String (repo ()))
                    (W.String "Card")
                in
                (match W.map_get_int w "db/id" with
                 | Some dbid ->
                     apply_soft
                       [ Outliner_ops.batch_set_property targets "block/tags"
                           (W.Int dbid) ~entity_id:true ]
                 | None -> ());
                Js.Promise.resolve ());
              Handled
          | cmd when String.length cmd > 7 && String.sub cmd 0 7 = "status-" ->
              set_closed_value h targets "logseq.property/status"
                (String.sub cmd 7 (String.length cmd - 7));
              Handled
          | "priority-none" ->
              apply_soft [ batch_remove targets "logseq.property/priority" ];
              Handled
          | cmd when String.length cmd > 9 && String.sub cmd 0 9 = "priority-" ->
              set_closed_value h targets "logseq.property/priority"
                (String.sub cmd 9 (String.length cmd - 9));
              Handled
          | cmd when String.length cmd > 8 && String.sub cmd 0 8 = "heading-" -> (
              (match String.sub cmd 8 (String.length cmd - 8) with
               | "normal" | "clear" ->
                   apply_soft [ batch_remove targets "logseq.property/heading" ]
               | "auto" ->
                   apply_soft
                     [ batch_set targets "logseq.property/heading" (W.Bool true) ]
               | n -> (
                   try
                     apply_soft
                       [ batch_set targets "logseq.property/heading"
                           (W.Int (int_of_string n)) ]
                   with _ -> ()));
              Handled)
          | "quote" ->
              (* wrap current block title in markdown quote *)
              let b = Editor_state.find uuid in
              let title =
                match b with Some x -> x.Model.block_title | None -> ""
              in
              ignore
                (let* sop = Outliner_ops.save_block_parsed uuid ("> " ^ title) in
                 Outliner_ops.apply_and_refresh_deferred [ sop ]);
              Handled
          | "add-comment" ->
              (* cljs add-comment-to-current-context! /
                 reveal-comments-area! {:focus-editor? true} — create the
                 thread then focus the new empty comment editor *)
              Comments_ops.ensure_for ~on_ready:(fun _ -> ()) targets;
              Handled
          | "copy-export-as" ->
              (* cljs export-blocks: block ctx menu -> [block] :block; the
                 selection ctx menu exports the top-level selected roots *)
              let uuids =
                if selection_target ~scope uuid then
                  let selected = Editor_state.selected () in
                  List.filter
                    (fun target ->
                      not (Editor_actions.has_selected_ancestor selected target))
                    targets
                else targets
              in
              Export_state.arm_blocks uuids;
              Ui_services.dom_open_dialog "export-page";
              Handled
          | "cycle-todo" ->
              cycle_todos targets;
              Handled
          | "deadline" | "scheduled" | "date-picker"
          | "set-icon" | "add-reaction" ->
              h.report_error "editor command not implemented" command;
              Unimplemented command
          | _ ->
              if String.starts_with ~prefix:"plugin-portable-ctx:" command then (
                let rest = String.sub command 20 (String.length command - 20) in
                match String.rindex_opt rest '/' with
                | Some i ->
                    Plugin_host.invoke_chrome_block_context
                      ~id:(String.sub rest 0 i)
                      ~key:(String.sub rest (i + 1) (String.length rest - i - 1))
                      ~occurrence_id ~occurrence_type uuid;
                    Handled
                | None -> Unknown command)
              else
              (* plugin block-context-menu-item — "plugin-ctx:<pid>/<key>" *)
              if String.starts_with ~prefix:"plugin-ctx:" command then (
                let rest =
                  String.sub command 11 (String.length command - 11)
                in
                match String.rindex_opt rest '/' with
                | Some i -> (
                    match h.exec_plugin_ctx with
                    | Supported exec ->
                        exec ~uuid
                          ~plugin:(String.sub rest 0 i)
                          ~key:(String.sub rest (i + 1)
                                  (String.length rest - i - 1));
                        Handled
                    | Unavailable ->
                        h.report_error
                          "editor command unavailable on this host" command;
                        Unavailable_command command)
                | None ->
                    h.report_error "unknown editor command" command;
                    Unknown command)
              else begin
                h.report_error "unknown editor command" command;
                Unknown command
              end))
;;
