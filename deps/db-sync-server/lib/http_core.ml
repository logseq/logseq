type request =
  { http_method : string
  ; target : string
  ; body : string
  }

type response =
  { status : int
  ; body : string
  ; content_type : string
  }

let json status body = { status; body; content_type = "application/json" }
let ok_true = json 200 {|{"ok":true}|}
let not_found = json 404 {|{"error":"not found"}|}
let bad_request message = json 400 (Printf.sprintf {|{"error":%S}|} message)

let split_path target =
  let path =
    match String.index_opt target '?' with
    | None -> target
    | Some index -> String.sub target 0 index
  in
  path
  |> String.split_on_char '/'
  |> List.filter (fun part -> String.length part > 0)

let handle request =
  match request.http_method, split_path request.target with
  | "GET", [ "health" ] -> ok_true
  | "GET", [ "sync"; graph_id; "health" ] when String.length graph_id > 0 -> ok_true
  | "GET", [ "sync"; "" ] -> bad_request "missing graph id"
  | "GET", [ "sync" ] -> bad_request "missing graph id"
  | _ -> not_found
