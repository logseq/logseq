module D = Web_dom
module U = Pdf_utils
module S = Pdf_state
module A = Pdf_assets
val ns : string
type outline = {
  o_title : string;
  o_dest : Js.Json.t;
  mutable o_expanded : bool;
  o_children : outline list;
}
type finder = {
  wrap : D.el;
  box : D.el;
  input : D.el;
  result_inner : D.el;
  mutable f_val : string;
  mutable f_case : bool;
  mutable f_entered0 : bool;
  mutable f_entered : bool;
  mutable f_status : int option;
  mutable f_cur : int;
  mutable f_total : int;
  mutable f_query : string;
  mutable f_go : D.el option;
  mutable f_case_btn : D.el;
}
type t = {
  viewer : S.viewer;
  bus : Js.Json.t;
  header : D.el;
  mutable page_input : D.el option;
  mutable total_small : D.el option;
  mutable page_cur : int;
  mutable page_total : int;
  mutable outline_wrap : D.el;
  mutable panels_el : D.el;
  mutable tab_contents : D.el;
  mutable tab_hls : D.el;
  mutable active_tab : string;
  mutable outlines : outline list;
  mutable outlines_loaded : bool;
  mutable hl_active : string option;
  mutable outline_visible : bool;
  mutable finder : finder option;
  mutable finder_visible : bool;
  mutable settings_el : D.el option;
  mutable theme : string;
  mutable doc_listeners : (string * (D.ev -> unit)) list;
  mutable key_listeners : (D.el * (D.ev -> unit)) list;
}
val cur : t option ref
val find_status_str : int -> string option
val toggle_finder : t -> unit
val mount : viewer:S.viewer -> parent:D.el -> bus:Js.Json.t -> unit
val uninstall : unit -> unit
