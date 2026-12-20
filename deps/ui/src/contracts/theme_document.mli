type appearance = Adaptive | Light_only | Dark_only
type error =
    Not_an_object of string
  | Unknown_keys of string * string list
  | Duplicate_keys of string * string list
  | Missing_field of string
  | Invalid_field of string
  | Invalid_value of string
  | Unknown_token of string
  | Unknown_mode of string
  | Duplicate_asset of string
  | Invalid_asset of string
  | Invalid_reference of string
  | Reference_cycle of string
  | Document_too_large
  | Document_too_deep
  | String_too_long of string
type font_asset = {
  font_id : string;
  font_family : string;
  font_path : string;
  font_weight : int;
  font_style : string;
}
type image_asset = { image_id : string; image_path : string; }
type t = {
  appearance : appearance;
  fonts : font_asset list;
  images : image_asset list;
  shared : Json.t;
  light : Json.t;
  dark : Json.t;
}
val error_name : error -> string
val error_detail : error -> string
type leaf =
    Color_leaf
  | Color_scale
  | Length_leaf
  | Signed_length_leaf
  | Number_leaf
  | Weight_leaf
  | Alpha_leaf
  | Font_leaf
  | Enum_leaf of string list
  | Duration_leaf
  | Paint_leaf
  | Material_leaf
type schema = Leaf of leaf | Group of (string * schema) list
val validate : Json.t -> (t, error) result
val value_at : string -> Json.t -> Json.t option
