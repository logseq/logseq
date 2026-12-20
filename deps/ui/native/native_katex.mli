type runtime
type text_item = {
  x : float;
  y : float;
  text : string;
  advance : float;
  right_overhang : float;
  ascent : float;
  descent : float;
  source_offset : int option;
  font : string;
  size : float;
  italic : bool;
  bold : bool;
}
type svg_item = {
  sx : float;
  sy : float;
  sw : float;
  sh : float;
  view_box : float array;
  preserve : string;
  paths : string list;
}
type rule_item = { rx : float; ry : float; rw : float; rh : float; }
type item = Text of text_item | Rule of rule_item | Svg of svg_item
type layout = {
  width : float;
  height : float;
  depth : float;
  items : item list;
}
val layout : tex:string -> display:bool -> (layout, string) result
val default_font_size : float
val raster_unit : ?font_size:float -> unit -> float
val raster_pad : float
val raster_extent : ?font_size:float -> float -> float
val logical_size : ?font_size:float -> layout -> int * int * int
val source_offset_at :
  ?font_size:float -> layout -> x:float -> y:float -> int option
val is_resource_url : string -> bool
type resource = {
  tex : string;
  display : bool;
  ink : string option;
  font_size : float option;
}
val resource_url :
  ?ink:string ->
  ?font_size:float ->
  tex:string -> display:bool -> dark:bool -> unit -> string
val resource_of_url : string -> resource option
