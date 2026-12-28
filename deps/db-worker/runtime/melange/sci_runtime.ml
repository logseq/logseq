external run : string -> (int -> string -> string [@u]) -> string
  = "evaluate" [@@mel.module "./query_sci.js"]

let eval payload lookup =
  try run payload (fun [@u] eid attr -> lookup eid attr)
  with Js.Exn.Error e as exn ->
    match Js.Exn.message e with
    | Some message -> failwith message
    | None -> raise exn
