module E = Db_worker_effect
open E.Infix

let directory graph_dir = Filename.concat graph_dir "log"

let yyyymmdd t =
  let year, month, day, _, _, _, _ =
    Time.civil_fields (Time.civil_of_epoch_ms (Time.local_tz ()) t)
  in
  Printf.sprintf "%04d%02d%02d" year month day

(* Each log family keeps its seven most recent daily files. *)
let enforce_retention pattern dir =
  File_sys.readdir dir >>= fun names ->
  let files = List.filter (Regexp.test pattern) names |> List.sort String.compare in
  let rec drop n = function
    | name :: rest when n > 0 ->
        let path = Filename.concat dir name in
        E.catch
          (File_sys.is_file path >>= fun file ->
           if file then File_sys.remove path else E.pure ())
          (fun _ -> E.pure ()) >>= fun () ->
        drop (n - 1) rest
    | _ -> E.pure ()
  in
  drop (List.length files - 7) files
