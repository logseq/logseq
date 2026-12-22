type compile_error =
    Missing_reference of string
  | Invalid_compiled_value of string
type compiled = {
  forced_mode : Ui_theme.mode option;
  light_snapshot : Ui_theme.snapshot;
  dark_snapshot : Ui_theme.snapshot;
  fonts : Theme_document.font_asset list;
}
val error_name : compile_error -> string
type rgba = { r : int; g : int; b : int; a : float; }
val hsl_to_rgb : float -> float -> float -> int * int * int
val compile : Theme_document.t -> (compiled, 'a) result
