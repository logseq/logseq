(* Shared code-editor options semantics — the master-compatible
   :editor/extra-codemirror-options parsing and the effective option
   computation. Platform shells consume the record: web serializes it
   into the CM6 adapter spec, native reconfigures codemirror-ml
   compartments. *)

type editor_options =
  { line_wrapping : bool
  ; line_numbers : bool
  ; read_only : bool
  ; auto_close_brackets : bool
  ; match_brackets : bool
  ; style_active_line : bool
  ; tab_size : int
  ; indent_unit : int
  }

let config_entries_of_model model =
  match Wire.get model.Model.graph_config "editor/extra-codemirror-options" with
  | Some (Wire.Map entries) -> entries
  | _ -> []

let config_entries () = config_entries_of_model (Runtime.model ())

let config_value entries key =
  List.fold_left
    (fun found (k, v) ->
       match found with
       | Some _ -> found
       | None -> (
           match k with
           | Wire.Keyword s | Wire.String s | Wire.Symbol s when s = key -> Some v
           | _ -> None))
    None entries

let config_bool entries key =
  match config_value entries key with
  | Some (Wire.Bool b) -> Some b
  | _ -> None

let config_int entries key =
  match config_value entries key with
  | Some (Wire.Int n) -> Some n
  | Some (Wire.Float n) when Float.is_integer n && n > 0. -> Some (int_of_float n)
  | _ -> None

let normalize_lang = function
  | "edn" | "clj" | "cljc" | "cljs" | "clojurescript" -> "clojure"
  | l -> l

let lisp_like lang =
  List.mem (normalize_lang (String.lowercase_ascii lang)) [ "scheme"; "lisp"; "clojure" ]

let configured_line_wrapping_entries entries ~lang =
  let lang = normalize_lang lang in
  lang <> "calc"
  && Option.value (config_bool entries "lineWrapping") ~default:true

let configured_line_wrapping_in_model model ~lang =
  configured_line_wrapping_entries (config_entries_of_model model) ~lang

(* Calc results are row-aligned with logical source lines; wrapping calc
   expressions would make one source line span a different number of visual
   rows than its single output cell. *)
let effective_options ~line_wrap_override ~lang ~surface_read_only
    ~ignore_user_read_only =
  let entries = config_entries () in
  let bool key default = Option.value (config_bool entries key) ~default in
  let int key default = Option.value (config_int entries key) ~default in
  { line_wrapping =
      lang <> "calc"
      && (match line_wrap_override with
          | Some value -> value
          | None -> bool "lineWrapping" true)
  ; line_numbers = bool "lineNumbers" true
  ; read_only =
      surface_read_only
      || ((not ignore_user_read_only) && bool "readOnly" false)
  ; auto_close_brackets = bool "autoCloseBrackets" true
  ; match_brackets = bool "matchBrackets" (lisp_like lang)
  ; style_active_line = bool "styleActiveLine" true
  ; tab_size = max 1 (int "tabSize" 4)
  ; indent_unit = max 1 (int "indentUnit" 2)
  }

(* Temporary per-instance wrapping overrides are memory-only. Returning to
   the configured value removes the override so later config edits still apply. *)
let canonical_line_wrap_override ~lang value =
  if value = configured_line_wrapping_in_model (Runtime.model ()) ~lang then None
  else Some value
