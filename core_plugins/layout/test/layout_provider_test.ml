open Workspace_bench
module L = S.Layout

let check ok message = if not ok then failwith message

let regressions () =
  let overflows width =
    (L.tabs ~count:2 ~active:0 ~width:(Some width) ~previous:0).show_more in
  check (overflows 215 && not (overflows 216) && not (overflows 217)) "tab overflow boundary";
  let tabs = L.tabs ~count:1000 ~active:980 ~width:(Some 1200) ~previous:0 in
  check (tabs.first + tabs.count = 981 && tabs.show_more && tabs.show_new) "active tab";
  let widths = L.arrange ~width:1200 [0.5; 0.5] in
  check (widths = [0,598; 603,597]) "rounded positions";
  check (L.arrange ~width:800 [0.1;0.9] = [0,320;325,475]) "minimum width";
  check (L.canvas ~tiled:true ~tool:false = `Panes) "split canvas"

let benchmarks () =
  List.iter (fun count ->
    let active = count - 1 in
    bench (Printf.sprintf "%d tabs" count) "logseq.layout" "tabs"
      ["count", S.int count; "active", S.int active; "previous", S.int 0; "width", S.int 1200]
      (fun () -> L.tabs ~count ~active ~previous:0 ~width:(Some 1200))) [1;100;1000];
  List.iter (fun count ->
    let shares = List.init count (fun _ -> 1. /. float count) in
    bench (Printf.sprintf "%d panes" count) "logseq.layout" "arrange"
      ["width", S.int 1440; "shares", Array (Array.of_list (List.map (fun n -> Json.Number n) shares))]
      (fun () -> L.arrange ~width:1440 shares)) [2;10;50;100]

let () =
  regressions ();
  if Sys.getenv_opt "LOGSEQ_WORKSPACE_BENCH" = Some "1" then benchmarks ()
