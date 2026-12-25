(* Generate build metadata for the native db-worker binary.
   Matches deps/db-worker/vite.config.mjs and cli/vite.config.mjs so
   bundled native workers report the same git revision and ISO-8601
   build timestamp as Node/CLI builds. *)

let non_empty_env name =
  match Sys.getenv_opt name with
  | Some value ->
      let trimmed = String.trim value in
      if String.equal trimmed "" then None else Some trimmed
  | None -> None

let git_revision root =
  if not (Sys.file_exists (Filename.concat root ".git")) then None
  else
    try
      let input =
        Unix.open_process_args_in "git"
          [| "git"; "-C"; root; "describe"; "--long"; "--always"; "--dirty" |]
      in
      let line = try input_line input with End_of_file -> "" in
      match Unix.close_process_in input with
      | Unix.WEXITED 0 ->
          let trimmed = String.trim line in
          if String.equal trimmed "" then None else Some trimmed
      | _ -> None
    with Unix.Unix_error _ -> None

let iso8601_utc () =
  let tm = Unix.gmtime (Unix.gettimeofday ()) in
  Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ"
    (tm.Unix.tm_year + 1900)
    (tm.Unix.tm_mon + 1)
    tm.Unix.tm_mday
    tm.Unix.tm_hour
    tm.Unix.tm_min
    tm.Unix.tm_sec

let resolve_revision root =
  match non_empty_env "LOGSEQ_BUILD_REVISION" with
  | Some value -> value
  | None -> (
      match non_empty_env "LOGSEQ_REVISION" with
      | Some value -> value
      | None -> (
          match git_revision root with
          | Some value -> value
          | None -> "dev"))

let resolve_build_time () =
  match non_empty_env "LOGSEQ_BUILD_TIME" with
  | Some value -> value
  | None -> iso8601_utc ()

let default_repo_root () =
  let src_root =
    match non_empty_env "DUNE_SOURCEROOT" with
    | Some value -> value
    | None -> "."
  in
  Filename.concat (Filename.concat src_root "..") ".."

let () =
  let root, target =
    match Sys.argv with
    | [| _; target |] -> (default_repo_root (), target)
    | [| _; root; target |] -> (root, target)
    | _ -> invalid_arg "usage: build_metadata_gen [repo-root] <target>"
  in
  let out = open_out target in
  Fun.protect ~finally:(fun () -> close_out out) (fun () ->
      Printf.fprintf out "let build_time = %S\nlet revision = %S\n"
        (resolve_build_time ())
        (resolve_revision root))
