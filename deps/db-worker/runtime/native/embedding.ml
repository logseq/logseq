(* Native OpenAI-compatible embedding client. The endpoint is an external
   service URL such as http://127.0.0.1:8765/v1/embeddings; sqlite-vec only
   stores and searches vectors, it does not run model inference. *)

let default_embedding_model = "all-MiniLM-L6-v2"
let embedding_fetch_timeout_ms = 120000.
let embedding_fetch_retry_ms = 250.

let embedding_model_dimensions =
  [ ("all-MiniLM-L6-v2", 384)
  ; ("BAAI/bge-m3", 1024)
  ; ("Qwen/Qwen3-Embedding-4B", 2560)
  ]

let non_empty_env name =
  match Runtime_env.env name with
  | Some value when String.trim value <> "" -> Some value
  | _ -> None

let endpoint () = non_empty_env "LOGSEQ_EMBEDDINGS_URL"
let enabled () = Option.is_some (endpoint ())

let model_id () =
  if not (enabled ()) then None
  else Some (Option.value (non_empty_env "LOGSEQ_EMBEDDING_MODEL") ~default:default_embedding_model)

let dimension () =
  match model_id () with
  | None -> failwith "platform embedding/dimension missing"
  | Some model ->
      (match List.assoc_opt model embedding_model_dimensions with
       | Some dimension -> dimension
       | None ->
           failwith
             (Printf.sprintf "Unsupported embedding model dimension {:model-id %s}" model))

let json_string s = Yojson.Safe.to_string (`String s)

(* cljs <fetch-embedding-response — retry transport failures until the
   deadline; an HTTP response, even an error status, is terminal. *)
let rec fetch_embedding_response endpoint model request start () =
  Db_worker_effect.catch (Http.send request) (fun exn ->
      if Time.diff_monotonic_ms start (Time.monotonic_now ()) < embedding_fetch_timeout_ms then
        Db_worker_effect.bind (Db_worker_effect.sleep embedding_fetch_retry_ms)
          (fetch_embedding_response endpoint model request start)
      else
        Db_worker_effect.error
          (Failure
             (Printf.sprintf
                "embedding server fetch failed {:endpoint %s, :model-id %s} %s"
                endpoint model (Printexc.to_string exn))))

let json_member key = function
  | `Assoc fields -> List.assoc_opt key fields
  | _ -> None

let json_index = function
  | `Int value -> float_of_int value
  | `Float value -> value
  | json -> failwith ("embedding response index is not numeric: " ^ Yojson.Safe.to_string json)

let json_embedding = function
  | `List values  ->
      Array.of_list
        (List.map
           (function
             | `Int value -> float_of_int value
             | `Float value -> value
             | json ->
                 failwith
                   ("embedding response vector element is not numeric: "
                    ^ Yojson.Safe.to_string json))
           values)
  | json -> failwith ("embedding response embedding is not an array: " ^ Yojson.Safe.to_string json)

(* OpenAI-compatible response: body.data sorted by index, mapped to float
   vectors. Malformed responses are server contract violations. *)
let vectors_of_body body =
  let json =
    try Yojson.Safe.from_string body
    with exn ->
      failwith
        ("embedding response is not valid JSON: " ^ Printexc.to_string exn)
  in
  match json_member "data" json with
  | Some (`List items)  ->
      items
      |> List.map (fun item ->
             let index =
               match json_member "index" item with
               | Some value -> json_index value
               | None -> failwith "embedding response item is missing index"
             in
             let embedding =
               match json_member "embedding" item with
               | Some value -> json_embedding value
               | None -> failwith "embedding response item is missing embedding"
             in
             (index, embedding))
      |> List.sort (fun (left, _) (right, _) -> compare left right)
      |> List.map snd
  | _ -> failwith "embedding response is missing a data array"

let embed_texts texts =
  let open Db_worker_effect.Infix in
  if texts = [] then Db_worker_effect.pure []
  else
    match endpoint (), model_id () with
    | Some url, Some model ->
        let body =
          "{\"model\":" ^ json_string model ^ ",\"input\":["
          ^ String.concat "," (List.map json_string texts) ^ "]}"
        in
        let request =
          { Http.url = url
          ; method_ = "POST"
          ; headers = [ ("Content-Type", "application/json") ]
          ; body = Some body
          }
        in
        let start = Time.monotonic_now () in
        fetch_embedding_response url model request start () >>= fun response ->
        if response.Http.status < 200 || response.Http.status >= 300 then
          Db_worker_effect.error
            (Failure
               (Printf.sprintf
                  "embedding server request failed {:endpoint %s, :status %d, :model-id %s}"
                  url response.Http.status model))
        else Db_worker_effect.pure (vectors_of_body response.Http.body)
    | _ -> Db_worker_effect.error (Failure "platform embedding/embed-texts missing")
