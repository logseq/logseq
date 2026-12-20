type outcome = { status : int; raw_headers : string; }
external available : unit -> bool = "logseq_plugin_stream_available"
val perform :
  url:string ->
  meth:string ->
  headers:string list ->
  body:string ->
  timeout_ms:int64 ->
  on_headers:(string -> unit) ->
  on_chunk:(string -> unit) -> (outcome, string) result
