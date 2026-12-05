(* Scene/compositor paint for portable themes in the SDL native host.

   The compositing stack, bottom to top: the window clear color, the
   theme scene produced here (wallpaper, then veil), then the
   application tree — whose canvas and surfaces carry whatever alpha the
   theme gives them, so the wallpaper shows through exactly where the
   theme intends. The ops produced here are prepended to the finished
   display list once per frame, after the retained paint pass rebuilds
   it and before the renderer evaluates it, so every renderer (Metal,
   GL, CPU, Cocoa tiles) composites the scene identically.

   Paint kinds the scene graph cannot express — radial gradients and
   image wallpapers — produce no ops rather than an approximated paint:
   a flat stand-in would silently misrepresent the theme. *)

let color_of_hex s = Lui_window.Theme.color_of_hex s

let fill rect color ?(paint = Lui_scene.Solid) ?(color2 = color) ?(gradient = (0., 0., 0., 0.)) () =
  Lui_scene.Fill
    { frect = rect
    ; fradii = (0., 0., 0., 0.)
    ; fcontinuous = false
    ; fcolor = color
    ; fpaint = paint
    ; fcolor2 = color2
    ; fgradient = gradient
    ; fborder = (0., 0., 0., 0.)
    ; fborder_color = Lui_scene.color 0 0 0 0
    ; fdashed = false
    ; fwide = 0
    ; fopacity = 1.
    }

(* Multi-stop linear gradients compile to exact piecewise bands: color
   interpolation is linear along the axis, so each stop interval is one
   two-stop gradient fill and the edges outside the first/last stops are
   solid. The document model carries no direction token; the axis is
   vertical top-to-bottom, matching the reference themes' wallpaper
   gradients. *)
let linear_ops width height stops =
  let ordered = List.sort compare (Array.to_list stops) in
  let y offset = offset *. height in
  let band_ops offset0 color0 offset1 color1 =
    match color_of_hex color0, color_of_hex color1 with
    | Some c0, Some c1 ->
        let y0 = y offset0 and y1 = y offset1 in
        if y1 -. y0 < 0.5 then []
        else
          [ fill (Lui_scene.rect 0. y0 width (y1 -. y0)) c0 ~paint:Lui_scene.Linear
              ~color2:c1 ~gradient:(0., y0, 0., y1) () ]
    | _ -> []
  in
  let solid_op offset0 offset1 hex =
    match color_of_hex hex with
    | Some color ->
        let y0 = y offset0 and y1 = y offset1 in
        if y1 -. y0 < 0.5 then []
        else [ fill (Lui_scene.rect 0. y0 width (y1 -. y0)) color () ]
    | None -> []
  in
  match ordered with
  | (first_offset, first_color) :: _ ->
      let leading = if first_offset > 0.001 then solid_op 0. first_offset first_color else [] in
      let rec bands rest acc =
        match rest with
        | (o0, c0) :: (o1, c1) :: tail -> bands ((o1, c1) :: tail) (band_ops o0 c0 o1 c1 @ acc)
        | _ -> acc
      in
      let middle = bands ordered [] in
      let last_offset, last_color = List.nth ordered (List.length ordered - 1) in
      let trailing = if last_offset < 0.999 then solid_op last_offset 1. last_color else [] in
      leading @ List.rev middle @ trailing
  | [] -> []

(* Ops for one scene, in paint order: wallpaper first, veil above it. *)
let scene_ops ~width ~height (scene : Ui_theme.scene) =
  let wallpaper_ops =
    match scene.wallpaper with
    | Ui_theme.Wallpaper_none -> []
    | Wallpaper_solid hex -> (
        match color_of_hex hex with
        | Some color -> [ fill (Lui_scene.rect 0. 0. width height) color () ]
        | None -> [])
    | Wallpaper_linear stops -> linear_ops width height stops
    | Wallpaper_radial _ | Wallpaper_image _ ->
        (* No radial or image primitive exists in the scene paint model;
           degrading to a flat color would misrepresent the theme, so the
           wallpaper stays unpainted and the canvas shows the clear. *)
        []
  in
  let veil_ops =
    match scene.veil with
    | Some hex -> (
        match color_of_hex hex with
        | Some color when color.Lui_scene.a > 0 ->
            [ fill (Lui_scene.rect 0. 0. width height) color () ]
        | _ -> [])
    | None -> []
  in
  wallpaper_ops @ veil_ops
