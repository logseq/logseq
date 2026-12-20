module W = Wire
type hl_img = { src : string; width : int option; asset_uuid : string; }
val bump_colored_revision : unit -> unit
val area_display : Model.block -> Lui_ui.ui_context -> Lui_elements.t
val prefix_el : Model.block -> Lui_elements.t
val preview_size : Model.block -> int option -> int option * int option
