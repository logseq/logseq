(* The helper never owns a visible window. Read its fixed-size sheet with a
   deadline so GNOME startup or a failed toolkit cannot hang the SDL host. *)
exception Snapshot_failed

let helper () =
  Filename.concat (Filename.dirname Sys.executable_name) "logseq-adwaita-controls"

let read_sheet fd size =
  let deadline = Unix.gettimeofday () +. 2. in
  let data = Bytes.create size in
  let extra = Bytes.create 1 in
  let rec read buffer offset length =
    let remaining = deadline -. Unix.gettimeofday () in
    if remaining <= 0. then raise Snapshot_failed;
    match Unix.select [fd] [] [] remaining with
    | [], _, _ -> raise Snapshot_failed
    | _ ->
        (match Unix.read fd buffer offset length with
         | count -> count
         | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EINTR), _, _) ->
             read buffer offset length)
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> read buffer offset length in
  let rec fill offset =
    if offset < size then begin
      let count = read data offset (size - offset) in
      if count = 0 then raise Snapshot_failed;
      fill (offset + count)
    end in
  fill 0;
  if read extra 0 1 <> 0 then raise Snapshot_failed;
  data

let run size args ~dark =
  let program = helper () in
  if not (Sys.file_exists program) then raise Snapshot_failed;
  let input, output = Unix.pipe ~cloexec:true () in
  Fun.protect ~finally:(fun () -> Unix.close input) (fun () ->
    let pid =
      Fun.protect ~finally:(fun () -> Unix.close output) (fun () ->
        Unix.create_process program
          (Array.of_list (program :: args @ [if dark then "dark" else "light"]))
          Unix.stdin output Unix.stderr) in
    let rec wait () =
      match Unix.waitpid [] pid with
      | _, status -> status
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait () in
    let data = match Unix.set_nonblock input; read_sheet input size with
      | data -> data
      | exception error ->
          (try Unix.kill pid Sys.sigkill with Unix.Unix_error (Unix.ESRCH, _, _) -> ());
          ignore (wait ());
          raise error in
    match wait () with
    | Unix.WEXITED 0 -> data
    | _ -> raise Snapshot_failed)

let metrics ~dark : Window_chrome.metrics option =
  match run 4 ["--geometry"] ~dark with
  | data ->
      let read = Bytes.get_uint8 data in
      let width = read 0 and height = read 1 in
      if width = 0 || height = 0 then None
      else Some { width; height; gap = read 2; margin = read 3 }
  | exception (Unix.Unix_error _ | Snapshot_failed) -> None

let light = ref None
let dark = ref None

let shadow_cache = ref None
let shadow_generation = ref 0

let shadow ~dark =
  match !shadow_cache with
  | Some (mode, sheet) when mode = dark -> !shadow_generation, sheet
  | _ ->
      let side = 256 in
      let sheet =
        match run (2 * (1 + 4 * side * side)) ["--shadow"; string_of_int side] ~dark with
        | data -> Some data
        | exception (Unix.Unix_error _ | Snapshot_failed) -> None in
      incr shadow_generation;
      shadow_cache := Some (dark, sheet);
      !shadow_generation, sheet

let clear_cache () =
  shadow_cache := None;
  light := None;
  dark := None

let sheet ~dark:prefer_dark ~geometry =
  let cache = if prefer_dark then dark else light in
  match !cache with
  | Some (key, value) when key = geometry -> value
  | _ ->
      let w, h, scale = geometry in
      let value =
        if w < 1 || w > 256 || h < 1 || h > 256 then None
        else
          match run (w * h * 4 * 64)
            [string_of_int w; string_of_int h; Printf.sprintf "%.17g" scale] ~dark:prefer_dark with
          | pixels -> Some pixels
          | exception (Unix.Unix_error _ | Snapshot_failed) -> None in
      cache := Some (geometry, value);
      value

let face ~dark ~geometry:(w, h, _ as geometry) role (hovered, pressed, focused, active) =
  let bit flag mask = if flag then mask else 0 in
  let state = bit hovered 1 + bit pressed 2 + bit focused 4 + bit active 8 in
  let size = w * h * 4 in
  Option.map (fun pixels -> Bytes.sub pixels ((state * 4 + role) * size) size)
    (sheet ~dark ~geometry)
