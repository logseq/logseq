module D = Logseq_el
type hl_img = { src : string; width : int option; asset_uuid : string; }
val prefix_el : Model.block -> Lui_elements.t
val area_display : Model.block -> Lui_ui.ui_context -> Lui_elements.t
