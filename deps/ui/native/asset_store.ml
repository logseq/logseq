(* Native twin of assets/asset_store.ml — pfs becomes the real
   filesystem under the graph's assets dir. *)

open Promise_ext

type pfs = string

let graphs_dir () = Daemon_client.graphs_dir ()

let graph_dir repo =
  Filename.concat (graphs_dir ()) (Daemon_client.encode_graph repo)

let sdk_graph_path = graph_dir

let asset_dir repo =
  Filename.concat (graph_dir repo) "assets"

let asset_path repo name =
  if repo = "" then invalid_arg "Graph assets require an open graph";
  Resource_native.asset_path ~asset_dir:(asset_dir repo) name

let publish_resource_context ~repo =
  if repo = "" then Resource_native.publish ~repo ~graph_dir:"" ~asset_dir:""
  else
    Resource_native.publish ~repo ~graph_dir:(graph_dir repo)
      ~asset_dir:(asset_dir repo)

let ensure_dir path =
  Daemon_client.mkdir_p path;
  Js.Promise.resolve ()

let pfs_root () =
  match Platform.pfs_handle () with
  | Some p -> p
  | None -> graphs_dir ()

let abs_path (_pfs : pfs) (path : string) : string =
  if String.length path > 0 && path.[0] = '/' then path
  else Filename.concat (pfs_root ()) path

let write_file pfs path (u8 : Js.Typed_array.Uint8Array.t) =
  let p = abs_path pfs path in
  Daemon_client.mkdir_p (Filename.dirname p);
  let oc = open_out_bin p in
  output_bytes oc u8;
  close_out oc;
  Js.Promise.resolve ()

let read_file pfs path =
  let p = abs_path pfs path in
  let ic = open_in_bin p in
  let n = in_channel_length ic in
  let b = Bytes.of_string (really_input_string ic n) in
  close_in ic;
  Js.Promise.resolve b

let stat pfs path =
  let p = abs_path pfs path in
  if Sys.file_exists p then Js.Promise.resolve true
  else Js.Promise.resolve false

let unlink pfs path =
  (try Sys.remove (abs_path pfs path) with _ -> ());
  Js.Promise.resolve ()

let sha256_hex (u8 : Js.Typed_array.Uint8Array.t) : string Js.Promise.t =
  Js.Promise.resolve
    (Digestif.SHA256.(to_hex (digest_bytes u8)))

let utf8_bytes = Bytes.of_string
let upload_body data = Fetch.BodyInit.make (Bytes.unsafe_to_string data)

let read_asset ~repo ~name =
  try
    let data = In_channel.with_open_bin (asset_path repo name) In_channel.input_all in
    Js.Promise.resolve (Bytes.unsafe_of_string data)
  with Sys_error _ | Invalid_argument _ as exn -> Js.Promise.reject exn

let backup_entries ~repo =
  let promise, resolve, reject = Js.Promise.pending () in
  ignore (Thread.create (fun () ->
      let result =
        try
          let dir = asset_dir repo in
          let names =
            match Unix.lstat dir with
            | { Unix.st_kind = Unix.S_DIR; _ } -> Some (Sys.readdir dir)
            | _ -> failwith "Graph assets path is not a directory"
            | exception Unix.Unix_error (Unix.ENOENT, _, _) -> None
          in
          Ok (match names with
              | None -> []
              | Some names ->
                  Array.sort String.compare names;
                  Array.to_list names |> List.filter_map (fun name ->
                      let path = asset_path repo name in
                      if (Unix.lstat path).Unix.st_kind <> Unix.S_REG then None
                      else Some ("assets/" ^ name,
                        In_channel.with_open_bin path In_channel.input_all)))
        with exn -> Error exn
      in
      Host.enqueue (fun () ->
        match result with Ok entries -> resolve entries | Error exn -> reject exn)) ());
  promise

let image_variant_encoder : (mime:string -> size:int -> bytes -> (int * bytes) option) option ref =
  ref None

let install_image_variant_encoder encode =
  image_variant_encoder := Some encode

let publish_image_variants ~mime data =
  match !image_variant_encoder with
  | None -> Js.Promise.resolve []
  | Some encode ->
      let promise, resolve, reject = Js.Promise.pending () in
      ignore (Thread.create (fun () ->
        let result =
          try
            Ok (List.filter_map (fun size ->
                Option.map (fun (width, payload) -> size, width, payload)
                  (encode ~mime ~size data)) [1024; 1600])
          with
          | Failure _ -> Ok []
          | exn -> Error exn
        in
        Host.enqueue (fun () ->
          match result with Ok variants -> resolve variants | Error exn -> reject exn)) ());
      promise

let utf16_length text =
  let rec count offset length =
    if offset >= String.length text then length
    else
      let decoded = String.get_utf_8_uchar text offset in
      let width = if Uchar.to_int (Uchar.utf_decode_uchar decoded) > 0xffff then 2 else 1 in
      count (offset + Uchar.utf_decode_length decoded) (length + width)
  in
  count 0 0

let make_url (_ : Webapi.Blob.t) : string = ""

let write_asset ~repo ~name ~u8 =
  let path = asset_path repo name in
  Daemon_client.mkdir_p (Filename.dirname path);
  let oc = open_out_bin path in
  output_bytes oc u8;
  close_out oc;
  Js.Promise.resolve ()

let delete_asset ~(repo : string) ~(name : string) : unit Js.Promise.t =
  let path = asset_path repo name in
  (try Sys.remove path with _ -> ());
  Js.Promise.resolve ()
