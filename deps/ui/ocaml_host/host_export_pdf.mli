type env = {
  store : unit -> Lui_store.t;
  scale : unit -> float;
  images : Host_images.t;
  live_rect : int -> Lui_scene.rect option;
}
type page_size = A4 | Letter
type painted = {
  scene : Lui_scene.t;
  target_rect : Lui_scene.rect;
  content_bottom : float;
  rect_of : int -> Lui_scene.rect option;
  text_events : Text_engine.vector_text_event list;
  store_nodes : Lui_store.t;
  target_node : int;
  scope_rows : int list;
}
type block_row = {
  row_x : float;
  row_top : float;
  row_w : float;
  row_bottom : float;
}
val with_materialized_rows : (unit -> 'a) -> 'a
val render :
  env ->
  target:[< `Block of string
          | `Blocks of string list
          | `Page
          | `Page_uuid of string ] ->
  page_size:page_size -> unit -> (string * string option) option
val apply_generated_patches : (Lui_protocol.patch_batch list -> unit) ref
