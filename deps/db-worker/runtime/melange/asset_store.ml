(* Per-repo binary asset store. Node: <LOGSEQ_WORKER_DB_DIR>/<repo>/
   assets/<name>. Browser worker: window.pfs / globalThis.pfs under
   memory:///<graph>/assets (cljs platform/browser.cljs). *)

type pfs

external window_ : < pfs : pfs Js.Undefined.t > Js.t Js.Undefined.t = "window"
  [@@mel.scope "globalThis"]

external global_pfs : pfs Js.Undefined.t = "pfs" [@@mel.scope "globalThis"]

type stat = { kind : string [@mel.as "type"] }

external pfs_stat : pfs -> string -> stat Js.Promise.t = "stat" [@@mel.send]

external pfs_lstat : pfs -> string -> Js.Json.t Js.Promise.t = "lstat" [@@mel.send]
external promise_error_code : Js.Promise.error -> string option = "code"
  [@@mel.get] [@@mel.return { undefined_to_opt }]

external pfs_mkdir : pfs -> string -> unit Js.Promise.t = "mkdir" [@@mel.send]

external pfs_read : pfs -> string -> Js.Typed_array.ArrayBuffer.t Js.Promise.t
  = "readFile" [@@mel.send]

external pfs_write
  :  pfs
  -> string
  -> Js.Typed_array.Uint8Array.t
  -> unit Js.Promise.t = "writeFile" [@@mel.send]

external pfs_unlink : pfs -> string -> unit Js.Promise.t = "unlink"
  [@@mel.send]

external promise_error_message : Js.Promise.error -> string option = "message"
  [@@mel.get] [@@mel.return { undefined_to_opt }]

let task_of_promise promise =
  let task, resolver = Db_worker_effect.wait () in
  let finish result =
    if Db_worker_effect.is_pending task then Db_worker_effect.wakeup resolver result
  in
  let on_ok value = finish (Ok value); Js.Promise.resolve () in
  let on_error error =
    let message =
      Option.value (promise_error_message error) ~default:"JavaScript promise rejected"
    in
    finish (Error message);
    Js.Promise.resolve ()
  in
  ignore
    (promise |> Js.Promise.then_ on_ok |> Js.Promise.catch on_error
      : unit Js.Promise.t);
  Db_worker_effect.bind task (function
    | Ok value -> Db_worker_effect.pure value
    | Error message -> Db_worker_effect.error (Failure message))

let is_browser () =
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker -> true
  | _ -> false

(* cljs browser-pfs *)
let browser_pfs () =
  match Js.Undefined.toOption window_ with
  | Some w ->
      (match Js.Undefined.toOption w##pfs with
       | Some p -> Db_worker_effect.pure p
       | None ->
           (match Js.Undefined.toOption global_pfs with
            | Some p -> Db_worker_effect.pure p
            | None ->
                Db_worker_effect.error
                  (Failure "browser pfs is not available")))
  | None ->
      (match Js.Undefined.toOption global_pfs with
       | Some p -> Db_worker_effect.pure p
       | None ->
           Db_worker_effect.error (Failure "browser pfs is not available"))

(* cljs graph-assets-dir computes url-to-path(memory:///<graph>/assets),
   so the pfs path is js/URL-percent-encoded (a graph named "rtc 2" lives
   at /rtc%202/…); asset-path then joins the file name unencoded.
   <graph> strips one leading logseq_db_ prefix.
   url_path_encode applies the WHATWG path percent-encode set: C0
   controls, space, reserved bytes dquote hash lt gt question backquote
   lbrace rbrace, DEL, and non-ASCII bytes; '%' stays raw. *)
let db_version_prefix = "logseq_db_"

let strip_db_prefix repo =
  let trimmed = String.trim repo in
  let n = String.length db_version_prefix in
  if
    String.length trimmed >= n
    && String.sub trimmed 0 n = db_version_prefix
  then String.trim (String.sub trimmed n (String.length trimmed - n))
  else trimmed

let url_path_encode (s : string) : string =
  let needs_encode c =
    let b = Char.code c in
    b <= 0x20 || b >= 0x7f
    ||
    match c with
    | '"' | '#' | '<' | '>' | '?' | '`' | '{' | '}' -> true
    | _ -> false
  in
  if not (String.exists needs_encode s) then s
  else begin
    let buf = Buffer.create (String.length s) in
    String.iter
      (fun c ->
        if needs_encode c then
          Buffer.add_string buf (Printf.sprintf "%%%02X" (Char.code c))
        else Buffer.add_char buf c)
      s;
    Buffer.contents buf
  end

let browser_path ~repo ~name =
  url_path_encode ("/" ^ strip_db_prefix repo ^ "/assets") ^ "/" ^ name

let base_dir () =
  match Runtime_env.env "LOGSEQ_WORKER_DB_DIR" with
  | Some dir -> dir
  | None -> "."

let sanitize_repo_name repo =
  String.map (fun c -> match c with '/' | '\\' | ':' -> '-' | c -> c) repo

let path ~repo ~name =
  if is_browser () then browser_path ~repo ~name
  else
    let repo_dir =
      match Graph_dir.repo_to_encoded_graph_dir_name repo with
      | Some dir -> dir
      | None -> sanitize_repo_name repo
    in
    Filename.concat
      (Filename.concat (base_dir ()) repo_dir)
      (Filename.concat "assets" name)

let pfs_parent dir = Filename.dirname dir

(* A different file can win the race to create a shared parent. Only
   accept a failed mkdir if the directory is now present. *)
let rec ensure_pfs_dir pfs dir =
  if dir = "" || dir = "/" || dir = "." then Db_worker_effect.pure ()
  else
    let open Db_worker_effect.Infix in
    let check () =
      task_of_promise (pfs_stat pfs dir) >>= fun stat ->
      if stat.kind = "dir" then Db_worker_effect.pure ()
      else Db_worker_effect.error (Failure (dir ^ ": not a directory"))
    in
    Db_worker_effect.catch (check ()) (fun _ ->
        ensure_pfs_dir pfs (pfs_parent dir) >>= fun () ->
        Db_worker_effect.catch (task_of_promise (pfs_mkdir pfs dir))
          (fun error -> Db_worker_effect.catch (check ()) (fun _ -> Db_worker_effect.error error)))

let read_bytes ~repo ~name =
  if is_browser () then
    Db_worker_effect.bind (browser_pfs ()) (fun pfs ->
        Db_worker_effect.map (fun payload -> U8a.to_string (U8a.of_buffer payload))
          (task_of_promise (pfs_read pfs (browser_path ~repo ~name))))
  else File_sys.read_binary (path ~repo ~name)

(* LightningFS has no exclusive write flag. All browser asset writers,
   including UI uploads, hold the same Web Lock through the final write. *)
let browser_write ~exclusive ~repo ~name payload =
  let open Db_worker_effect.Infix in
  let file_path = browser_path ~repo ~name in
  Navigator_locks.request ~name:("logseq-asset:" ^ Filename.basename name) (fun _ ->
      browser_pfs () >>= fun pfs ->
      ensure_pfs_dir pfs (pfs_parent file_path) >>= fun () ->
      let available =
        if not exclusive then Db_worker_effect.pure true
        else task_of_promise
          (pfs_lstat pfs file_path
           |> Js.Promise.then_ (fun _ -> Js.Promise.resolve false)
           |> Js.Promise.catch (fun error ->
                if promise_error_code error = Some "ENOENT" then Js.Promise.resolve true
                else Js.Promise.reject
                    (Failure (Option.value (promise_error_message error)
                                ~default:"asset lstat failed"))))
      in
      available >>= fun create ->
      if not create then Db_worker_effect.pure false
      else Db_worker_effect.map (fun () -> true)
          (task_of_promise (pfs_write pfs file_path (U8a.of_string payload))))

let write_bytes ~repo ~name payload =
  if is_browser () then
    Db_worker_effect.map ignore (browser_write ~exclusive:false ~repo ~name payload)
  else begin
    let p = path ~repo ~name in
    Db_worker_effect.bind (File_sys.mkdir_p (Filename.dirname p)) (fun () ->
        File_sys.write_binary p payload)
  end

external link_sync : string -> string -> unit = "linkSync" [@@mel.module "fs"]
external exn_code : Js.Exn.t -> string option = "code"
  [@@mel.get] [@@mel.return { undefined_to_opt }]

let write_bytes_if_absent ~repo ~name payload =
  if is_browser () then browser_write ~exclusive:true ~repo ~name payload
  else
    let open Db_worker_effect.Infix in
    let dest = path ~repo ~name in
    let dir = Filename.dirname dest in
    let tmp = Filename.concat dir (".asset-" ^ Uuid_gen.uuid ()) in
    File_sys.mkdir_p dir >>= fun () ->
    Db_worker_effect.finally
      (File_sys.write_binary tmp payload >>= fun () ->
       match link_sync tmp dest with
       | () -> Db_worker_effect.pure true
       | exception Js.Exn.Error e when exn_code e = Some "EEXIST" ->
           Db_worker_effect.pure false)
      (fun () -> File_sys.remove tmp)

let exists ~repo ~name =
  if is_browser () then
    Db_worker_effect.catch
      (Db_worker_effect.bind (browser_pfs ()) (fun pfs ->
           Db_worker_effect.map (fun _ -> true)
             (task_of_promise (pfs_stat pfs (browser_path ~repo ~name)))))
      (fun _ -> Db_worker_effect.pure false)
  else File_sys.exists (path ~repo ~name)

let delete ~repo ~name =
  if is_browser () then
    Db_worker_effect.catch
      (Db_worker_effect.bind (browser_pfs ()) (fun pfs ->
           task_of_promise (pfs_unlink pfs (browser_path ~repo ~name))))
      (fun _ -> Db_worker_effect.pure ())
  else File_sys.remove (path ~repo ~name)

external pfs_children : pfs -> string -> string array Js.Promise.t = "readdir" [@@mel.send]
external pfs_rmdir : pfs -> string -> unit Js.Promise.t = "rmdir" [@@mel.send]
external file_kind : Js.Json.t -> string = "type" [@@mel.get]

(* A literal graph name such as A%20B can also be the worker directory
   for A B. Ownership is ambiguous even when their database locks differ. *)
let encoded_graph_alias name =
  (* %02X is a minimum width. A single Unicode unit may emit more digits. *)
  let hex = function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false in
  let rec scan i =
    i + 2 < String.length name
    && ((name.[i] = '%' && hex name.[i + 1] && hex name.[i + 2]) || scan (i + 1))
  in
  scan 0

let remove_graph_files ~repo =
  let open Db_worker_effect.Infix in
  (* Match the UI's literal LightningFS directory. Never normalize an unsafe
     name or delete an encoded alias which might belong to a different graph. *)
  let prefix = "logseq_db_" in
  let graph =
    if String.starts_with ~prefix repo then
      String.sub repo (String.length prefix) (String.length repo - String.length prefix)
    else repo
  in
  if not (is_browser ()) || graph = "" || graph = "." || graph = ".."
     || encoded_graph_alias graph || String.contains graph '/' || String.contains graph '\\'
  then Db_worker_effect.pure ()
  else
    browser_pfs () >>= fun pfs ->
    let root = "/" ^ graph ^ "/assets" in
    let rec remove path =
      task_of_promise (pfs_lstat pfs path) >>= fun info ->
      if file_kind info <> "dir" then task_of_promise (pfs_unlink pfs path)
      else
        task_of_promise (pfs_children pfs path) >>= fun names ->
        let rec next i =
          if i = Array.length names then task_of_promise (pfs_rmdir pfs path)
          else remove (path ^ "/" ^ names.(i)) >>= fun () -> next (i + 1)
        in
        next 0
    in
    task_of_promise
      (pfs_lstat pfs root
       |> Js.Promise.then_ (fun _ -> Js.Promise.resolve true)
       |> Js.Promise.catch (fun error ->
            if promise_error_code error = Some "ENOENT" then Js.Promise.resolve false
            else Js.Promise.reject (Failure "Cannot inspect graph assets")))
    >>= fun exists -> if exists then remove root else Db_worker_effect.pure ()
