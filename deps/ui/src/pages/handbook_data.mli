type node = {
  key : string;
  title : string;
  description : string option;
  content : string option;
  aliases : string list;
  body_text : string;
  cover : string option;
  demos : string list;
  color : string option;
  icon : string option;
  children : node list;
}
type t = {
  root : node;
  entries : node list;
  popular_keys : string list;
  parents : (string * string) list;
}
type target = Internal of string | External of string
val normalize_key : string -> string
val parse : string -> t
val get : t -> string -> node option
val require : t -> string -> node
val categories : t -> node list
val popular : t -> node list
val resolve : t -> from:string -> string -> target
val asset_url : string -> string
val search : ?within:string -> t -> string -> node list
val reading_node : t -> string -> node option
val adjacent : t -> string -> [< `Next | `Prev ] -> node option
val sections : Render_html.node list -> (string * string * bool) list
