(** OPML and HTML renderers for Markdown content and structured export trees. *)

val opml :
  resolvers:Export_common_impl.resolvers ->
  content:string ->
  format:string ->
  options:Datascript.value ->
  title:string ->
  string

val opml_tree :
  resolvers:Export_common_impl.resolvers ->
  nodes:Export_file.export_node list ->
  format:string ->
  options:Datascript.value ->
  title:string ->
  string

val html :
  resolvers:Export_common_impl.resolvers ->
  content:string ->
  format:string ->
  options:Datascript.value ->
  string

val html_tree :
  resolvers:Export_common_impl.resolvers ->
  nodes:Export_file.export_node list ->
  format:string ->
  options:Datascript.value ->
  string
