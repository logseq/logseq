module D = Logseq_el
module U = I18n
val sub : Js.String.t -> int -> int -> Js.String.t
val title_span :
  ?key:string ->
  ?attrs:(string * string) list ->
  style_class:string -> Lui_elements.t list -> Lui_elements.t
val reference_hover : Ui_components.Prop.t list
val page_ref_gesture_press :
  (ctrl:bool -> shift:bool -> meta:bool -> string -> unit) ref
type ref_label = Ref_label_plain of string | Ref_label_rich of Lui_elements.t
val page_link :
  tag:bool ->
  ?label:ref_label ->
  ?uuid_sig:string Signal.signal -> ?node_icon:Node_icon.t -> ?preview:bool -> string -> Lui_elements.t
type ref_meta = {
  title : string;
  is_page : bool;
  is_math : bool;
  node_icon : Node_icon.t option;
  asset : Model.block option;
  hl_page : int option;
}
val ref_meta_properties : Wire.t list
val plain_ref_meta : string -> bool -> bool -> ref_meta
val is_inline_media : string -> bool
type asset_reference = Preview | Inline_reference | Standalone_reference | Editor_reference
val nested_asset_context : asset_reference -> asset_reference
val image_reference : asset_reference -> title:string -> Lui_elements.t -> Lui_elements.t
val inline_asset_renderer :
  (asset_reference -> string -> Model.block -> Lui_elements.t) option ref
val render_asset : asset_reference -> string -> Model.block -> Lui_elements.t
type pull_cache = {
  c_name_uuid : (string, string) Hashtbl.t;
  c_uuid_meta : (string, ref_meta) Hashtbl.t;
  image_sizes : (string, int * int) Hashtbl.t;
}
val pull_caches : (string, pull_cache) Hashtbl.t
val name_generation : int ref
val repo_cache : string -> pull_cache
module Uuid_gens :
  sig
    type key = String.t
    type 'a t = 'a Map.Make(String).t
    val empty : 'a t
    val add : key -> 'a -> 'a t -> 'a t
    val add_to_list : key -> 'a -> 'a list t -> 'a list t
    val update : key -> ('a option -> 'a option) -> 'a t -> 'a t
    val singleton : key -> 'a -> 'a t
    val remove : key -> 'a t -> 'a t
    val merge :
      (key -> 'a option -> 'b option -> 'c option) -> 'a t -> 'b t -> 'c t
    val union : (key -> 'a -> 'a -> 'a option) -> 'a t -> 'a t -> 'a t
    val cardinal : 'a t -> int
    val bindings : 'a t -> (key * 'a) list
    val min_binding : 'a t -> key * 'a
    val min_binding_opt : 'a t -> (key * 'a) option
    val max_binding : 'a t -> key * 'a
    val max_binding_opt : 'a t -> (key * 'a) option
    val choose : 'a t -> key * 'a
    val choose_opt : 'a t -> (key * 'a) option
    val find : key -> 'a t -> 'a
    val find_opt : key -> 'a t -> 'a option
    val find_first : (key -> bool) -> 'a t -> key * 'a
    val find_first_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val find_last : (key -> bool) -> 'a t -> key * 'a
    val find_last_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val iter : (key -> 'a -> unit) -> 'a t -> unit
    val fold : (key -> 'a -> 'acc -> 'acc) -> 'a t -> 'acc -> 'acc
    val map : ('a -> 'b) -> 'a t -> 'b t
    val mapi : (key -> 'a -> 'b) -> 'a t -> 'b t
    val filter : (key -> 'a -> bool) -> 'a t -> 'a t
    val filter_map : (key -> 'a -> 'b option) -> 'a t -> 'b t
    val partition : (key -> 'a -> bool) -> 'a t -> 'a t * 'a t
    val split : key -> 'a t -> 'a t * 'a option * 'a t
    val is_empty : 'a t -> bool
    val is_singleton : 'a t -> bool
    val mem : key -> 'a t -> bool
    val equal : ('a -> 'a -> bool) -> 'a t -> 'a t -> bool
    val compare : ('a -> 'a -> int) -> 'a t -> 'a t -> int
    val for_all : (key -> 'a -> bool) -> 'a t -> bool
    val exists : (key -> 'a -> bool) -> 'a t -> bool
    val to_list : 'a t -> (key * 'a) list
    val of_list : (key * 'a) list -> 'a t
    val to_seq : 'a t -> (key * 'a) Seq.t
    val to_rev_seq : 'a t -> (key * 'a) Seq.t
    val to_seq_from : key -> 'a t -> (key * 'a) Seq.t
    val add_seq : (key * 'a) Seq.t -> 'a t -> 'a t
    val of_seq : (key * 'a) Seq.t -> 'a t
  end
val invalidation : unit -> int * int Uuid_gens.t
val title_uuid_gen_bumped : string -> int Uuid_gens.t -> int Uuid_gens.t -> bool
val invalidate_pull_caches : unit -> unit
val invalidate_pull_uuids : string list -> unit
val prime_ref_metas : (string * string) list -> unit
val prime_pull_meta : name:string -> uuid:string -> entity:Wire.t -> unit
val prime_pull_caches : generation:int -> string -> Wire.t -> unit
val ref_meta_for_edit :
  string -> string -> (string * bool * bool) option Js.Promise.t
val queue_workspace_title : string -> string -> (bool -> unit) -> unit
val uuid_meta_state :
  Lui_ui.ui_context ->
  string ->
  fallback:ref_meta ->
  ?miss:ref_meta option ->
  ?owner:string -> unit -> ref_meta Signal.state
val name_uuid_state : Lui_ui.ui_context -> ?owner:string -> string -> string Signal.state
val external_link :
  ?label:string -> string -> Lui_elements.t list -> Lui_elements.t
val pdf_link_press : (src:string -> unit) ref
val pdf_link_new_window_press : (src:string -> unit) option ref
val zotero_pdf_press : (path:string -> unit) ref
val read_source_start_attr : string
val read_source_atomic_end_attr : string
val formatted_line_attr : string
val read_source_row_end_attr : string
val read_source_deltas_attr : string
val katex_el :
  ?display_row:bool ->
  ?source_formula:bool ->
  block:bool -> display:bool -> string -> Lui_elements.t
val parse_timestamp : string -> int option
val date_label : ?title:string -> int -> int -> int -> string
val cloze_reveal_all : bool ref
type video_provider =
    Vp_youtube
  | Vp_nocookie
  | Vp_bilibili of string option
  | Vp_vimeo
  | Vp_loom
type provider_hint = [ `bilibili | `loom | `vimeo | `youtube ]
type video_embed =
    Ve_youtube of { id : string; start : string option;
      privacy_enhanced : bool;
    }
  | Ve_iframe of string
val is_video_url : string -> bool
type video_macro = {
  start : int;
  stop : int;
  body : string;
  name : string;
  arguments : string list;
}
val video_macros : Js.String.t -> video_macro list
val update_video_macro_width_in_content :
  Js.String.t ->
  name:string ->
  arguments:string list -> occurrence:int -> int option -> Js.String.t
val video_width_save :
  (uuid:string ->
   name:string ->
   arguments:string list -> occurrence:int -> width:int option -> unit)
  ref
type run_spec =
    Rs_plain
  | Rs_atomic of string * string
  | Rs_page_alias of string * int * int
  | Rs_wrapped of int * int * bool * string * bool
type span_tok = { tok_start : int; tok_stop : int; tok_spec : run_spec; }
val footnote_anchor : back:bool -> string -> Lui_elements.t
type phrasing =
    Inline of Lui_elements.t
  | Plain of int * string
  | Code_span of int * string
  | Timestamp of int * string
  | Named_emoji of int * int * string
  | Hiccup of int * string
  | Macro of int * (int option -> Lui_elements.t)
  | Hard_break of int
  | Display_math of int * string * string list
  | Styled of string * int * phrasing list
  | Inline_style of string * int * phrasing list
val display_math_prose_attr : string
val image_backdrop : string
val remember_asset : Model.block -> unit
val image_loaded : int -> url:string -> width:int -> height:int -> unit
val read_image_size : (int -> (int * int) option) ref
val media_preview_dimensions : Js.String.t -> (int * int) option
val parse :
  ?refs:string list ->
  ?self:string ->
  ?table:bool ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?display_math_row:[> `Inline | `Text_width ] ->
  ?hard_breaks:bool ->
  ?source_offsets:bool ->
  ?asset_context:asset_reference ->
  ?highlight:string -> Js.String.t -> Lui_elements.t list
val page_ref :
  ?tag:bool ->
  ?asset_reference:asset_reference ->
  ?label:ref_label ->
  refs:string list ->
  self:string -> ?table:bool -> Js.String.t -> Lui_elements.t
val zotero_file_url : string -> string
val macro_el :
  refs:string list ->
  self:string ->
  ?table:bool ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?video_occurrence:int ->
  ?macro_offset:int ->
  ?source:int * Js.String.t -> Js.String.t -> Lui_elements.t
val plain_text :
  ?refs:string list ->
  ?self:string -> ?allow_newlines:bool -> Js.String.t -> Js.String.t option
val heading_lines :
  asset_context:asset_reference -> self:string ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?highlight:string ->
  Js.String.t -> Lui_elements.t list * Lui_elements.t list option
val match_tokens : Js.String.t -> span_tok list
val cloze_answer_cue : string -> string * string option
val zotero_has_parent_segment : string -> bool
val zotero_edn_string : string -> string
val video_embed_shell : macro_name:string -> macro_id:string -> uuid:string -> arguments:string list -> occurrence:int -> ?width:int -> Lui_elements.t -> Lui_elements.t
val invalidated_gens : int Uuid_gens.t ref
val minted_meta : (string, ref_meta) Hashtbl.t
val zotero_setting : Wire.t option -> string -> string option

val first_line : string -> string
val prime_temporal_ref_meta : string -> Wire.t -> unit
val prime_temporal_ref_placeholder : string -> unit
val prime_temporal_name_placeholder : string -> unit
val prime_temporal_owner : string -> unit
val clear_temporal_ref_metas : unit -> unit
