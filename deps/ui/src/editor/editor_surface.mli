module S = Editor_state
val mount :
  ?cls:string ->
  ?owner:S.draft_owner ->
  ?left_gutter:int ->
  ?typography:Ui_components.Prop.t list ->
  String.t -> string -> Lui_elements.t
