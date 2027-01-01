module J = Yojson.Safe
open J.Util

type terminal = {
  address : string;
  created : string;
  parent : string option;
  dies : bool;
  title : string;
  status : string;
}

type machine = { name : string; id : string; state : string }
type snapshot = { terminals : terminal list; machines : machine list }
type tree = { item : terminal; children : tree list; blocked : int; orphan : bool }

let machine address =
  match String.split_on_char '/' address with
  | [host; _] -> Some host
  | _ -> None

let terminal json =
  let field key = member key json in
  let address = field "address" |> to_string in
  let qualify parent =
    match machine address, machine parent with
    | Some host, None -> host ^ "/" ^ parent
    | _ -> parent in
  let status =
    if field "state" = `String "finished" then "finished"
    else match field "status" with
      | `Null -> "unknown"
      | report -> member "state" report |> to_string in
  let title =
    [field "name"; field "title"; field "template";
     (match field "argv" with `List (`String cmd :: _) -> `String (Filename.basename cmd) | _ -> `Null)]
    |> List.find_map (function `String s when s <> "" -> Some s | _ -> None)
    |> Option.value ~default:address in
  { address; created = J.to_string (field "created_ms"); title; status;
    parent = Option.map qualify (field "parent" |> to_string_option);
    dies = field "die_with_parent" = `Bool true }

let snapshot json =
  let machine j =
    let str key = member key j |> to_string in
    {name = str "name"; id = str "id"; state = str "state"} in
  { terminals = member "terminals" json |> to_list |> List.map terminal;
    machines = member "machines" json |> to_list |> List.map machine }

let templates json =
  member "templates" json |> to_list |> List.filter_map (fun template ->
    if member "error" template = `Null then Some (member "name" template |> to_string)
    else None)

let forest terminals =
  let by_address = Hashtbl.create 16 and children = Hashtbl.create 16 in
  List.iter (fun t -> Hashtbl.replace by_address t.address t) terminals;
  let roots = List.filter (fun t ->
    match t.parent with
    | Some p when Hashtbl.mem by_address p -> Hashtbl.add children p t; false
    | _ -> true) terminals in
  let rec build item =
    let children = Hashtbl.find_all children item.address |> List.rev_map build in
    let blocked = List.fold_left (fun n child -> n + child.blocked)
      (if item.status = "blocked" then 1 else 0) children in
    {item; children; blocked;
     orphan = Option.exists (fun p -> not (Hashtbl.mem by_address p)) item.parent} in
  let urgent, rest = List.partition (fun node -> node.blocked > 0) (List.map build roots) in
  urgent @ rest

type visible = { node : tree; depth : int; expanded : bool }

let visible_rows ~waiting ~folded roots =
  let rec visit depth acc node =
    if waiting && node.blocked = 0 then acc else
    let expanded = node.children <> [] && (waiting || not (List.mem node.item.address folded)) in
    let acc = {node; depth; expanded} :: acc in
    if expanded then List.fold_left (visit (depth + 1)) acc node.children else acc in
  List.rev (List.fold_left (visit 0) [] roots)

let rec affected node =
  node.item.address :: List.concat_map (fun child ->
    if child.item.dies then affected child else []) node.children

let executable () =
  let bin = if Sys.win32 then "herdr-core.exe" else "herdr-core" in
  match Sys.getenv_opt "HOME" with
  | Some home when Sys.file_exists (Filename.concat home (".local/bin/" ^ bin)) ->
      Filename.concat home (".local/bin/" ^ bin)
  | _ -> bin

exception Rejected of string
type failure = Missing | Disconnected | Rejection of string
type 'a job = {
  result : ('a, failure) result option Atomic.t;
  pid : int option Atomic.t;
  cancelled : bool Atomic.t;
}

let cancel job =
  Atomic.set job.cancelled true;
  Option.iter (fun pid -> try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ())
    (Atomic.exchange job.pid None)

external protect_pipe : Unix.file_descr -> bool = "herdr_protect_pipe"

(* The core owns terminals. Only the short-lived stdio transport belongs to
   this pane; cancellation never sends a terminal.kill request. *)
let connect work =
  let job = {result = Atomic.make None; pid = Atomic.make None; cancelled = Atomic.make false} in
  let run () =
    let program = executable () in
    let input, output = Unix.open_process_args program [|program; "connect"|] in
    Atomic.set job.pid (Some (Unix.process_pid (input, output)));
    Fun.protect ~finally:(fun () ->
      cancel job;
      ignore (Unix.close_process (input, output))) (fun () ->
        if Atomic.get job.cancelled then raise End_of_file;
        if not Sys.win32 then begin
          ignore (Thread.sigmask Unix.SIG_BLOCK [Sys.sigpipe]);
          if not (protect_pipe (Unix.descr_of_out_channel output)) then raise End_of_file
        end;
        let read () = J.from_string (input_line input) in
        let call method_ params =
          let request = `Assoc ["jsonrpc",`String "2.0"; "id",`Int 1;
            "method",`String method_; "params",`Assoc params] in
          output_string output (J.to_string request ^ "\n");
          flush output;
          let reply = read () in
          match member "error" reply with
          | `Null -> member "result" reply
          | error -> raise (Rejected (member "message" error |> to_string)) in
        work call read) in
  ignore (Thread.create (fun () ->
    let result = try Ok (run ()) with
      | Unix.Unix_error (Unix.ENOENT, _, _) -> Error Missing
      | Rejected message -> Error (Rejection message)
      | Unix.Unix_error _ | End_of_file | Sys_error _ | Yojson.Json_error _ | Type_error _ ->
          Error Disconnected in
    Atomic.set job.result (Some result)) ());
  job

let watch dirty =
  connect (fun call read ->
    ignore (call "events.subscribe" []);
    Atomic.set dirty true;
    while true do
      match member "method" (read ()) with
      | `String ("event" | "missed" | "heartbeat") -> Atomic.set dirty true
      | _ -> ()
    done)

let list () = connect (fun call _ -> snapshot (call "terminal.list" []))
let request method_ params = connect (fun call _ -> call method_ params)
