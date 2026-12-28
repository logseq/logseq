type runtime

external create : string -> runtime = "logseq_sci_create"
external run : runtime -> string -> (int -> string -> string) -> string = "logseq_sci_eval"

let runtime = Domain.DLS.new_key (fun () -> create Sci_bundle.source)
let eval payload lookup = run (Domain.DLS.get runtime) payload lookup
