(* Shared by the web virtualizer and the native windowed outliner. *)
open Lui_elements

let journal_footer_height (section : Outliner_projection.section) =
  if section.page.page_outline_pending then
    Outliner_projection.journal_min_height -. Outliner_projection.estimated_heading_height
  else 200.

(* Use the exact gap height, including fractional measurements. Plain titles
   are cheap to display. Rich content waits for the interactive row. *)
let journal_preview item height =
  let contents = match item with
    | Outliner_projection.Header section ->
        [text ~font_size:"2.25rem" ~font_weight:700 ~margin_top:20
           ~value:section.page.page_title []]
    | Block row ->
        let margin_left = 20 + 30 * row.depth in
        let title = row.block.block_title in
        let plain = if String.length title <= 160 then Render_inline.plain_text title else None in
        (match plain with
         | Some value ->
             [text ~margin_left ~font_size:"1rem" ~line_height:"24px"
                ~line_clamp:1 ~text_overflow:`ellipsis ~overflow:`hidden ~value []]
         | None ->
             [box ~margin_top:8 ~margin_left ~width:(min 420 (String.length title * 7))
                ~height:12 ~corner_radius:4 ~background:"hsl(var(--secondary))" []])
    | Footer section when section.page.page_outline_pending ->
        List.map (fun width ->
          box ~margin_top:16 ~margin_left:20 ~width ~height:12 ~corner_radius:4
            ~background:"hsl(var(--secondary))" []) [240; 320; 180]
    | Footer _ -> [] in
  let attrs = ["aria-hidden", "true"; "data-outline-preview", ""] in
  if Float.is_integer height then box ~height:(int_of_float height) ~data_attrs:attrs contents
  else Logseq_el.el ~attrs ~ext_props:["height", Lui_protocol.StringValue (string_of_float height)] contents

type motion = Steady | Fling | Settling

let fast_step ~distance ~height ~clipped ~previous =
  distance > height *. 0.08 || (previous && clipped)

let advance motion ~fast ~pending =
  if fast then Fling
  else if motion = Fling || (motion = Settling && pending) then Settling
  else Steady

let mount_limit = function Fling -> 0 | Settling -> 2 | Steady -> 32

(* Only fresh, unpinned rows consume the mounting budget. *)
let defer_row motion budget ~fresh =
  if not fresh then false
  else if motion = Fling || !budget = 0 then true
  else (decr budget; false)
