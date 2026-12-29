type runtime

external create : string -> runtime = "logseq_sci_create"
external run : runtime -> string -> (int -> string option) -> string = "logseq_sci_eval"
external current_attr : runtime -> string = "logseq_sci_current_attr"

let runtime = Domain.DLS.new_key (fun () -> create Sci_bundle.source)

let eval payload lookup =
  let rt = Domain.DLS.get runtime in
  run rt payload (fun eid ->
    let attr = current_attr rt in
    match lookup eid attr with
    | s -> Some s
    | exception _ -> None)
