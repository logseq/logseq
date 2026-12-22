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
      Editor_actions.exit_edit ~select:false;
      let uuids =
        match S.editing_uuid () with
        | Some u -> [ u ]
        | None -> (
            match Editor_actions.selected_uuids () with
            | [] when (S.selection_state ()).selected_footer <> None -> []
            | [] -> (
                (* cmdk opens after the editor already blur-committed;
                   cljs still sees the edit block as the context *)
                match !(Editor_actions.last_edit_uuid) with
                | Some u -> [ u ]
                | None -> [])
            | sel -> sel)
      in
      match uuids with [] -> () | _ -> ensure_for uuids)

(* ---- view ---- *)

(* the editing session scope follows the tree the click happened in
   (scope_of_uuid) — "main" or "sidebar" — and the surface mount must
   follow it: a hardcoded scope is rejected by Editor_surface's accepts
   and the editor paints blank *)
let editing_scope_sig uuid =
  Signal.map
    (fun e ->
      match e with
      | Some e when e.S.uuid = uuid -> Some e.S.scope
      | _ -> None)
    (S.editing_sig ())

(* cljs comments-area-title-view: the label swaps for the block editor
   while the area's title is being edited *)
let title_cell uuid (b : Model.block) : t =
 Lui_elements.scoped (fun ctx ->
  (reactive
    (fun editing_scope ->
      match editing_scope with
      | Some scope ->
        box ~key:("cte-" ^ scope ^ "-" ^ uuid) ~style_class:"ls-comments-title-editor"
          [ Editor_surface.mount uuid scope ]
      | None ->
        (* data-area-uuid dropped — the direct on_press below covers the
           action; the delegated editor_keys lookup now no-ops *)
        Ui_components.button ~variant:`ghost ~key:("clab-" ^ uuid)
          ~style_class:"ls-comments-label"
          ~label:(U.t "editor/click-to-edit")
          ~text:(S.title_for uuid b.Model.block_title)
          ~on_press:(fun _ ->
            (* cljs edit-comments-area-title! → edit-block! on the area
               block; the standard editor machinery mounts the surface *)
            Editor_actions.enter_edit uuid 0)
          [])
    (Logseq_el.own ctx (editing_scope_sig uuid))))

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
        [ title_cell uuid b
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
