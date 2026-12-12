type t = { base_dir : string }

let create data_dir =
  let base_dir = data_dir ^ "/assets" in
  Node_fs.mkdir_recursive base_dir;
  { base_dir }

let dirname path =
  match String.rindex_opt path '/' with
  | None -> "."
  | Some 0 -> "/"
  | Some index -> String.sub path 0 index

let safe_key key =
  let parts = String.split_on_char '/' key in
  List.for_all (fun part -> part <> "" && part <> "." && part <> "..") parts

let file_path store key = store.base_dir ^ "/" ^ key
let meta_path store key = file_path store key ^ ".meta.json"

let json_escape value =
  let output = Buffer.create (String.length value) in
  String.iter
    (function
      | '"' -> Buffer.add_string output "\\\""
      | '\\' -> Buffer.add_string output "\\\\"
      | '\n' -> Buffer.add_string output "\\n"
      | '\r' -> Buffer.add_string output "\\r"
      | '\t' -> Buffer.add_string output "\\t"
      | c -> Buffer.add_char output c)
    value;
  Buffer.contents output

let put store ~key ~body ~content_type ~checksum ~asset_type =
  if not (safe_key key) then invalid_arg "invalid asset key";
  let path = file_path store key in
  Node_fs.mkdir_recursive (dirname path);
  Node_fs.write_binary path body;
  let field name value = "\"" ^ name ^ "\":\"" ^ json_escape value ^ "\"" in
  let meta =
    "{\"contentType\":\"" ^ json_escape content_type ^ "\",\"customMetadata\":{"
    ^ field "checksum" checksum ^ "," ^ field "type" asset_type ^ "}}"
  in
  Node_fs.write_string (meta_path store key) meta

let get store key =
  if not (safe_key key) then None
  else
    match Node_fs.read_binary (file_path store key) with
    | None -> None
    | Some body ->
      let content_type =
        try
          let text = Node_buffer.to_utf8_string (Node_fs.read_file_binary (meta_path store key)) in
          let json = Js.Json.parseExn text in
          match Js.Json.decodeObject json with
          | Some object_ ->
            (match Js.Dict.get object_ "contentType" with
             | Some value -> Js.Json.decodeString value
             | None -> None)
          | None -> None
        with _ -> None
      in
      Some (body, content_type)

let delete store key =
  if safe_key key then begin
    Node_fs.remove_file (file_path store key);
    Node_fs.remove_file (meta_path store key)
  end
