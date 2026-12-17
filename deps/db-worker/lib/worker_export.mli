(** Worker-layer page, block and whole-graph export operations.

    Protocol values are decoded at the endpoint boundary. Export data records
    are constructed only by this module so callers cannot synthesize partial
    content/format/title combinations. *)

type export_format =
  | Format_markdown
  | Format_opml
  | Format_html

val export_format_of_value : Datascript.value -> export_format option

type blocks_export_data = private
  { export_data_content : string
  ; export_data_format : Datascript.value
  ; export_data_title : Datascript.value
  }

val get_all_page_content :
  Datascript.db -> Datascript.value -> (string option * string) list

val get_blocks_export_data :
  Datascript.db ->
  Datascript.value -> Datascript.value -> Datascript.value -> blocks_export_data

val get_debug_datoms : Datascript.conn -> Datascript.datom list

val export_blocks_as_format :
  Datascript.db ->
  Datascript.value ->
  export_format -> Datascript.value -> Datascript.value -> string

val export_all_markdown_files :
  Datascript.db -> Datascript.value -> (string * string) list
