type item = {
  it_title : string;
  it_key : string option;
  it_tip : string;
  it_icon : string;
  it_detail : string;
  it_new : bool;
  it_checked : bool;
  it_has_header : bool;
  it_strong : bool;
  on_choose : unit -> unit;
}
type presentation = Standard | Node_picker | Property_name
val item :
  ?key:string ->
  ?tip:string ->
  ?icon:string ->
  ?detail:string ->
  ?strong:bool ->
  ?checked:bool -> ?has_header:bool -> string -> (unit -> unit) -> item
val result_limit : int
val visible_items_with_selection :
  ?multiple_choices:bool ->
  ?selected_keys:string list ->
  ?stable_selection:bool ->
  items:item list ->
  filter:string ->
  searched:item list option ->
  new_option:(string -> unit) option ->
  new_case_sensitive:bool -> unit -> item list
val visible_items :
  items:item list ->
  filter:string ->
  searched:item list option ->
  new_option:(string -> unit) option -> new_case_sensitive:bool -> item list
type sel_state = {
  q : string;
  searched : item list option;
  active : int;
  scroll_token : int;
  searching : bool;
  search_failed : bool;
}
val view :
  placeholder:string ->
  ?compact:bool ->
  ?presentation:presentation ->
  ?clear_input_on_choice:bool ->
  ?multiple_choices:bool ->
  ?stable_selection:bool ->
  ?on_list_escape:(unit -> unit) ->
  ?results_max_height:int ->
  ?input_id:string ->
  ?on_search_results:(item list -> unit) ->
  ?result_label:(int -> string) ->
  ?show_empty_result:bool ->
  ?new_case_sensitive:bool ->
  ?search_delay_ms:int ->
  ?new_option:(string -> unit) ->
  ?validate_new:(string -> string option) ->
  ?empty_result_text:string ->
  ?selected_keys:string list Signal.signal ->
  ?mixed_keys:string list Signal.signal ->
  ?extra_items:item list Signal.signal ->
  ?items_st:item list Signal.signal ->
  ?loading:bool Signal.signal ->
  ?failed:bool Signal.signal ->
  ?on_retry:(unit -> unit) ->
  ?on_enter_text:(string -> unit) option ->
  ?on_load_more:(string -> item list Js.Promise.t) ->
  ?on_search:(string -> item list Js.Promise.t) option ->
  item list -> Lui_elements.t
