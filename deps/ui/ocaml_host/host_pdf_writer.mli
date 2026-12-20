type context
external create : string -> float -> float -> context
  = "logseq_pdf_export_create"
external begin_page : context -> unit = "logseq_pdf_export_begin_page"
external end_page : context -> unit = "logseq_pdf_export_end_page"
external close : context -> unit = "logseq_pdf_export_close"
external push_clip : context -> float array -> unit
  = "logseq_pdf_export_push_clip"
external pop_clip : context -> unit = "logseq_pdf_export_pop_clip"
external draw_image : context -> float array -> bytes -> int -> int -> unit
  = "logseq_pdf_export_draw_image"
external draw_text :
  context -> float array -> Host_platform.Text.font -> string -> unit
  = "logseq_pdf_export_draw_text"
external merge_files : string array -> string -> bool
  = "logseq_pdf_export_merge_files"
val fill_box :
  context ->
  x:float ->
  y:float ->
  w:float ->
  h:float ->
  radius:float ->
  fill:Lui_scene.color ->
  stroke:Lui_scene.color -> stroke_width:float -> unit
val text_geometry :
  x:float ->
  baseline:float -> font_scale:float -> Lui_scene.color -> float array
