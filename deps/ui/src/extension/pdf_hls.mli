module D = Web_dom
module U = Pdf_utils
module S = Pdf_state
module A = Pdf_assets
type ctx = {
  mk_hl : unit -> Model.hl option;
  sel : Js.Json.t option;
  point : float * float;
  reset_fn : (unit -> unit) option;
}
type t = {
  viewer : S.viewer;
  el : D.el;
  holder : D.el;
  mutable ctx : ctx option;
  mutable ctx_el : D.el option;
  mutable ctx_doc_click : (D.ev -> unit) option;
  mutable a_start_el : D.el option;
  mutable a_page_el : D.el option;
  mutable a_page_rect : D.rect option;
  mutable a_cnt_rect : D.rect option;
  mutable a_start_xy : (float * float) option;
  mutable a_start : (float * float) option;
  mutable a_end : (float * float) option;
  a_sel_el : D.el;
  mutable a_shadow : D.el option;
  mutable a_listening : bool;
  mutable win_resize : (D.ev -> unit) option;
}
val render_page : viewer:S.viewer -> page:int -> unit
val install : viewer:S.viewer -> el:D.el -> holder:D.el -> unit
val uninstall : unit -> unit
