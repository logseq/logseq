(* ---------------------------------------------------------------------------
   Shared edit surface mount — the one place that assembles the
   logseq-editor node for a block-title editing session.

   Block rows (tree.ml), the comments-area title (comments.ml) and any
   future title edit all mount the same pieces:

     .editor-wrapper#editor-edit-block-<uuid>
       Edit_view.view            (lines + overlay + extension sink)
       (file uploads go through Asset_dom.pick_files — dom-op
          open-file-picker, no hidden input)

   The mounted Edit_model signal is derived from Editor_state.editing —
   the model only paints when the open editing session's uuid/scope match
   this mount, otherwise an empty model renders a harmless empty line.
   --------------------------------------------------------------------------- *)

open Lui_elements

module S = Editor_state

let editor_image uuid =
  Lui_elements.scoped (fun ctx ->
    let meta = Render_inline.uuid_meta_state ctx uuid
        ~fallback:(Render_inline.plain_ref_meta "" false false) () in
    reactive (fun (value : Render_inline.ref_meta) ->
      match value.asset with
      | Some b when Option.exists Asset_dom.is_image b.block_asset_type ->
          Render_inline.render_asset Standalone_reference uuid b
      | _ -> Logseq_el.nothing) (Signal.value meta))

let mount ?(cls = "") ?owner ?left_gutter ?typography uuid scope : t =
 Lui_elements.scoped (fun ctx ->
  let accepts (e : S.editing) =
    e.S.uuid = uuid && e.S.scope = scope
    && (match owner, e.S.owner with
        | None, _ -> true
        | Some expected, S.Explicit_draft live -> expected == live
        | _ -> false)
  in
  let epoch = ref None in
  (* per-mount measurement state — the conduit writes caret/selection
     rects back through apply_input after each event; registered so
     caret moves outside apply_input (click hit-test, set_caret) can
     re-measure the overlay too *)
  let frame = Signal.state ctx.Lui_ui.ui_scheduler Edit_input.empty_frame in
  S.active_frame := Some frame;
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
      match !S.active_frame with
      | Some current when current == frame -> S.active_frame := None
      | _ -> ());
  (* the conduit input mounts asynchronously (extension node) and its
     runs prop lands a patch or two later — a frame created after
     apply_focus's refresh already ran would otherwise stay empty until
     the next input event. Measure into THIS frame once the sink can
     answer; retries cover the runs-prop lag and are dropped with the
     view's scope *)
  if (match S.editing () with
      | Some e when accepts e -> Editor_actions.needs_measured_overlay e.S.model
      | _ -> not (Ui_services.env_paints_caret ())) then
    List.iter
      (fun ms ->
        ignore
          (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope ms (fun () ->
               match S.editing () with
               | Some e when accepts e ->
                   ignore (Editor_actions.refresh_overlay ~frame uuid)
               | _ -> ())))
      [ 0; 40; 120; 300 ];
  let model_sig =
    Edit_view.own ctx (Signal.map
      (fun e ->
        match e with
        | Some e when accepts e -> epoch := Some e.S.epoch; e.S.model
        | _ -> Edit_model.create ~units:S.edit_units "")
      (S.editing_sig ()))
  in
  (* keep the model selection mirrored into the host's native selection
     while this surface is the live editor — the browser computes its
     context-menu text items (Copy/Look Up) from the DOM selection at
     hit-test time, so mirroring inside the contextmenu handler lands
     too late. A collapsed range stands in for "no selection" *)
  ignore
    (Signal.own ctx.Lui_ui.ui_scope
      (Signal.subscribe ~emit_initial:true (S.editing_sig ())
       (fun (e : S.editing option) ->
          match e with
          | Some e when accepts e
                        && not (Editor_actions.initial_click_pending uuid) -> (
              match Edit_model.selection_range e.S.model with
              | Some (lo, hi) -> Editor_sink.select_range uuid lo hi
              | None ->
                  Editor_sink.select_range uuid e.S.model.caret
                    e.S.model.caret)
          | _ -> ())));
  let editor =
    Edit_view.view_with_scope ?typography ~scope:(Some scope) ~model:model_sig
        ~frame:(Signal.value (frame)) ~block_id:uuid ~cls
        ~on_input:(fun input ->
          match owner, !epoch, S.editing () with
          | None, _, _ -> !(S.surface_input) frame uuid input
          | Some owner, Some mounted, Some live
            when not (Signal.scope_is_disposed ctx.Lui_ui.ui_scope)
              && accepts live && mounted == live.S.epoch && owner#current ->
              !(S.surface_input) frame uuid input
          | _ -> ()) ()
  in
  let editor_with_gutter =
    match left_gutter with
    | None -> editor
    | Some inset ->
        (* Give the editor the surrounding gutter without moving its text. *)
        Ui_components.with_props
          [ Ui_components.Prop.margin_left (-inset)
          ; Ui_components.Prop.padding_left inset ] editor
  in
  let wrapper = Ui_parts.editor_wrapper ~key:("ew-" ^ uuid)
      ~id:("editor-edit-block-" ^ uuid) [editor_with_gutter] in
  if not (Ui_services.env_native_block_controls ()) then wrapper
  else
    (* Keep previews outside the text runs so pointer and caret offsets
       continue to describe the reference token and the text below it. *)
    let runs = Edit_view.own ctx (Signal.map (fun m -> m.Edit_model.runs) model_sig) in
    let runs = Edit_view.own ctx (Signal.cutoff ( == ) runs) in
    let ids = Edit_view.own ctx (Signal.map (List.filter_map (fun run ->
      if Edit_model.is_block_ref run && run.display <> uuid then Some run.display else None)) runs) in
    column ~grow:1. ~min_width:0 ~cross:`stretch
      [ reactive ~equal:( = ) (fun ids -> Logseq_el.fragment (List.map editor_image ids)) ids
      ; wrapper ])
