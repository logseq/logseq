(* Native twin of src/render/pdf_annotation.ml — the cljs
   block.cljs annotation prefix (.prefix-link > .hl-page) +
   extensions/pdf/assets.cljs area-display. The area image resolves to
   the on-disk assets/<uuid>.png and copies through the host's binary
   image clipboard. *)

open Promise_ext
module W = Wire

(* per-block resolved hl-image record: src drives the async render *)
type hl_img = { src : string; width : int option; asset_uuid : string }

let hl_img_sigs : (string, hl_img option Signal.state) Hashtbl.t =
  Hashtbl.create 8

let colored_revision_sig : int Signal.state option ref = ref None

let colored_revision context =
  match !colored_revision_sig with
  | Some st -> st
  | None ->
      let st = Signal.state context.Lui_ui.ui_scheduler 0 in
      colored_revision_sig := Some st;
      st

let bump_colored_revision () =
  match !colored_revision_sig with
  | Some st -> Signal.update st succ
  | None -> ()

let hl_img_sig (b : Model.block) context =
  let uuid = Option.value b.Model.block_uuid ~default:"" in
  let cache_key = Runtime.repo () ^ "\000" ^ uuid in
  match Hashtbl.find_opt hl_img_sigs cache_key with
  | Some st -> st
  | None ->
      let st = Signal.state context.Lui_ui.ui_scheduler None in
      Hashtbl.replace hl_img_sigs cache_key st;
      (match b.Model.block_hl_image with
       | None -> ()
       | Some db_id ->
           ignore
             ((let* w = Properties_data.entity (W.Int db_id) in
               let w = Properties_data.untag w in
               let width =
                 match W.get w "logseq.property.asset/resize-metadata" with
                 | Some m -> W.map_get_int m "width"
                 | None -> None
               in
               match W.map_get_uuid w "block/uuid" with
               | Some u ->
                   let src =
                     Platform.resource_url
                       (Filename.concat
                          (Asset_store.asset_dir (Runtime.repo ()))
                          (u ^ ".png"))
                   in
                   Runtime.signal_set st
                     (Some { src; width; asset_uuid = u });
                   Js.Promise.resolve ()
               | None -> Js.Promise.resolve ())
              |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())));
      st

let copy_image_to_clipboard asset_uuid =
  try
    let path =
      Filename.concat
        (Asset_store.asset_dir (Runtime.repo ()))
        (asset_uuid ^ ".png")
    in
    let png =
      let ic = open_in_bin path in
      Fun.protect
        ~finally:(fun () -> close_in_noerr ic)
        (fun () ->
          let length = in_channel_length ic in
          Bytes.of_string (really_input_string ic length))
    in
    let task = Platform.clipboard_write_image_png png in
    ignore
      (Ui_task.catch
         (Ui_task.bind task (fun () ->
            Toast.success (I18n.t "notification/copied");
            Ui_task.resolve ()))
         (fun _ -> Ui_task.resolve ()))
  with _ -> ()

(* Reserve the captured aspect ratio before the asset lookup and decode. *)
let preview_size (b : Model.block) width =
  match b.block_hl with
  | Some { hl_bounding = r; _ } when r.hl_x2 > r.hl_x1 && r.hl_y2 > r.hl_y1 ->
      let w = r.hl_x2 -. r.hl_x1 and h = r.hl_y2 -. r.hl_y1 in
      let scale = match width with
        | Some px -> float px /. w
        | None -> min 1. (min (320. /. w) (200. /. h)) in
      let pixels n = Some (max 1 (int_of_float (Float.round (n *. scale)))) in
      pixels w, pixels h
  | _ -> width, None

let open_annotation b (detail : Lui_protocol.pointer_detail) =
  if detail.button = 0 then
    let new_window = detail.modifiers land 1 <> 0
      || (Ui_services.env_is_mac () && detail.modifiers land 4 <> 0) in
    Pdf_assets.open_annotation ~new_window b

let area_display (b : Model.block) context : Lui_elements.t =
  let open Lui_elements in
  let st = hl_img_sig b context in
  reactive ~equal:( = ) (fun (r : hl_img option) ->
      match r with
      | None ->
          let width, height = preview_size b None in
          box ~key:"hla-none" ?width ?height ~corner_radius:6 ~background:"hsl(var(--muted))" []
      | Some r ->
          let width, height = preview_size b r.width in
          let clicked = ref None in
          let hovered = Signal.state context.Lui_ui.ui_scheduler false in
          let control icon label on_press =
            icon_button ~key:icon ~label:(I18n.t label)
              ~variant:`ghost ~size:`icon ~width:24 ~height:24 ~padding:2
              ~data_attrs:[ ("tabindex", "-1") ] ~icon:(`app icon)
              ~on_press:(fun () -> on_press ()) []
          in
          overlay ~key:"hl-a" ~style_class:"hl-area"
            ~on_pointer_enter:(fun () -> Runtime.signal_set hovered true)
            ~on_pointer_leave:(fun () -> Runtime.signal_set hovered false)
            [ box ~key:"hl-asset" ~style_class:"asset-container"
                ~on_pointer_down:(open_annotation b)
                [ (Lui_elements.custom (fun context parent ->
                    let node =
                      Lui_elements.mount context ?parent (image ~key:"hl-img" ~url:r.src ?width ?height
                        ~border_color:"var(--ls-border-color)" ~border_width:1 ~corner_radius:6
                        ~label:b.block_title
                        ~accessibility_identifier:
                          ("hl-area-img-" ^ Option.value b.Model.block_uuid ~default:"")
                        []) in
                    clicked := Some node;
                    node)) ]
            ; align `top_trailing
                (row ~key:"hl-actions" ~gap:4 ~margin:4 ~corner_radius:6
                   ~background:"var(--ls-primary-background-color)"
                   ~opacity:(reactive (fun hovered -> if hovered then 1. else 0.)
                               (Signal.value hovered))
                   [ control "file-symlink" "asset/ref-block" (fun () ->
                       Pdf_assets.goto_asset_block r.asset_uuid)
                   ; control "copy" "asset/copy" (fun () ->
                       copy_image_to_clipboard r.asset_uuid)
                   ; control "maximize" "asset/maximize" (fun () ->
                       Asset_dom.open_image_lightbox ~numbering:`Document_order
                         ~selector:".hl-area img" ~clicked:!clicked ~source:r.src
                         ~alt:b.block_title)
                   ])
            ]) (Signal.value st)

let prefix_el (b : Model.block) : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let revision = colored_revision context in
  let open Lui_elements in
  let page =
    "P" ^ (match b.Model.block_hl_page with Some p -> string_of_int p | None -> "?")
  in
  let link =
    Ui_components.with_props [Ui_components.Prop.cursor `pointer] @@
    text ~key:"pf-page" ~as_:`Strong ~style_class:"prefix-link" ~margin_right:4
      ~foreground:"var(--ls-link-ref-text-color)"
      ~value:(reactive (fun _ ->
        let marker =
          match Pdf_state.hl_colored (), b.Model.block_hl_color with
          | true, Some "green" -> "🟢"
          | true, Some "purple" -> "🟣"
          | true, Some "blue" -> "🔵"
          | true, Some "yellow" -> "🟡"
          | true, Some "red" -> "🔴"
          | _ -> "📌"
        in
        marker ^ " " ^ page) (Signal.value revision))
      ~on_pointer_down:(open_annotation b) []
  in
  Lui_elements.mount context ?parent link)
