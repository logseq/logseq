(** OPML and HTML renderers for Markdown content and structured export trees. *)

val opml :
  content:string ->
  format:string ->
  options:Datascript.value ->
  title:string ->
  string

val opml_tree :
  nodes:Export_file.export_node list ->
  format:string ->
  options:Datascript.value ->
  title:string ->
  string

val html :
  content:string ->
  format:string ->
  options:Datascript.value ->
  string

val html_tree :
  nodes:Export_file.export_node list ->
  format:string ->
  options:Datascript.value ->
  string
