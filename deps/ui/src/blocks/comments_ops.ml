(* Comment operations — the non-view half of comments.ml kept separate so
   the document-level editor dispatch (editor_keys) can submit/delete
   comments without depending on the view module. *)

open Promise_ext

module W = Wire

let comment_ident = "logseq.class/Comment"
let comments_area_ident = "logseq.class/Comments"

let is_comments_area (b : Model.block) =
  b.block_is_comments_area || List.mem comments_area_ident b.block_tag_idents

let is_comment ?parent (b : Model.block) =
  b.block_is_comment || List.mem comment_ident b.block_tag_idents
  || Option.fold ~none:false ~some:is_comments_area parent

(* A direct child of a Comments area is a comment even without its own tag. *)
let comment_target_block_p ~parent b =
  not (is_comments_area b || is_comment ?parent b)

let eligible_targets ~parent_of blocks =
  List.filter (fun b -> comment_target_block_p ~parent:(parent_of b) b) blocks

let can_comment ~parent_of blocks =
  List.exists (fun b -> comment_target_block_p ~parent:(parent_of b) b) blocks

let comment_owned_by ~current_user (block : Model.block) =
  let author = Option.bind block.block_created_by (fun a -> a.Model.author_uuid) in
  match author, current_user with
  | Some author, Some user -> author = user
  | None, None -> true
  | _ -> false

let reply_focus_request : (string * string) option ref = ref None

let take_reply_focus_request uuid =
  if !reply_focus_request = Some (Runtime.repo (), uuid) then begin
    reply_focus_request := None;
    true
  end else false

let reveal uuid =
  match Ui_services.dom_by_id ("area-" ^ uuid) with
  | None -> ()
  | Some area ->
      area.Ui_services.scroll_into_view_nearest ();
      (match area.query ".ls-comment-add textarea" with
       | Some input ->
           reply_focus_request := None;
           input.Ui_services.focus ()
       | None -> Option.iter (fun placeholder -> placeholder.Ui_services.click ())
           (area.query ".ls-comment-reply-placeholder"))

let request_reveal uuid =
  let repo = Runtime.repo () in
  if repo <> "" then reply_focus_request := Some (repo, uuid)

let reveal_if_requested uuid =
  if !reply_focus_request = Some (Runtime.repo (), uuid) then reveal uuid

(* cljs ensure-comments-area-for-selected-blocks!: reduce the incoming
   refs to top-level comment targets before touching the worker. Selection
   membership can outlive a virtualized row; unresolved rows are preserved
   rather than dropped because the loaded model cannot prove them nested or
   ineligible. *)
let eligible_target_uuids uuids =
  let selected = Editor_state.String_set.of_list uuids in
  (* Master filters through the entity's real :block/parent chain. Scan
     block_children rather than children_of here: embedded rows are a view
     projection, not a containment relation, so an embedded occurrence must
     not make the embed host the source block's ancestor. *)
  let rec data_parent_in blocks uuid =
    match blocks with
    | [] -> None
    | parent :: rest ->
        if
          List.exists
            (fun (child : Model.block) -> child.Model.block_uuid = Some uuid)
            parent.Model.block_children
        then Some parent
        else (
          match data_parent_in parent.Model.block_children uuid with
          | Some _ as found -> found
          | None -> (
              (* Embedded roots are not children of their host, but their
                 descendants keep their real source-tree relationships. *)
              match data_parent_in parent.Model.block_embed_children uuid with
              | Some _ as found -> found
              | None -> data_parent_in rest uuid))
  in
  let data_parent uuid =
    let scope =
      Editor_state.selection_owner_scope (Editor_state.interaction_scope ())
    in
    match Editor_state.outliner_blocks_in_scope scope with
    | Some blocks -> data_parent_in blocks uuid
    | None -> None
  in
  let parent_of (b : Model.block) =
    Option.bind b.Model.block_uuid data_parent
  in
  let rec selected_ancestor uuid =
    match data_parent uuid with
    | Some parent -> (
        match parent.Model.block_uuid with
        | Some parent_uuid ->
            Editor_state.String_set.mem parent_uuid selected
            || selected_ancestor parent_uuid
        | None -> false)
    | None -> false
  in
  List.filter
    (fun uuid ->
      match Editor_state.find uuid with
      | None -> true
      | Some block ->
          (not (selected_ancestor uuid))
          && comment_target_block_p ~parent:(parent_of block) block)
    uuids

let ensure_for ~on_ready uuids =
  let uuids = eligible_target_uuids uuids in
  match (Runtime.model ()).Model.repo, uuids with
  | None, _ | _, [] -> ()
  | Some repo, _ ->
      (let* area =
         Runtime.invoke2 "thread-api/ensure-comments-area-for-blocks"
           (W.String repo)
           (W.List (List.map (fun u -> W.String u) uuids))
       in
       if Runtime.repo () <> repo then Js.Promise.resolve ()
       else
         let uuid = W.map_get_uuid area "block/uuid" in
         reply_focus_request := Option.map (fun uuid -> repo, uuid) uuid;
         let* () = Outliner_ops.refresh_page () in
         if Runtime.repo () = repo then
           Option.iter (fun uuid ->
             Editor_state.set_collapsed uuid false;
             on_ready uuid;
             reveal_if_requested uuid)
             uuid;
         Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
           Ui_services.log_error ("Opening comment thread failed", error);
           Js.Promise.resolve ())
      |> ignore

(* cljs insert-comment! — api-insert-new-block! under the comments area
   (end position) tagged logseq.class/Comment *)
let insert_comment_op area_uuid text =
  let blk =
    W.Map
      [ (W.String "block/uuid", W.Uuid (Ui_services.env_random_uuid ()))
      ; (W.String "block/title", W.String text)
      ; (W.Keyword "block/tags", W.Set [ W.Keyword comment_ident ])
      ]
  in
  Outliner_ops.insert_blocks ~bottom:true [ blk ] area_uuid ~sibling:false

let add_box_of area_uuid =
  Option.bind (Ui_services.dom_by_id ("area-" ^ area_uuid))
    (fun area -> area.Ui_services.query ".ls-comment-add textarea")

let submitting : (string * string, unit) Hashtbl.t = Hashtbl.create 8

let submit area_uuid =
  match add_box_of area_uuid with
  | Some ta ->
      let original = ta.Ui_services.value () in
      let text = String.trim original in
      let repo = Runtime.repo () in
      let key = repo, area_uuid in
      if text <> "" && not (Hashtbl.mem submitting key) then (
        Hashtbl.add submitting key ();
        (let* () = Outliner_ops.apply_and_refresh
             [ insert_comment_op area_uuid text ] in
         Hashtbl.remove submitting key;
         if Runtime.repo () = repo && ta.Ui_services.connected ()
            && ta.Ui_services.value () = original then (
           ta.Ui_services.set_value "";
           ta.Ui_services.set_text "");
         Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
             Hashtbl.remove submitting key;
             Ui_services.log_error ("Comment submission failed", error);
             Js.Promise.resolve ())
        |> ignore)
  | None -> ()

let delete uuid =
  match (Runtime.model ()).Model.repo with
  | Some repo ->
      ignore
        (let* _ =
          Runtime.invoke2 "thread-api/delete-comment" (W.String repo)
            (W.String uuid)
        in
        Outliner_ops.refresh_page ())
  | None -> ()
