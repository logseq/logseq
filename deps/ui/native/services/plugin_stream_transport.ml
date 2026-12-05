type outcome = {
  status : int;
  raw_headers : string;
}

external available : unit -> bool = "logseq_plugin_stream_available"

external perform_c :
  string -> string -> string array -> string -> int64 ->
  (string -> unit) -> (string -> unit) -> bool * int * string * string
  = "logseq_plugin_stream_perform_bc" "logseq_plugin_stream_perform"

let perform ~url ~meth ~headers ~body ~timeout_ms ~on_headers ~on_chunk =
  try
    let ok, status, error, raw_headers =
      perform_c url meth (Array.of_list headers) body timeout_ms on_headers on_chunk
    in
    if ok then Ok { status; raw_headers }
    else Error error
  with Failure message -> Error message
