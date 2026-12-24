open Outline
open Yojson.Safe.Util

type t = { cli : string; graph : string; page : string; root : string option }

let invoke ?input t args parse =
  let root = match t.root with None -> [] | Some path -> ["--root-dir"; path] in
  let command = if Filename.check_suffix t.cli ".js" then ["node"; t.cli] else [t.cli] in
  let argv = Array.of_list
    (command @ ["--graph"; t.graph; "--output"; "json"] @ root @ args) in
  try
    let ((reader, writer) as process) = Unix.open_process_args argv.(0) argv in
    let body =
      try
        Option.iter (output_string writer) input;
        close_out writer;
        In_channel.input_all reader
      with exn -> ignore (Unix.close_process process); raise exn
    in
    let status = Unix.close_process process in
    let json = Yojson.Safe.from_string body in
    match member "status" json, status with
    | `String "ok", Unix.WEXITED 0 -> Ok (parse (member "data" json))
    | `String "error", _ -> Error (json |> member "error" |> member "message" |> to_string)
    | _ -> Error "Logseq CLI failed"
  with
  | Unix.Unix_error (code, _, _) -> Error (Unix.error_message code)
  | Sys_error message -> Error message
  | Yojson.Json_error _ | Type_error _ | Undefined _ ->
      Error "Unexpected CLI response. Check --cli and refresh"

let page_root t =
  invoke t ["show"; "--page"; t.page; "--level"; "1"; "--linked-references"; "false"]
    (fun data ->
      let root = member "root" data in
      if member "logseq.property/built-in?" root = `Bool true
         && member "block/title" root = `String "Library"
      then Error "Library contains pages, not editable blocks"
      else Ok (member "db/id" root |> to_int))
  |> Result.join

let ( let* ) = Result.bind

(* "show" expands linked blocks and replaces UUIDs with display labels.
   Editing needs the original block ID and unmodified source instead. *)
let page_query = {|
[:find (pull ?b [:db/id :block/title :block/parent :block/order
                 {:block/link [:db/id :block/title]}
                 {:block/refs [:block/uuid :block/title]}])
 :in $ ?page
 :where [?b :block/page ?page]
        (not [?b :logseq.property/created-from-property])]
|}

let reference = Str.regexp {|\[\[\([0-9a-fA-F-]+\)\]\]|}

let display_title child title =
  match member "block/refs" child with
  | `List (_ :: _ as refs) ->
      let labels = Hashtbl.create (List.length refs) in
      List.iter (fun ref_ ->
        match member "block/uuid" ref_, member "block/title" ref_ with
        | `String uuid, `String label -> Hashtbl.replace labels uuid label
        | _ -> ()) refs;
      Str.global_substitute reference (fun s ->
        match Hashtbl.find_opt labels (Str.matched_group 1 s) with
        | Some label -> "[[" ^ label ^ "]]"
        | None -> Str.matched_string s) title
  | _ -> title

let outline root data =
  let rows = member "result" data |> to_list in
  let children = Hashtbl.create (List.length rows) in
  List.iter (fun row ->
    let child = index 0 row in
    let parent = child |> member "block/parent" |> member "db/id" |> to_int in
    let order = match member "block/order" child with
      | `String order -> order
      | `Int order -> string_of_int order
      | _ -> "" in
    Hashtbl.add children parent (order, child)) rows;
  let blocks = Dynarray.create () in
  let rec visit depth parent =
    Hashtbl.find_all children parent
    |> List.sort (fun (a, _) (b, _) -> String.compare a b)
    |> List.iter (fun (_, child) ->
      let id = member "db/id" child |> to_int in
      let title = member "block/title" child |> to_string_option
        |> Option.value ~default:"" in
      let linked, display = match member "block/link" child with
        | `Null -> false, display_title child title
        | link ->
            let label = member "block/title" link |> to_string_option
              |> Option.value ~default:"" in
            true, "[linked block] " ^ label in
      Dynarray.add_last blocks { id; title; display; depth; linked };
      visit (depth+1) id)
  in
  visit 0 root;
  Dynarray.to_array blocks

let load t () =
  let* root = page_root t in
  invoke t ["query"; "--query"; page_query; "--inputs"; Printf.sprintf "[%d]" root]
    (outline root)

let save t target text =
  let location = match target with
    | Update id -> ["--id"; string_of_int id]
    | Root -> ["--target-page"; t.page]
    | After id -> ["--target-id"; string_of_int id; "--pos"; "sibling"]
    | Child id -> ["--target-id"; string_of_int id; "--pos"; "last-child"]
  in
  invoke ~input:text t (["upsert"; "block"; "--content-stdin"] @ location)
    (fun data ->
      match target with
      | Update id -> id
      | _ -> member "result" data |> index 0 |> to_int)
