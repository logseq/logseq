(* Comment thread areas — cljs components/block/comments.cljs +
   handler/comments.cljs.

   A block tagged logseq.class/Comments renders .ls-comments-area in place
   of the normal content row; its child blocks render as .ls-comment-row
   inside .ls-comments-list. Title editing reuses the standard
   editor surface so the delegated key/input/save machinery in
   Editor_keys/Editor_actions applies unchanged. *)

open Promise_ext
open Lui_elements

module S = Editor_state
module W = Wire
module U = I18n

let comments_area_ident = "logseq.class/Comments"

let is_comments_area = Comments_ops.is_comments_area
let comment_target_block_p = Comments_ops.comment_target_block_p
let eligible_targets = Comments_ops.eligible_targets
let can_comment = Comments_ops.can_comment

(* ---- write paths ---- *)

(* cljs reveal-comments-area!: scroll the area into view and focus its
   reply box *)
let reveal = Comments_ops.reveal

(* cljs add-comment-to-blocks! → ensure-comments-area-for-blocks then
   reveal; the endpoint inserts the area child when it does not exist yet *)
let ensure_for uuids = Comments_ops.ensure_for ~on_ready:(fun _ -> ()) uuids

(* cljs add-comment-to-current-context!: an editing blank block becomes
   the comments area itself; otherwise ensure an area for the editing
   block or the current selection *)
let add_comment () =
  match S.editing () with
  | Some e when String.trim e.S.buffer = "" ->
      let repo = Runtime.repo () in
      ignore
        (let* () =
           Outliner_ops.apply_and_refresh
             [ Outliner_ops.set_block_property e.S.uuid "block/tags"
                 (W.Keyword comments_area_ident)
             ]
         in
         (match S.editing () with
          | Some current when current.S.uuid = e.S.uuid
                              && current.S.scope = e.S.scope
                              && current.S.epoch == e.S.epoch ->
              Editor_actions.exit_edit ~select:false
          | _ -> ());
         if Runtime.repo () = repo then begin
           S.set_collapsed ~scope:e.S.scope e.S.uuid false;
           Comments_ops.request_reveal e.S.uuid;
           Comments_ops.reveal_if_requested e.S.uuid
         end;
         Js.Promise.resolve ())
  | _ -> (
      match S.editing () with
      | Some e when String.trim e.S.buffer <> "" ->
          let dirty =
            Outliner_ops.trim_title e.S.uuid e.S.buffer
            <> Outliner_ops.trim_title e.S.uuid e.S.base
            || Outliner_ops.pending_autosave_revision e.S.uuid <> None
          in
          if dirty then
            (* Master saves and leaves the current editor before opening the
               thread. exit_editing_session defers this callback behind the
               commit structure instead of racing the save. *)
            Editor_actions.exit_editing_session e (fun () -> ensure_for [ e.S.uuid ])
          else begin
            Editor_actions.exit_edit ~select:false;
            ensure_for [ e.S.uuid ]
          end
      | _ ->
          Editor_actions.exit_edit ~select:false;
          let uuids =
            match Editor_actions.selected_uuids () with
            | [] when (S.selection_state ()).selected_footer <> None -> []
            | [] -> (
                (* cmdk opens after the editor already blur-committed;
                   cljs still sees the edit block as the context *)
                match !(Editor_actions.last_edit_uuid) with
                | Some u -> [ u ]
                | None -> [])
            | sel -> sel
          in
          (match uuids with [] -> () | _ -> ensure_for uuids))

(* ---- view ---- *)

(* The comments title is product chrome, not a rendering of the area
   block's stored title. Keep it static and localized in every host. *)
let title_cell uuid : t =
  text ~key:("clab-" ^ uuid) ~style_class:"ls-comments-label"
    ~value:(U.t "block.comments/label") []

let comment_row uuid (b : Model.block) : t =
  box ~key:("crw-" ^ uuid) ~style_class:"ls-comment-row"
    [ box ~key:("crm-" ^ uuid) 
        [ box ~key:("crmeta-" ^ uuid)  []
        ; box ~key:("crb-" ^ uuid) 
            (Render.title (S.title_for uuid b.Model.block_title))
        ]
    ; box ~key:("cra-" ^ uuid) ~style_class:"ls-comment-actions"
        [ (* data-comment-uuid dropped — direct on_press covers the
             action; the delegated editor_keys lookup now no-ops *)
          Ui_components.icon_button ~key:("crd-" ^ uuid)
            ~style_class:"ls-comment-delete"
            ~variant:`ghost ~size:`icon
            ~label:(U.t "ui/delete")
            ~icon:(`app "trash")
            ~on_press:(fun _ -> Comments_ops.delete uuid)
            []
        ]
    ]

(* cljs comment-box: a bare textarea plus the send-button submit —
   reveal()/submit() still resolve the box by '.ls-comment-add textarea'
   and the textarea kind renders a real <textarea> *)
let add_box uuid : t =
  box ~key:("caa-" ^ uuid) ~style_class:"ls-comment-add"
    [ box ~key:("cab-" ^ uuid) 
        [ box ~key:("cae-" ^ uuid) 
            [ (* rows=1 dropped — no rows prop on the textarea kind *)
              textarea ~key:("cat-" ^ uuid)
                ~placeholder:(U.t "block.comments/placeholder")
                []
            ]
        ; box ~key:("cax-" ^ uuid) 
            [ (* data-area-uuid dropped — direct on_press covers the
                 action; the delegated editor_keys lookup now no-ops *)
              Ui_components.icon_button ~key:("cas-" ^ uuid)
                ~style_class:"ls-comment-submit"
                ~variant:`ghost ~size:`icon
                ~label:(U.t "ui/submit")
                ~icon:(`app "send")
                ~on_press:(fun _ -> Comments_ops.submit uuid)
                []
            ]
        ]
    ]

(* cljs comments-area-view (expanded branch) *)
let area_view uuid (b : Model.block) : t =
  box ~key:("cav-" ^ uuid) ~style_class:"ls-comments-area"
    [ box ~key:("cah-" ^ uuid) 
        [ title_cell uuid
        ; text ~key:("cac-" ^ uuid)
            ~value:(string_of_int (List.length b.Model.block_children))
            []
        ]
    ; (match b.Model.block_children with
       | [] -> box ~key:("cal-" ^ uuid) []
       | children ->
           box ~key:("cal-" ^ uuid) ~style_class:"ls-comments-list"
             (List.map
                (fun c ->
                  comment_row
                    (Option.value c.Model.block_uuid ~default:"")
                    c)
                children))
    ; add_box uuid
    ]
