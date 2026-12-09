(* CoreGraphics PDF writer used by vector scene export. The primitives
   accept top-left coordinates in PDF points; the C adapter converts them
   to PDF's bottom-left user space. *)

type context

external create : string -> float -> float -> context = "logseq_pdf_export_create"
external begin_page : context -> unit = "logseq_pdf_export_begin_page"
external end_page : context -> unit = "logseq_pdf_export_end_page"
external close : context -> unit = "logseq_pdf_export_close"
external fill_boxes : context -> float array -> unit = "logseq_pdf_export_fill_boxes"
external push_clip : context -> float array -> unit = "logseq_pdf_export_push_clip"
external pop_clip : context -> unit = "logseq_pdf_export_pop_clip"
external draw_image : context -> float array -> bytes -> int -> int -> unit = "logseq_pdf_export_draw_image"
external draw_text : context -> float array -> Host_platform.Text.font -> string -> unit = "logseq_pdf_export_draw_text"
external merge_files : string array -> string -> bool = "logseq_pdf_export_merge_files"

let fill_box context ~x ~y ~w ~h ~radius
    ~(fill : Lui_scene.color) ~(stroke : Lui_scene.color) ~stroke_width =
  fill_boxes context
    [| x; y; w; h; radius
    ; float fill.Lui_scene.r; float fill.g; float fill.b; float fill.a
    ; float stroke.Lui_scene.r; float stroke.g; float stroke.b; float stroke.a
    ; stroke_width |]

let text_geometry ~x ~baseline ~font_scale (color : Lui_scene.color) =
  [| x; baseline; float color.Lui_scene.r; float color.g; float color.b; float color.a; font_scale |]
