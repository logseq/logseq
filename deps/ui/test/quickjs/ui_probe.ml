open Plugin_protocol

let check name value = if not value then failwith name
let success = function Ok value -> value | Error error -> failwith (error_name error)
let repo = "logseq_db_quickjs_ui_probe"
let model = ref Model.initial

let spin ready =
  let deadline = Unix.gettimeofday () +. 20. in
  let rec loop () =
    Host.drain ();
    if not (ready ()) then begin
      if Unix.gettimeofday () > deadline then failwith "ui probe deadline";
      Thread.delay 0.001;
      loop ()
    end in
  loop ()

let promise task =
  spin (fun () -> match task.Js.Promise.state with Js.Promise.Pending -> false | _ -> true);
  match task.Js.Promise.state with
  | Js.Promise.Resolved value -> value
  | Js.Promise.Rejected error -> raise error
  | Js.Promise.Pending -> assert false

let observe task =
  let result = ref None in
  ignore (Ui_task.catch
    (Ui_task.bind task (fun value -> result := Some (Ok value); Ui_task.resolve ()))
    (fun error -> result := Some (Error error); Ui_task.resolve ()));
  result

let await result =
  spin (fun () -> Option.is_some !result);
  match Option.get !result with Ok value -> value | Error error -> raise error
let task pending = await (observe pending)

let source path =
  let channel = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in channel)
    (fun () -> really_input_string channel (in_channel_length channel))

let rec find_text node =
  let open Plugin_ui in
  match node with
  | Text text -> Some text.content
  | Column column ->
      List.filter_map find_text (Array.to_list column.children) |> (fun l -> match l with [] -> None | x :: _ -> Some x)
  | Row row ->
      List.filter_map find_text (Array.to_list row.children) |> (fun l -> match l with [] -> None | x :: _ -> Some x)
  | Scroll scroll -> find_text scroll.child
  | _ -> None

let probe_style =
  { Plugin_ui.size = None; weight = None; line_height = None; color = None; mono = false; align = None }

let probe_text content = Plugin_ui.Text { content; style = probe_style }

let probe_canvas children =
  Plugin_ui.Canvas
    { children = Array.of_list children
    ; background = None
    ; offset_x = 0.
    ; offset_y = 0.
    ; scale = 1.
    ; pan_enabled = false
    ; zoom_enabled = false
    ; cursor = None
    ; on_pointer = None
    ; on_wheel = None
    ; on_viewport = None
    ; on_measure = None }

let probe_canvas_node key x content =
  Plugin_ui.Canvas_node
    { key; x; y = 0.; measure = false; child = probe_text content }

let runtime_texts application root =
  let rec walk node acc =
    let acc =
      match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
      | Some properties -> (
          match Lui_protocol.Property_map.find_opt Lui_protocol.TextValue properties with
          | Some (Lui_protocol.StringValue value) -> value :: acc
          | _ -> acc)
      | None -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let runtime_keys application root =
  let rec walk node acc =
    let acc =
      match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
      | Some properties -> (
          match Lui_protocol.Property_map.find_opt Lui_protocol.DataAttrs properties with
          | Some (Lui_protocol.StringValue value) -> value :: acc
          | _ -> acc)
      | None -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let runtime_urls application root =
  let rec walk node acc =
    let acc =
      match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
      | Some properties -> (
          match Lui_protocol.Property_map.find_opt Lui_protocol.UrlValue properties with
          | Some (Lui_protocol.StringValue value) -> value :: acc
          | _ -> acc)
      | None -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let plugin_viewport_probe application scheduler =
  let scope = Signal.scope "plugin-viewport-probe" in
  let context = Lui_ui.context application scope in
  let button icon children = Plugin_ui.Button {
    label = "Send"; on_press = 1; variant = Primary; icon; children } in
  let view token child = Plugin_ui.Scroll {
    child; viewport = Some (`End, token); orientation = Scroll_vertical } in
  let tree = view 0 (button None [||]) in
  let state = Signal.state scheduler tree in
  let dispatch ~slot:_ ~args:_ = () in
  let root = Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] tree) in
  let rec find prop node =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node
          |> Option.map (Lui_protocol.Property_map.mem prop) with
    | Some true -> Some node
    | _ -> List.find_map (find prop) (Lui_runtime.children application node) in
  let viewport () = Option.get (find Lui_protocol.ScrollEndPin root) in
  let compact () =
    match find Lui_protocol.HeightValue root with
    | None -> false
    | Some node ->
        let props = Hashtbl.find application.Lui_runtime.runtime_properties node in
        Lui_protocol.Property_map.find_opt Lui_protocol.HeightValue props = Some (Lui_protocol.IntValue 28) in
  let update tree = Signal.set state tree; ignore (Lui_runtime.flush application) in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let original = viewport () in
  check "plugin text button uses the compact height" (compact ());
  update (view 0 (button (Some "plus") [||]));
  check "plugin icon button uses the compact height" (compact ());
  check "changing content preserves the viewport" (original = viewport ());
  update (view 1 (button None [| probe_text "Preview" |]));
  check "reset token replaces the viewport" (original <> viewport ());
  check "composite buttons size to their content" (not (compact ()));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state)

let wheel_registration_probe application scheduler =
  let scope = Signal.scope "wheel-registration-probe" in
  let context = Lui_ui.context application scope in
  let canvas =
    match probe_canvas [] with
    | Plugin_ui.Canvas canvas -> Plugin_ui.Canvas { canvas with on_wheel = Some 0 }
    | _ -> assert false
  in
  let tree = Plugin_ui.Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } in
  let tree_state = Signal.state scheduler tree in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  check "canvas wheel handler key reaches the native hit-test surface"
    (List.exists (String.starts_with ~prefix:"data-plugin-canvas-wheel\x1fplugin-canvas-wheel-") (runtime_keys application root));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let wheel_delivery_probe application scheduler =
  let scope = Signal.scope "wheel-delivery-probe" in
  let context = Lui_ui.context application scope in
  let canvas =
    match probe_canvas [] with
    | Plugin_ui.Canvas canvas ->
        Plugin_ui.Canvas { canvas with on_wheel = Some 0; offset_x = 10.; scale = 2. }
    | _ -> assert false
  in
  let tree = Plugin_ui.Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } in
  let tree_state = Signal.state scheduler tree in
  let dispatched = ref [] in
  let dispatch ~slot:_ ~args = dispatched := args :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let key =
    match
      List.filter_map
        (fun attr ->
          if String.starts_with ~prefix:"data-plugin-canvas-wheel\x1f" attr then
            Some (String.sub attr 25 (String.length attr - 25))
          else None)
        (runtime_keys application root)
    with
    | [key] -> key
    | _ -> failwith "wheel delivery probe: canvas wheel key missing"
  in
  (* wheel delivery must be deferred (entry ownership on native comes from
     the mailbox drain, never the raw input call) and delta-coalescing: a
     burst merges into one delivery instead of queueing one plugin
     invocation per tick. The queueing scheduler models the host deferral;
     the production wiring executes it inside the entry lock. *)
  let queued = ref [] in
  let flush_backup = !Runtime.schedule_flush in
  Runtime.schedule_flush := (fun callback -> queued := callback :: !queued);
  let wheel dx dy x y =
    check "wheel key still registered"
      (Plugin_surface_view.dispatch_wheel key ~x ~y ~delta_x:dx ~delta_y:dy
         ~ctrl:false ~shift:false ~alt:false ~meta:false)
  in
  wheel 1. 4. 30. 40.;
  wheel 2. 5. 32. 42.;
  wheel 3. 6. 34. 44.;
  check "wheel delivery is deferred, never synchronous" (!dispatched = []);
  check "burst schedules exactly one delivery" (List.length !queued = 1);
  List.iter (fun callback -> callback ()) !queued;
  queued := [];
  let field name args =
    match args with
    | Json.Object fields -> (
        match List.assoc_opt name fields with
        | Some (Json.Number n) -> n
        | _ -> failwith ("wheel arg missing number field " ^ name))
    | _ -> failwith "wheel args are not an object"
  in
  (match !dispatched with
   | [args] ->
       check "coalesced wheel sums deltas"
         (field "deltaX" args = 6. && field "deltaY" args = 15.);
       check "coalesced wheel keeps latest position"
         (field "x" args = (34. -. 10.) /. 2. && field "y" args = (44. -. 0.) /. 2.)
   | _ -> failwith "wheel burst must deliver exactly one merged event");
  (* a tick after the drain starts a fresh accumulation *)
  dispatched := [];
  wheel 7. 8. 50. 60.;
  List.iter (fun callback -> callback ()) !queued;
  queued := [];
  (match !dispatched with
   | [args] ->
       check "post-drain wheel delivers unmerged deltas"
         (field "deltaX" args = 7. && field "deltaY" args = 8.)
   | _ -> failwith "post-drain wheel must deliver exactly one event");
  Runtime.schedule_flush := flush_backup;
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)


let wheel_zoom_probe application scheduler =
  let scope = Signal.scope "wheel-zoom-probe" in
  let context = Lui_ui.context application scope in
  let canvas =
    match probe_canvas [] with
    | Plugin_ui.Canvas canvas ->
        Plugin_ui.Canvas { canvas with zoom_enabled = true; on_viewport = Some 0 }
    | _ -> assert false
  in
  let tree = Plugin_ui.Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } in
  let tree_state = Signal.state scheduler tree in
  let dispatched = ref [] in
  let dispatch ~slot:_ ~args = dispatched := args :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let key =
    match
      List.filter_map
        (fun attr ->
          if String.starts_with ~prefix:"data-plugin-canvas-wheel\x1f" attr then
            Some (String.sub attr 25 (String.length attr - 25))
          else None)
        (runtime_keys application root)
    with
    | [key] -> key
    | _ -> failwith "wheel zoom probe: canvas wheel key missing"
  in
  check "zoom canvas wheel key registered without a plugin wheel callback"
    (Plugin_surface_view.dispatch_wheel key ~x:100. ~y:50. ~delta_x:0. ~delta_y:1.
       ~ctrl:false ~shift:false ~alt:false ~meta:false);
  spin (fun () -> !dispatched <> []);
  let field name args =
    match args with
    | Json.Object fields -> (
        match List.assoc_opt name fields with
        | Some (Json.Number n) -> n
        | _ -> failwith ("viewport arg missing number field " ^ name))
    | _ -> failwith "viewport args are not an object"
  in
  let close expected actual = Float.abs (expected -. actual) < 0.001 in
  (match !dispatched with
   | [args] ->
       let scale = field "scale" args in
       check "host wheel zoom applies a visible scale step" (close 1.197217 scale);
       check "host wheel zoom preserves the pointer anchor"
         (close (-19.7217) (field "offsetX" args) && close (-9.8608) (field "offsetY" args))
   | _ -> failwith "host wheel zoom must emit exactly one viewport event");
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let math_render_probe application scheduler =
  let scope = Signal.scope "math-render-probe" in
  let context = Lui_ui.context application scope in
  let tree =
    probe_canvas
      [ Plugin_ui.Canvas_node
          { key = "math"
          ; x = 0.
          ; y = 0.
          ; measure = false
          ; child =
              Plugin_ui.Button
                { label = "math node"
                ; on_press = 0
                ; variant = Plugin_ui.Ghost
                ; icon = None
                ; children =
                    [| Plugin_ui.Column
                         { gap = 4
                         ; padding = 0
                         ; padding_horizontal = None
                         ; padding_vertical = None
                         ; main = None
                         ; cross = None
                         ; background = None
                         ; border_color = None
                         ; border_width = 0
                         ; corner_radius = 0
                         ; shadow = false
                         ; width = None
                         ; max_width = None
                         ; height = None
                         ; width_viewport = None
                         ; height_viewport = None
                         ; shrink = None
                         ; children =
                             [| Plugin_ui.Text { content = " "; style = probe_style }
                              ; Plugin_ui.Math { tex = "E=mc^2"; display = false; color = None; font_size = None }
                              ; Plugin_ui.Math { tex = "x^2"; display = true; color = None; font_size = None } |] } |] } } ]
  in
  let tree_state = Signal.state scheduler tree in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  check "plugin math typesets through the host image resource"
    (List.length (List.filter (String.starts_with ~prefix:"logseq-math:") (runtime_urls application root)) = 2);
  check "plugin math does not render raw source text"
    (not (List.mem "E=mc^2" (runtime_texts application root)));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let canvas_reconcile_probe application scheduler =
  let scope = Signal.scope "canvas-reconcile-probe" in
  let context = Lui_ui.context application scope in
  let tree_a =
    probe_canvas
      [ probe_canvas_node "root" 0. "Root"
      ; probe_canvas_node "alpha" 100. "Alpha"
      ; probe_canvas_node "grandchild" 200. "Grandchild"
      ; probe_canvas_node "great" 300. "Great grandchild" ]
  in
  let tree_b =
    probe_canvas
      [ probe_canvas_node "grandchild" 20. "Grandchild updated"
      ; probe_canvas_node "alpha" 120. "Alpha"
      ; probe_canvas_node "new-root" 220. "New root" ]
  in
  let tree_state = Signal.state scheduler tree_a in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree_a)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let canvas_keys () =
    List.filter_map
      (fun node -> Hashtbl.find_opt application.Lui_runtime.runtime_reload_keys node)
      (Lui_runtime.children application root)
  in
  check "probe canvas mounts all initial keys"
    (canvas_keys () = [ "root"; "alpha"; "grandchild"; "great" ]);
  Signal.set tree_state tree_b;
  ignore (Lui_runtime.flush application);
  check "removed canvas keys unmount and reordered survivors keep order"
    (canvas_keys () = [ "grandchild"; "alpha"; "new-root" ]);
  let texts = runtime_texts application root in
  check "surviving canvas key updates lensed text after reindexing"
    (List.mem "Grandchild updated" texts && not (List.mem "Grandchild" texts));
  check "removed canvas text does not remain visible"
    (not (List.mem "Root" texts) && not (List.mem "Great grandchild" texts));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let write_all fd text =
  let payload = Bytes.of_string text in
  let rec loop offset =
    if offset < Bytes.length payload then
      loop (offset + Unix.write fd payload offset (Bytes.length payload - offset))
  in
  loop 0

let progressive_stream_probe () =
  if not (Plugin_stream_transport.available ()) then
    print_endline "progressive stream transport unavailable; probe skipped"
  else begin
    let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Unix.setsockopt listener Unix.SO_REUSEADDR true;
    Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    Unix.listen listener 1;
    let port =
      match Unix.getsockname listener with
      | Unix.ADDR_INET (_, port) -> port
      | _ -> assert false
    in
    let lock = Mutex.create () in
    let changed = Condition.create () in
    let events = ref [] in
    let first_chunk_seen = ref false in
    let second_write_after_first_chunk = ref false in
    let server_error = ref None in
    let record _plugin payload =
      Mutex.lock lock;
      events := payload :: !events;
      (match payload with
       | Json.Object fields ->
           if Json.get "type" payload = Some (Json.String "chunk") then begin
             ignore fields;
             first_chunk_seen := true;
             Condition.broadcast changed
           end
       | _ -> ());
      Mutex.unlock lock
    in
    let server = Thread.create (fun () ->
      try
        let client, _ = Unix.accept listener in
        let buffer = Bytes.create 4096 in
        let request = Buffer.create 256 in
        let rec read_headers () =
          if not (String.length (Buffer.contents request) >= 4
                  && String.sub (Buffer.contents request) (String.length (Buffer.contents request) - 4) 4 = "\r\n\r\n")
          then begin
            let count = Unix.read client buffer 0 (Bytes.length buffer) in
            if count = 0 then failwith "client closed before request headers";
            Buffer.add_substring request (Bytes.unsafe_to_string buffer) 0 count;
            read_headers ()
          end
        in
        read_headers ();
        write_all client
          ("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-Policy: "
           ^ String.make 3000 'a'
           ^ "\r\nConnection: close\r\n\r\n");
        write_all client "alpha";
        Mutex.lock lock;
        while not !first_chunk_seen do Condition.wait changed lock done;
        Mutex.unlock lock;
        second_write_after_first_chunk := true;
        write_all client "beta";
        Unix.close client
      with error ->
        server_error := Some (Printexc.to_string error)) () in
    let previous_emit = !Plugin_network.emit_event in
    Plugin_network.emit_event := record;
    let plugin = success (plugin_id "network-probe") in
    let request =
      { network_url = "http://127.0.0.1:" ^ string_of_int port ^ "/stream"
      ; network_method = "GET"
      ; network_headers = []
      ; network_body = None
      ; network_host = "127.0.0.1"
      }
    in
    let stream_id, start = success (task (Plugin_network.fetch_stream plugin ~allow_private:true request)) in
    ignore stream_id;
    start ();
    let done_seen () =
      Mutex.lock lock;
      let seen =
        List.exists
          (function
            | Json.Object _ as payload -> Json.get "type" payload = Some (Json.String "done")
            | _ -> false)
          !events
      in
      Mutex.unlock lock;
      seen
    in
    spin done_seen;
    Thread.join server;
    Unix.close listener;
    Plugin_network.emit_event := previous_emit;
    (match !server_error with
     | None -> ()
     | Some error -> failwith ("stream server: " ^ error));
    Mutex.lock lock;
    let ordered = List.rev !events in
    Mutex.unlock lock;
    let types =
      List.filter_map
        (function
          | Json.Object _ as payload -> (
              match Json.get "type" payload with
              | Some (Json.String kind) -> Some kind
              | _ -> None)
          | _ -> None)
        ordered
    in
    let chunks =
      List.filter_map
        (function
          | Json.Object _ as payload -> (
              match Json.get "chunk" payload with
              | Some (Json.String chunk) -> Some chunk
              | _ -> None)
          | _ -> None)
        ordered
    in
    check "progressive stream wrote second part only after first chunk event"
      !second_write_after_first_chunk;
    check "progressive stream event order"
      (match types with
       | "response" :: rest ->
           let chunk_count = List.length (List.filter (( = ) "chunk") rest) in
           chunk_count >= 2 && List.exists (( = ) "done") rest
       | _ -> false);
    check "progressive stream preserves chunk order" (String.concat "" chunks = "alphabeta");
    let response_headers =
      List.find_map
        (function
          | Json.Object _ as payload ->
              if Json.get "type" payload = Some (Json.String "response") then Json.get "headers" payload
              else None
          | _ -> None)
        ordered
    in
    check "oversized response headers are omitted without failing the stream"
      (match response_headers with
       | Some headers ->
           Json.get "content-type" headers = Some (Json.String "text/plain")
           && Json.get "x-policy" headers = None
       | None -> false)
  end

(* A native web view can deliver navigation after its graph has gone away.
   Exercise both sides of the model/layout handoff with a reused leaf ID. *)
let browser_commit_probe scheduler =
  let module L = Layout_model in
  let saved_repo = !Runtime.current_repo and saved_state = !Layout_state.st_ref in
  let make repo path =
    let layout = L.of_page (L.Browser ("https://example.org/" ^ path)) in
    let st = { Layout_state.layout = Signal.state scheduler layout;
      preview = Signal.state scheduler None; canvas_width = Signal.state scheduler 0;
      canvas_height = Signal.state scheduler 0;
      gen = Signal.state scheduler 0; repo = Some repo; last_synced_route = None;
      enabled = true; restore_pending = false; persisted_layout = layout } in
    Layout_state.flush_persist st;
    st in
  let a = make "a" "one" and b = make "b" "two" in
  let leaf = (L.active a.persisted_layout).focus in
  check "browser probe reuses leaf" (leaf = (L.active b.persisted_layout).focus);
  let snapshot st =
    let key = "ls-layout-state-v2-" ^ Option.get st.Layout_state.repo in
    Runtime.signal_get st.layout, Option.get (Ui_services.storage_get key) in
  let before_a = snapshot a and before_b = snapshot b in
  Runtime.current_repo := Some "b";
  List.iter (fun st ->
    Layout_state.st_ref := Some st;
    Browser_pane.commit_url "a" leaf "https://example.org/stale";
    check "late commit changes neither live nor stored layout"
      (snapshot a = before_a && snapshot b = before_b)) [a; b];
  Browser_pane.commit_url "b" leaf "https://example.org/current";
  let layout, stored = snapshot b in
  check "current commit updates only the owner"
    (layout <> fst before_b && stored <> snd before_b && snapshot a = before_a);
  Layout_state.st_ref := saved_state;
  Runtime.current_repo := saved_repo

let chat_context_probe () =
  let id = "040c13cc-2240-425b-8c71-f204940812ff" in
  let page = "[[" ^ id ^ "]]" in
  let prefix = String.make 8192 'x' ^ " `" ^ page ^ "` " in
  let lookup key = if key = id then Some "Tasks" else None in
  check "native Chats resolves late references outside inline code"
    (Chats_graph.display ~lookup (prefix ^ page) = prefix ^ "[[Tasks]]");
  let module C = Chats_client in
  let module G = Chats_graph in
  let module P = Chats_context in
  let model : C.model = {provider=Anthropic; slug="tiny"; name="Tiny"; window=4096; vision=false; pdf=false} in
  let contains s part = List.exists (String.starts_with ~prefix:part) (String.split_on_char '\n' s) in
  let calls = ref [] and events = ref [] in
  let worker : C.worker = {provider=Anthropic; pending=None; write=Option.iter (fun cmd ->
    calls := cmd :: !calls)} in
  Hashtbl.add C.workers Anthropic worker;
  let call () = List.hd !calls in
  let request () = Option.get worker.pending in
  let input () = C.field "input" (call ()) |> Js.Json.decodeArray |> Option.get |> Array.to_list
      |> List.map (C.str "content") in
  let reply id text =
    C.handle worker (Some (C.obj ["id", C.number id; "type", Js.Json.string "complete";
                                  "text", Js.Json.string text])) in
  let complete text = reply (request ()).id text in
  let t = P.create () in
  P.bind t model;
  let pair i =
    let body prefix = prefix ^ string_of_int i ^ " " ^ String.make 312 'x' in
    [{G.role=User; text=body "question"}; {G.role=Assistant; text=body "answer"}] in
  let history = List.init 10 pair |> List.concat in
  let send history =
    let run = Result.get_ok (P.prepare t ~model ~history ~grant:None ~files:[]
      [{G.role=User; text="Live instructions"}]) in
    run (fun event -> events := event :: !events) in
  P.prefetch t model history;
  let first = request () in
  check "background compaction is tool-free and stays off the transcript"
    (first.background && Js.Json.decodeArray (C.field "tools" (call ())) = Some [||] &&
     Js.Json.decodeArray (C.field "files" (call ())) = Some [||] && !events = []);
  let cancel = send history in
  check "a foreground request preempts background work"
    ((request ()).id <> first.id && C.str "type" (List.nth !calls 1) = "cancel" &&
     List.length (input ()) = 21);
  reply first.id "Stale";
  check "late summary cannot replace a live request" (t.covered = 0 && !events = []);
  cancel ();
  P.prefetch t model history;
  complete "Original decisions";
  let covered = t.covered in
  check "summary replaces complete old pairs only" (covered > 0 && covered mod 2 = 0 &&
    List.drop 1 (P.project t history) = List.drop covered history && List.length history = 20);
  let more = history @ List.concat (List.init 12 (fun i -> pair (i+10))) in
  let cancel = send more in
  let prompt = List.hd (input ()) in
  check "incremental summary uses the previous summary and excludes live input"
    (contains prompt "Original decisions" && not (contains prompt "question0 ") &&
     not (contains prompt "Live instructions") && !events = []);
  complete "Updated decisions";
  if t.covered = covered then complete "Updated decisions";
  check "only the actual request sees the summary, recent messages and current prompt"
    (t.covered > covered && List.hd (List.rev (input ())) = "Live instructions" &&
     contains (List.hd (input ())) "Updated decisions" &&
     List.nth (List.rev (input ())) 1 = (List.hd (List.rev more)).text && !events = []);
  cancel ();
  P.bind t {model with slug="other"};
  check "a model change drops the old summary" (P.project t history = history);
  let cancel = send more in
  let reject reason =
    C.handle worker (Some (C.obj ["id",C.number (request ()).id; "type", Js.Json.string "error";
                                   "reason",Js.Json.string reason])) in
  reject "network";
  check "a failed blocking summary never advances history"
    (t.covered = 0 && worker.pending = None && !events = [C.Error "network"]);
  cancel ();
  events := [];
  let run = Result.get_ok (P.prepare t ~model ~history ~grant:None ~files:[]
    [{G.role=User; text="New prompt"}]) in
  let cancel = run (fun event -> events := event :: !events) in
  check "large cloud turns request a token count before inference"
    (Js.Json.decodeNumber (C.field "countLimit" (call ())) = Some (float (P.budget model)));
  reject "context-overflow";
  check "token overflow triggers compaction before retrying" (contains (List.hd (input ())) "User: question0");
  complete "Summary";
  check "the retry is counted even if the estimate has fallen below the threshold"
    (Js.Json.decodeNumber (C.field "countLimit" (call ())) = Some (float (P.budget model)));
  reject "context-overflow";
  check "repeated provider overflow stops without replaying the turn"
    (worker.pending = None && !events = [C.Error "large"]);
  cancel ();
  P.reset t;
  P.bind t model;
  let long_pair = [{G.role=User; text="Old"}; {role=Assistant; text=String.make 6400 'a'}] in
  P.prefetch t model long_pair;
  complete (String.make 750 's');
  let covered = t.covered in
  let follow_up = String.make 8184 'x' in
  let prepared = P.prepare t ~model ~history:long_pair ~grant:None ~files:[]
    [{G.role=User; text=follow_up}] in
  check "a fully summarized thread can shrink its cached summary" (covered = 2 && Result.is_ok prepared);
  let cancel = Result.get_ok prepared (fun event -> events := event :: !events) in
  check "a shorter summary uses only the previous summary"
    (contains (List.hd (input ())) (String.make 750 's') &&
     not (contains (List.hd (input ())) "User: Old"));
  complete "Shorter";
  check "shortening preserves coverage and sends the current question"
    (t.covered = covered && contains (List.hd (input ())) "Shorter" && List.nth (input ()) 1 = follow_up);
  cancel ();
  P.reset t;
  let draft = String.make 9200 'x' in
  let run = Result.get_ok (P.prepare t ~model ~history:[] ~grant:None ~files:[]
    [{G.role=User; text=draft}]) in
  let cancel = run (fun event -> events := event :: !events) in
  check "an estimated overflow reaches provider counting with the original draft"
    (input () = [draft] && Js.Json.decodeNumber (C.field "countLimit" (call ())) = Some (float (P.budget model)));
  reject "context-overflow";
  check "an oversized current question cannot trigger an empty summary" (worker.pending = None);
  cancel ();
  P.reset t;
  Hashtbl.remove C.workers Anthropic

let chat_save_probe () =
  let open Lui_protocol in
  let turn = Chats_graph.turn None "Follow up" "Saved reply" in
  let saved : Chats_pane.conversation_state =
    { (Chats_pane.empty_conversation ()) with
      outgoing=Some {Chats_draft.empty with text=turn.question};
      save=Some (turn, Js.Promise.reject (Failure "write failed")) } in
  let refresh = Runtime.hooks.refresh_after_ops and models = !Chats_client.models in
  let flush = !Runtime.app_flush and source = !Runtime.model_source in
  let gate, release, _ = Ui_task.pending () and committed = ref false in
  let mount () =
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let app = Lui_app.create_with_extensions backend (Lui_extension.registry ()) !model
      (fun m () -> m) (fun _ ms _ ->
        Runtime.model_source := Some ms;
        Lui_elements.scoped (fun ctx ->
          Dialogs_state.ensure ctx;
          Chats_pane.view ~frame:(fun _ body -> body) 42 ())) in
    Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
    ignore (Lui_app.start app);
    Runtime.flush_now ();
    app, store in
  let fixture = {Chats_client.slug="fixture"; name="Fixture"; provider=ChatGPT; vision=true; pdf=true; window=128000} in
  saved.model <- Some fixture;
  Chats_client.models := [fixture];
  Hashtbl.add Chats_pane.conversations (repo,42) saved;
  Runtime.hooks.refresh_after_ops <- (fun () -> committed := true; gate);
  let app, store = mount () in
  Chats_client.models := [];
  Chats_client.notify ();
  Runtime.flush_now ();
  check "a disconnected provider cannot hide local save recovery"
    (Option.is_some (Lui_store.find_identifier store "chats-42-retry") &&
     Option.is_some (Lui_store.find_identifier store "chats-42-discard"));
  let retry = Option.get (Lui_store.find_identifier store "chats-42-retry") in
  ignore (Lui_app.dispatch_event app (Press retry));
  Runtime.flush_now ();
  spin (fun () -> !committed);
  ignore (Lui_app.dispose app);
  let next, store = mount () in
  release ();
  Host.drain ();
  Runtime.flush_now ();
  check "remounted chat settles the committed turn"
    (Lui_store.find_identifier store "chats-42-retry" = None &&
     Option.is_some (Lui_store.find_identifier store "chats-42-copy"));
  ignore (Lui_app.dispose next);
  check "next prompt uses the committed thread"
    (saved.thread = Some turn.thread && saved.messages = promise (Chats_graph.messages repo turn.thread));
  let module C = Chats_client in
  let sent = ref [] and cancelled = ref [] in
  let worker : C.worker = { provider=ChatGPT; write=(fun command -> Option.iter (fun data ->
    match C.str "type" data with
    | "ask" -> sent := data :: !sent
    | "cancel" -> cancelled := C.field "id" data :: !cancelled
    | _ -> ()) command); pending=None } in
  Hashtbl.add C.workers ChatGPT worker;
  let writes = ref 0 in
  Runtime.hooks.refresh_after_ops <- (fun () -> incr writes; Ui_task.resolve ());
  C.models := [fixture];
  saved.model <- Some fixture;
  saved.editor <- {Chats_draft.empty with text="Next question"};
  let app, store = mount () in
  let press suffix =
    let button = Option.get (Lui_store.find_identifier store ("chats-42-" ^ suffix)) in
    ignore (Lui_app.dispatch_event app (Press button));
    Runtime.flush_now () in
  let draft = Option.get (Lui_store.find_identifier store "chats-42-draft") in
  let type_text text =
    ignore (Lui_app.dispatch_event app (TextChanged (draft, text)));
    Runtime.flush_now () in
  let enter () =
    ignore (Lui_app.dispatch_event app (Submit draft));
    Runtime.flush_now () in
  let value () = Lui_store.string_prop store draft "text" in
  let complete answer =
    let request = Option.get worker.pending in
    C.handle worker (Some (C.obj ["id", C.number request.id; "type", Js.Json.string "complete";
                                  "text", Js.Json.string answer]));
    Runtime.flush_now () in
  let previous = saved.messages in
  let read () = promise (Chats_graph.messages repo turn.thread) in
  let emit event =
    (Option.get worker.pending).receive event;
    Runtime.flush_now () in
  press "send";
  emit (C.Delta "Streaming");
  let visible = ref false in
  Lui_store.iter_preorder store (fun id ->
    if Lui_store.string_prop store id "text" = Some "Streaming" then visible := true);
  check "the first delta renders before completion" !visible;
  check "preview does not write message blocks" (read () = previous && !writes = 0);
  press "stop";
  check "cancel discards streamed output" (read () = previous && !writes = 0);
  check "stopping returns the interrupted question" (value () = Some "Next question");
  enter ();
  emit (C.Delta "First ");
  emit (C.Delta "second");
  check "multiple deltas stay in memory" (read () = previous && !writes = 0);
  let original = C.field "id" (List.hd !sent) in
  type_text "Follow up";
  enter ();
  let prompt () =
    let input = C.field "input" (List.hd !sent) |> Js.Json.decodeArray |> Option.get in
    C.str "content" input.(Array.length input - 1) in
  check "Enter cancels and immediately resends the combined question"
    (List.hd !cancelled = original && List.length !sent = 3 &&
     prompt () = "Next question\n\nFollow up" && value () = Some "" && !writes = 0);
  C.handle worker (Some (C.obj ["id",original; "type",Js.Json.string "complete";
                                "text",Js.Json.string "Late reply"]));
  check "completion from a cancelled request is ignored"
    (worker.pending <> None && read () = previous && !writes = 0);
  type_text "One more detail";
  press "steer";
  let question = "Next question\n\nFollow up\n\nOne more detail" in
  check "Steer immediately replaces the active request again"
    (List.length !sent = 4 && List.length !cancelled = 3 && prompt () = question);
  type_text "Another draft";
  let write_gate, release_write, _ = Ui_task.pending () in
  Runtime.hooks.refresh_after_ops <- (fun () -> incr writes; write_gate);
  complete "Final answer";
  spin (fun () -> !writes > 0);
  check "only the combined question and final answer are committed once"
    (read () = previous @ [{Chats_graph.role=User; text=question};
                           {Chats_graph.role=Assistant; text="Final answer"}] && !writes = 1);
  enter ();
  check "saving cannot interrupt the graph write or schedule a follow-up"
    (worker.pending = None && value () = Some "Another draft" && List.length !sent = 4);
  release_write ();
  spin (fun () -> Option.is_some (Lui_store.find_identifier store "chats-42-send"));
  Runtime.flush_now ();
  check "saving preserves the new draft without sending it"
    (value () = Some "Another draft" && worker.pending = None && List.length !sent = 4);
  enter ();
  type_text "Keep this draft";
  press "stop";
  check "stopping preserves both drafts"
    (value () = Some "Keep this draft" && worker.pending = None &&
     Option.is_some (Lui_store.find_identifier store "chats-42-edit-held-0"));
  press "edit-held-0";
  check "the interrupted question can be restored" (value () = Some "Another draft");
  ignore (Lui_app.dispose app);
  Hashtbl.remove C.workers ChatGPT;
  C.models := [];
  saved.model <- None;
  let second, store = mount () in
  C.models := [fixture];
  C.notify ();
  Runtime.flush_now ();
  let signin = Option.get (Lui_store.find_identifier store "chats-42-signin") in
  let commands = ref [] in
  Hashtbl.add C.workers ChatGPT {worker with write=(fun v -> commands := v :: !commands); pending=None};
  ignore (Lui_app.dispatch_event second (Press signin));
  Runtime.flush_now ();
  check "a second pane can use an existing connection without a second login"
    (!commands = [] && Option.is_some (Lui_store.find_identifier store "chats-42-draft"));
  let file = Filename.temp_file ~temp_dir:(Sys.getenv "HOME") "clipboard" ".md" in
  Out_channel.with_open_bin file (fun out -> output_string out "Trip notes");
  let opened = ref false in
  let open_file path = opened := true; Some (open_in_bin path) in
  Chats_host.confirm_paths 42 ~open_file [file];
  Runtime.flush_now ();
  check "pasted paths wait for confirmation" (not !opened);
  Dialogs_state.close_confirm ();
  Runtime.flush_now ();
  check "dismissed clipboard paths stay unread" (not !opened);
  Chats_host.confirm_paths 42 ~open_file [file];
  Runtime.flush_now ();
  Dialogs_state.confirm ();
  Host.drain ();
  Runtime.flush_now ();
  check "confirmed clipboard paths attach once" (!opened &&
    Option.is_some (Lui_store.find_identifier store "chats-42-remove-0"));
  Sys.remove file;
  ignore (Lui_app.dispose second);
  Hashtbl.remove C.workers ChatGPT;
  Hashtbl.remove Chats_pane.conversations (repo,42);
  Runtime.hooks.refresh_after_ops <- refresh;
  Runtime.app_flush := flush;
  Runtime.model_source := source;
  Chats_client.models := models

let chat_preview_probe () =
  let module D = Chats_draft in
  let prefix = String.make (32 * 1024 - 7) 'x' in
  check "short text pastes inline and 32 KiB becomes a UTF-8 attachment"
    (D.pasted (prefix ^ "123456") = None &&
     Option.map (fun (f:Ui_services.file) -> f.file_size)
       (D.pasted (prefix ^ {js|中😀|js})) = Some 32768.);
  check "native chat brackets preserve Unicode on both sides"
    (Chats_picker.mention ~before:{js|中[😀|js} Closed {js|中[[page😀|js}
     = Some (Mention {prefix={js|中|js}; suffix={js|😀|js}}, "page"));
  check "Chat history preserves Unicode text and provider separators"
    (Chats_graph.strip (Chats_graph.prefix "Claude") {js|Claude · 中😀|js} = Some {js|中😀|js});
  check "Chat drafts trim Unicode spaces without changing emoji"
    (Ui_unicode.trim_js_whitespace {js|　👩‍💻 |js} = {js|👩‍💻|js});
  check "Truncating a chat label keeps graphemes intact"
    (Ui_unicode.truncate_utf16 ~preserve_graphemes:true {js|a👩‍💻中|js} (Ui_unicode.utf16_budget 3) = "a");
  let module S = Chats_stream in
  let stream = S.create () in
  check "publish the first text delta immediately" (S.append stream "Hello");
  ignore (S.snapshot stream);
  check "coalesce a burst of short deltas" (not (S.append stream " world"));
  check "the next preview includes every delta" (S.snapshot stream = ["Hello world"]);
  S.reset stream;
  let previous = ref [] and parsed = ref 0 in
  let publish () =
    let chunks = S.snapshot stream in
    List.iteri (fun i text ->
      if List.nth_opt !previous i <> Some text then parsed := !parsed + String.length text) chunks;
    previous := chunks in
  let delta = String.make 62 'a' ^ "\n\n" in
  for _ = 1 to 2048 do if S.append stream delta then publish () done;
  publish ();
  let answer = String.concat "" (List.init 2048 (fun _ -> delta)) in
  check "stream preserves all Markdown" (String.concat "" !previous = answer);
  check "stable paragraphs are not reparsed" (!parsed < 24 * String.length answer);
  S.reset stream;
  let fence = "```ocaml\n" ^ String.make 3000 'x' ^ "\n\nlet x = 1" in
  ignore (S.append stream fence);
  check "unfinished code fence stays together" (S.snapshot stream = [fence]);
  S.reset stream;
  check "stream reset removes all preview chunks" (S.snapshot stream = []);
  let turn = Chats_graph.turn None "Question" "Completed **answer**" in
  let interrupted =
    try promise (Chats_graph.save repo ~current:(fun () -> false) turn); false
    with Failure message -> message = "Chat pane closed" in
  check "unmount interrupts the save before commit" interrupted;
  for _ = 1 to 2 do promise (Chats_graph.save repo ~current:(fun () -> true) turn) done;
  check "replaying a recovered save writes one pair of message blocks"
    (promise (Chats_graph.messages repo turn.thread) =
       [{Chats_graph.role=User; text=turn.question}; {Chats_graph.role=Assistant; text=turn.answer}]);
  List.iter (fun question ->
    let item = Chats_graph.turn None question "Reply" in
    promise (Chats_graph.save repo ~current:(fun () -> true) item)) ["second"; "third"; "fourth"];
  check "new chat threads precede older threads"
    (promise (Chats_graph.history repo) |> List.take 3
     |> List.map (fun (t : Chats_graph.thread) -> t.title) = ["fourth"; "third"; "second"])

let run path =
  check "owned graph root" (Sys.file_exists
    (Filename.concat (Sys.getenv "LOGSEQ_ROOT_DIR") ".quickjs-sdk-probe"));
  let owner = Thread.id (Thread.self ()) in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () -> check "owner thread" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ()) ~dom:Ui_dom_native.ops
    ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> !model);
  let worker = Worker_client.create () in
  Runtime.worker := Some worker;
  let invoke name args = promise (Worker_client.invoke worker name args) in
  ignore (invoke "thread-api/create-or-open-db" [
    Wire.String repo;
    Wire.Map [Wire.kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"]]);
  model := {Model.initial with repo=Some repo};
  let scheduler = Signal.scheduler () in
  let backend = {Lui_protocol.backend_profile=Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost;
    apply_batch=(fun _ -> true)} in
  let application = Lui_runtime.create scheduler backend in
  Runtime.app_flush := (fun () -> ignore (Lui_runtime.flush application));
  Runtime.schedule_flush := (fun callback -> callback ());
  chat_preview_probe ();
  chat_context_probe ();
  chat_save_probe ();
  browser_commit_probe scheduler;
  canvas_reconcile_probe application scheduler;
  plugin_viewport_probe application scheduler;
  wheel_registration_probe application scheduler;
  wheel_delivery_probe application scheduler;
  wheel_zoom_probe application scheduler;
  math_render_probe application scheduler;
  (match Plugin_protocol.surface_descriptor
      (Json.Object ["key", Json.String "main"; "title", Json.String "Probe";
        "kind", Json.String "popup"; "chrome", Json.String "frameless"]) with
   | Ok descriptor ->
       check "frameless surface descriptor"
         (Plugin_protocol.surface_chrome_of descriptor = Plugin_protocol.Frameless)
   | Error _ -> failwith "frameless surface descriptor rejected");
  (match Plugin_protocol.surface_descriptor
      (Json.Object ["key", Json.String "main"; "title", Json.String "Probe";
        "kind", Json.String "popup"; "chrome", Json.String "bare"]) with
   | Error _ -> check "invalid surface chrome rejected" true
   | Ok _ -> failwith "invalid surface chrome accepted");
  let module L = Workspace_sdk.Layout in
  let sections = Workspace_sdk.Sidebar.content in
  let tabs () = L.tabs ~count:6 ~active:3 ~width:(Some 800) ~previous:0 in
  let split () = L.arrange ~width:800 [0.5; 0.5] in
  let canvas () = L.canvas ~tiled:false ~tool:false in
  let initial_workspace = tabs (), split (), canvas (), sections () in
  let id = success (plugin_id "ui-probe") in
  let source = source path in
  (* Graph_write because the fixture exercises journal navigation, which
     can materialize the target page — the broker gates it as a write. *)
  let grants = [Editor_read; Editor_command; Graph_read; Graph_write; Db_query; Plugin_protocol.Network { network_domains = ["*"]; network_private = true }] in
  Plugin_broker.chrome_wired := true;
  let runner = task (Plugin_host.load_command_plugin ~renderers:[":linkpreview"] ~id ~grants ~source) |> success in
  check "installed layout overrides the cached canvas and tab geometry"
    (canvas () = `Panes && (tabs ()).first = 3 && (tabs ()).limit = 133 &&
     split () = [0,400; 405,400]);
  let custom_sidebar () = sections () = `Surface "ui-probe/reading" in
  check "sidebar is bound to its owning plugin" (custom_sidebar ());
  let sidebar_plugin code =
    let source = "export async function run(host) { " ^ code ^ " return []; }" in
    task (Plugin_host.load_command_plugin ~renderers:[] ~id:(success (plugin_id "sidebar-probe"))
      ~grants:[Editor_command] ~source) in
  let surface = "await host.registerSurface({key:'reading',title:'Reading',kind:'sidebar'});" in
  let projection = "await host.registerWorkspaceProvider('sidebar','compact',() => " ^
    "({header:['graph'],body:['recents','favorites']}));" in
  let alternate = success (sidebar_plugin projection) in
  check "a section provider can replace a custom tree"
    (sections () = `Sections ([`Graph], [`Recents; `Favorites]));
  Plugin_host.unload_command_plugin alternate;
  check "removing the section provider restores the tree" (custom_sidebar ());
  List.iter (fun code ->
    check "failed activation cannot replace the current sidebar"
      (Result.is_error (sidebar_plugin code) && custom_sidebar ()))
    [surface; surface ^ projection; projection ^ surface;
     surface ^ "await host.setUiTree('reading',{type:'bad'});"];
  let overlay body =
    let source = "export async function run(host) { await host.registerWorkspaceProvider(" ^
      "'layout', 'override', req => {" ^ body ^ "}); return []; }" in
    let id = success (plugin_id "override-probe") in
    task (Plugin_host.load_command_plugin ~renderers:[] ~id ~grants:[Editor_command] ~source)
    |> success in
  let second = overlay "return [[0,500],[505,320]];" in
  check "later provider takes precedence" (split () = [0,500; 505,320]);
  Plugin_host.unload_command_plugin second;
  check "unloading restores the previous provider" (split () = [0,400; 405,400]);
  List.iter (fun body ->
    let broken = overlay body in
    check "bad projection restores earlier provider" (split () = [0,400; 405,400]);
    check "failed contribution does not retire other plugin features"
      (Plugin_runner.current broken.Plugin_host.runner && canvas () = `Panes);
    Plugin_host.unload_command_plugin broken)
    ["return [[0,500],[2,320]];"; "return [[0,500]];"; "throw Error('bad layout');";
     "return Promise.resolve([]);"; "while (true) {}"];

  let surfaces = Plugin_host.portable_surfaces () in
  check "six surfaces registered" (List.length surfaces = 6);
  check "only panes are workspace destinations"
    (Plugin_popup_view.destinations () = ["ui-probe/study", "Study"]);
  check "surface registration order"
    (List.map
       (fun surface -> Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor)
       surfaces
     = [ "main"; "growth"; "churn"; "study"; "late-popup"; "reading" ]);
  (* the growth panel re-rendered 40 structurally different trees; hoarding the
     path-keyed callback slots would be ~6500 live entries against a bounded
     table, so the runtime would already have retired with Resource_limit *)
  check "released callback slots stay bounded"
    (Plugin_runner.callback_count runner.Plugin_host.runner < 512);
  let surface = List.hd surfaces in
  check "surface id" (surface.Plugin_host.surface_id = "ui-probe");
  check "surface key" (Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor = "main");
  check "surface title" (Plugin_protocol.surface_title surface.Plugin_host.surface_descriptor = "UI probe");

  let chrome_items = Plugin_host.portable_chrome () in
  check "eight toolbar contributions and one shortcut" (List.length chrome_items = 9);
  let toolbar, overflow = Plugin_host.toolbar_groups () in
  let keys = List.map (fun item -> Plugin_protocol.chrome_key item.Plugin_host.chrome_descriptor) in
  check "toolbar preserves order and caps visible buttons at seven"
    (keys toolbar = ["probe-toolbar"; "tool-2"; "tool-3"; "tool-4"; "tool-5"; "tool-6"; "tool-7"]);
  check "only excess toolbar actions move to the plugin menu" (keys overflow = ["tool-8"]);
  check "visible popup anchors to its own button"
    (Plugin_host.popup_anchor_target "ui-probe" (Some "tool-7") = Some "plugin-toolbar-ui-probe-tool-7");
  check "overflow popup anchors to the plugins button"
    (Plugin_host.popup_anchor_target "ui-probe" (Some "tool-8") = Some "plugin-toolbar-plugins-manager");
  Plugin_host.set_toolbar_limit 0;
  let compact, hidden = Plugin_host.toolbar_groups () in
  check "crowded titlebar retains all plugin actions in the menu"
    (compact = [] && keys hidden = keys toolbar @ keys overflow
     && Plugin_host.popup_anchor_target "ui-probe" None = Some "plugin-toolbar-plugins-manager");
  Plugin_host.set_toolbar_limit 7;
  check "roomier titlebar restores the previous buttons"
    (keys (fst (Plugin_host.toolbar_groups ())) = keys toolbar);
  check "toolbar contribution registered"
    (List.exists (fun descriptor ->
       Plugin_protocol.chrome_key descriptor = "probe-toolbar"
       && Plugin_protocol.chrome_kind_of descriptor = Plugin_protocol.Chrome_toolbar
       && Plugin_protocol.chrome_icon_of descriptor = Some "calendar") chrome_items);
  check "shortcut contribution registered"
    (List.exists (fun descriptor ->
       Plugin_protocol.chrome_key descriptor = "probe-shortcut"
       && Plugin_protocol.chrome_kind_of descriptor = Plugin_protocol.Chrome_shortcut
       && Plugin_protocol.chrome_binding_of descriptor = Some "ctrl+alt+a") chrome_items);

  let tree_of () =
    match (List.hd (Plugin_host.portable_surfaces ())).Plugin_host.surface_tree with
    | Some node -> node
    | None -> failwith "surface has no tree" in
  let children_of node =
    match node with
    | Plugin_ui.Column column -> column.children
    | _ -> failwith "root is not a column" in
  let surface_of key =
    match List.find_opt
            (fun surface ->
               Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor = key)
            (Plugin_host.portable_surfaces ()) with
    | Some surface -> surface
    | None -> failwith ("missing surface " ^ key) in
  let surface_text surface =
    match surface.Plugin_host.surface_tree with
    | Some node -> find_text node
    | None -> None in

  (* the trailing event field reflects host-fired change events, which
     are timing-dependent in the probe harness — strip it for stable
     assertions; activation completing at all proves the three
     subscriptions registered *)
  let strip_event text =
    match String.rindex_opt text ' ' with
    | None -> text
    | Some _ -> (
        match String.split_on_char ' ' text with
        | parts when List.length parts > 1 -> (
            let last = List.nth parts (List.length parts - 1) in
            if String.length last >= 6 && String.sub last 0 6 = "event:"
            then String.concat " " (List.filteri (fun i _ -> i < List.length parts - 1) parts)
            else text)
        | _ -> text)
  in
  let text_is expected node =
    match find_text node with
    | Some actual -> strip_event actual = expected
    | None -> false
  in
  check "input echo reconciliation keeps newest-first pending order"
    (Plugin_surface_view.keep_newer_input_echo "a" ["c"; "b"; "a"] = Some ["c"; "b"]);
  check "input echo mismatch is an authoritative reset"
    (Plugin_surface_view.keep_newer_input_echo "x" ["c"; "b"; "a"] = None);
  let initial = tree_of () in
  check "initial tree renders count zero" (text_is "count:0 text: enabled:true label:def" initial);
  let children = children_of initial in
  check "eight root children" (Array.length children = 8);
  check "canvas measurement contract decoded"
    (match children.(6) with
     | Plugin_ui.Canvas canvas ->
         (not canvas.pan_enabled) && Option.is_some canvas.on_measure
         && Array.length canvas.children = 1
         && (match canvas.children.(0) with
             | Plugin_ui.Canvas_node positioned ->
                 positioned.key = "measured" && positioned.measure
             | Plugin_ui.Canvas_path _ -> false)
     | _ -> false);
  check "grid child renders seven columns"
    (match children.(4) with
     | Plugin_ui.Grid grid -> grid.columns = 7 && Array.length grid.children = 7
     | _ -> false);
  let press_slot, input_slot, toggle_slot, nav_slot =
    match children.(1), children.(2), children.(3), children.(5) with
    | Plugin_ui.Button button, Plugin_ui.Text_input input, Plugin_ui.Checkbox checkbox, Plugin_ui.Button nav ->
        button.on_press, input.on_change, checkbox.on_toggle, nav.on_press
    | _ -> failwith "unexpected child kinds" in

  let services, reads, writes = Plugin_read_services.capture_editor ~id in
  let invoke key slot args =
    let descriptor = (surface_of key).Plugin_host.surface_descriptor in
    let slot, args = Plugin_protocol.surface_event descriptor ~slot ~args in
    Plugin_host.invoke_surface_event ~writes ~id:"ui-probe" ~slot ~args services reads in
  let fire ?(key = "main") slot args =
    match task (invoke key slot args) with
    | Ok _ -> ()
    | Error error -> failwith ("event: " ^ error_name error) in

  let sidebar_children () =
    children_of (Option.get (surface_of "reading").Plugin_host.surface_tree) in
  let review_slot = match (sidebar_children ()).(1) with
    | Plugin_ui.Button b -> b.on_press
    | _ -> failwith "missing sidebar button" in
  fire ~key:"reading" review_slot Json.Null;
  check "sidebar event publishes a new tree"
    (text_is "Reviews: 1" (sidebar_children ()).(0));
  fire press_slot Json.Null;
  check "button press increments" (text_is "count:1 text: enabled:true label:def" (tree_of ()));

  fire input_slot (Json.Object ["value", Json.String "hi"]);
  check "sidebar reacts to values shared with a popup"
    (text_is "hi" (sidebar_children ()).(2));
  check "input change updates text" (text_is "count:1 text:hi enabled:true label:def" (tree_of ()));

  fire toggle_slot Json.Null;
  check "checkbox toggle adds ten and updates settings" (text_is "count:11 text:hi enabled:false label:set" (tree_of ()));

  let navigated = ref [] in
  Plugin_broker.host_info_hook :=
    Some (fun () ->
      Json.Object
        [ "graph", Json.Object ["name", Json.String "testgraph"]
        ; "preferences", Json.Object ["dateFormat", Json.String "yyyy-MM-dd"] ]);
  Plugin_broker.navigation_hook :=
    Some (fun target -> navigated := target :: !navigated);
  fire nav_slot Json.Null;
  check "host info projection round-trips"
    (text_is "count:11 text:g:testgraph enabled:false label:set" (tree_of ()));
  let late_surface = surface_of "late-popup" in
  check "a popup keeps its chrome and size"
    (Plugin_protocol.surface_chrome_of late_surface.Plugin_host.surface_descriptor
        = Plugin_protocol.Frameless
     && Plugin_protocol.surface_width_of late_surface.Plugin_host.surface_descriptor = Some 0.5
     && Plugin_protocol.surface_height_of late_surface.Plugin_host.surface_descriptor = Some 0.5);
  check "a popup binds its view" (surface_text late_surface = Some "first");
  check "journal navigation recorded"
    (!navigated = [Plugin_protocol.Navigate_journal "2026-12-03"]);


  (* pen overlay regression (mark-map device failure): strokes committed
     through pointer-event invocations must ACCUMULATE in the pushed tree —
     starting or completing a new stroke must not drop earlier ones *)
  let pen_paths node =
    match children_of node |> fun ch -> ch.(7) with
    | Plugin_ui.Canvas canvas ->
        List.length (List.filter (fun child -> match child with
          | Plugin_ui.Canvas_path _ -> true
          | Plugin_ui.Canvas_node _ -> false) (Array.to_list canvas.children))
    | _ -> -1 in
  let pen_slot =
    match children_of (tree_of ()) |> fun ch -> ch.(7) with
    | Plugin_ui.Canvas canvas -> (
        match canvas.on_pointer with
        | Some slot -> slot
        | None -> failwith "pen canvas has no on_pointer")
    | _ -> failwith "child 7 is not the pen canvas" in
  check "pen canvas starts empty" (pen_paths (tree_of ()) = 0);
  let pointer phase x y =
    fire pen_slot
      (Json.Object
        [ "type", Json.String phase
        ; "x", Json.Number x
        ; "y", Json.Number y
        ; "deltaX", Json.Number 0.
        ; "deltaY", Json.Number 0. ]) in
  (* stroke one: down, several moves, up — the commit lands on up *)
  pointer "down" 10. 10.;
  pointer "move" 20. 15.;
  pointer "move" 30. 20.;
  pointer "up" 40. 25.;
  spin (fun () -> pen_paths (tree_of ()) = 1);
  check "first stroke committed" (pen_paths (tree_of ()) = 1);
  (* stroke two: the earlier stroke must survive the new stroke's
     in-progress flushes AND its commit *)
  pointer "down" 100. 100.;
  pointer "move" 110. 105.;
  check "first stroke survives second stroke start" (pen_paths (tree_of ()) = 2);
  pointer "move" 120. 110.;
  pointer "up" 130. 115.;
  spin (fun () -> pen_paths (tree_of ()) = 2);
  check "both strokes committed" (pen_paths (tree_of ()) = 2);
  (* ctrl+z through the key-event subscription path pops the last stroke *)
  Plugin_runner.fire_event ~writes runner.Plugin_host.runner Plugin_protocol.Event_key
    ~args:(Json.Object
      [ "key", Json.String "z"
      ; "code", Json.String "KeyZ"
      ; "shift", Json.Bool false
      ; "ctrl", Json.Bool true
      ; "alt", Json.Bool false
      ; "meta", Json.Bool false
      ; "repeat", Json.Bool false ])
    services reads;
  spin (fun () -> pen_paths (tree_of ()) = 1);
  check "ctrl+z undoes the last stroke" (pen_paths (tree_of ()) = 1);
  (* q-close regression (device: runtime died with Unsupported): a surface
     visibility mutation issued from inside an event callback must be
     servicable and the runtime must survive *)
  Plugin_runner.fire_event ~writes runner.Plugin_host.runner Plugin_protocol.Event_key
    ~args:(Json.Object
      [ "key", Json.String "q"
      ; "code", Json.String "KeyQ"
      ; "shift", Json.Bool false
      ; "ctrl", Json.Bool false
      ; "alt", Json.Bool false
      ; "meta", Json.Bool false
      ; "repeat", Json.Bool false ])
    services reads;
  (* events are FIFO: the press behind the q event only completes if the
     q invocation itself did not kill the runtime *)
  fire press_slot Json.Null;
  check "runtime survives event-callback surface mutation"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));
  check "plugin still interactive after q-close mutation"
    (text_is "count:12 text:g:testgraph enabled:false label:set" (tree_of ()));

  (* rapid user-driven events must queue and all land: a burst of presses
     exercises the busy/queued flush path that kills runtimes on device *)
  let burst = List.init 8 (fun _ ->
    observe (invoke "main" press_slot Json.Null)) in
  List.iter (fun pending -> ignore (await pending)) burst;
  spin (fun () -> text_is "count:20 text:g:testgraph enabled:false label:set" (tree_of ()));
  check "burst of rapid presses all land" (text_is "count:20 text:g:testgraph enabled:false label:set" (tree_of ()));

  let invalid =
    task (Plugin_host.invoke_surface_event ~id:"ui-probe" ~slot:99999 ~args:Json.Null services reads) in
  check "unknown slot rejected" (invalid = Error Invalid_request);
  check "plugin survives invalid slot" (text_is "count:20 text:g:testgraph enabled:false label:set" (tree_of ()));

  (* host-side settings write — the plugins manager path: the write must
     land in the session AND deliver the settings-changed event, whose
     handler re-reads settings and re-renders *)
  let find_event_text node =
    match find_text node with
    | None -> "missing"
    | Some text -> text in
  (match Plugin_runner.write_setting runner.Plugin_host.runner "label" (Json.String "host") with
   | Ok _ -> ()
   | Error error -> failwith ("host write: " ^ error_name error));
  (* the first settings edge (from the plugin-side toggle) is already in
     the tree, so presence of the kind proves nothing — wait for the host
     value itself, which can only appear after the event round-trip *)
  let host_value_visible () =
    match find_event_text (tree_of ()) with
    | text -> (
        match String.split_on_char ' ' text with
        | parts -> List.exists (fun part -> part = "label:host") parts) in
  spin host_value_visible;
  check "host-side settings write re-renders with fresh values" (host_value_visible ());
  check "host-side value visible" (text_is "count:20 text:g:testgraph enabled:false label:host" (tree_of ()));

  (* first-open regression shape: the toolbar handler performs an async
     editor read and only then writes view state. The invocation must
     retain its host context through that whole continuation so the final
     tree push is accepted rather than dropped as context-free. The same
     callback fire-and-forgets a surface export, matching the mark-map
     menu; the operation must reach the installed host exporter even
     though the plugin does not await it. *)
  let exported = ref [] in
  let exported_svg = ref [] in
  Plugin_broker.surface_export_png_hook :=
    (fun plugin key filename ->
      let plugin = Plugin_protocol.plugin_id_value plugin in
      Ok (fun () -> exported := (plugin, key, filename) :: !exported));
  Plugin_broker.surface_export_svg_hook :=
    (fun plugin key tree filename ->
      let rec contains_canvas node =
        let open Plugin_ui in
        match node with
        | Canvas _ -> true
        | Button node -> Array.exists contains_canvas node.children
        | Overlay node -> Array.exists contains_canvas node.children
        | Column node -> Array.exists contains_canvas node.children
        | Row node -> Array.exists contains_canvas node.children
        | Grid node -> Array.exists contains_canvas node.children
        | Aligned node -> contains_canvas node.child
        | Hoverable node -> contains_canvas node.child
        | Scroll node -> contains_canvas node.child
        | Drop_target node -> contains_canvas node.target_child
        | Drag_source node -> contains_canvas node.source_child
        | Text _ | Text_input _ | Checkbox _ | Link _ | Image _ | Media _ | Math _ | Circle _
        | Navigation _ | Slider _ | Divider | Spacer _ | Progress _ | Block _ | Rich_text _ -> false
      in
      let has_canvas = contains_canvas tree in
      let plugin = Plugin_protocol.plugin_id_value plugin in
      Ok (fun () -> exported_svg := (plugin, key, filename, has_canvas) :: !exported_svg));
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  Plugin_host.invoke_chrome_toolbar ~id:"ui-probe" ~key:"probe-toolbar";
  spin (fun () -> text_is "count:20 text:opened enabled:false label:host" (tree_of ()));
  check "async chrome read can push the resulting tree"
    (text_is "count:20 text:opened enabled:false label:host" (tree_of ()));
  spin (fun () -> !exported <> [] && !exported_svg <> []);
  check "fire-and-forget surface export reaches host operation"
    (List.mem ("ui-probe", "main", "probe.png") !exported);
  check "fire-and-forget SVG export reaches host operation with declarative tree"
    (List.mem ("ui-probe", "main", "probe.svg", true) !exported_svg);
  check "runtime survives fire-and-forget surface export"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));

  (* ctrl+alt+a is a three-modifier chord. The host keymap folds ctrl into
     mod off macOS (fold_ctrl_to_mod in editor_keys), so the stroke a real
     keydown of this physical chord produces is platform-dependent: macOS
     keeps Control distinct from Command and reports alt+ctrl+a, while
     Linux and Windows report the same chord as alt+mod+a. The plugin
     binding canonicalizes through the same folding, so fire the stroke
     the host keymap would actually emit here. *)
  let chord_stroke =
    if Ui_services.env_is_mac () then "alt+ctrl+a" else "alt+mod+a" in
  check "ctrl+alt+a plugin shortcut chord dispatches"
    (Plugin_host.fire_shortcut_chord chord_stroke);
  spin (fun () -> text_is "count:20 text:shortcut enabled:false label:host" (tree_of ()));
  check "ctrl+alt+a plugin shortcut invokes contribution"
    (text_is "count:20 text:shortcut enabled:false label:host" (tree_of ()));
  spin (fun () -> surface_text (surface_of "late-popup") = Some "second");
  check "a popup re-renders on state write"
    (surface_text (surface_of "late-popup") = Some "second");
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));


  (* portable link-preview primitives: renderer ownership, asynchronous
     macro occurrence delivery/tree storage, debounced link-hover event
     delivery, and network-policy-approved remote images inside macro trees. *)
  check "manifest renderer owns prefixed macro"
    (match Plugin_broker.renderer_owner "renderer" [":linkpreview"; "https://example.com"] with
     | Some owner -> Plugin_protocol.plugin_id_value owner = "ui-probe"
     | None -> false);
  (* The probe drives the renderer hook directly, so it explicitly owns the
     slot lease that mounted editor occurrences normally own. *)
  Plugin_broker.retain_macro_slot id "macro-probe";
  !Plugin_renderer_hooks.fire_macro_hook id ~slot:"macro-probe" ~name:"renderer"
    ~arguments:[":linkpreview"; "https://example.com"] ~block_uuid:"block-probe";
  spin (fun () -> Plugin_broker.macro_tree_for id "macro-probe" <> None);
  check "macro renderer occurrence stores remote-image tree"
    (match Plugin_broker.macro_tree_for id "macro-probe" with
     | Some (Plugin_ui.Row row) ->
         row.width = Some 400 && row.height = Some 80
         && Array.exists (function Plugin_ui.Image image -> image.image_source = "https://example.com/cover.png" | _ -> false) row.children
     | _ -> false);

  let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt listener Unix.SO_REUSEADDR true;
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 1;
  let port =
    match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> assert false
  in
  let server_error = ref None in
  let server = Thread.create (fun () ->
    try
      let client, _ = Unix.accept listener in
      let buffer = Bytes.create 4096 in
      ignore (Unix.read client buffer 0 (Bytes.length buffer));
      let body = "<html><head><title>probe</title></head><body>ok</body></html>" in
      write_all client
        (Printf.sprintf "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
           (String.length body) body);
      Unix.close client
    with error -> server_error := Some (Printexc.to_string error)) () in
  let hover_url = "http://127.0.0.1:" ^ string_of_int port ^ "/page" in
  !Plugin_renderer_hooks.fire_link_hover_hook
    (Json.Object
       [ "phase", Json.String "enter"
       ; "url", Json.String hover_url
       ; "text", Json.String "example"
       ; "rect", Json.Object ["x", Json.Number 10.; "y", Json.Number 20.; "width", Json.Number 100.; "height", Json.Number 20.] ]);
  let contains needle text =
    let n = String.length needle and len = String.length text in
    let rec scan i =
      i + n <= len
      && (String.sub text i n = needle || scan (i + 1))
    in
    scan 0
  in
  spin (fun () ->
    match find_text (tree_of ()) with
    | Some text -> contains (":status:200:text/html") text
    | None -> false);
  check "non-streaming network fetch resolves into the hover invocation" true;
  Thread.join server;
  Unix.close listener;
  (match !server_error with
   | None -> ()
   | Some error -> failwith ("network probe server: " ^ error));

  (* Adding 256 buttons must stay within a single invocation's host call budget. *)
  let churn_node () =
    match (surface_of "churn").Plugin_host.surface_tree with
    | Some node -> node
    | None -> failwith "churn surface has no tree" in
  let churn_slot =
    match churn_node () with
    | Plugin_ui.Column column -> (
        match column.children.(0) with
        | Plugin_ui.Button button -> button.on_press
        | _ -> failwith "churn header is not a button")
    | _ -> failwith "churn root is not a column" in
  let churn_children () =
    match churn_node () with
    | Plugin_ui.Column column -> Array.length column.children
    | _ -> -1 in
  let callbacks_before = Plugin_runner.callback_count runner.Plugin_host.runner in
  fire ~key:"churn" churn_slot Json.Null;
  check "flat layout has header plus 256 controls" (churn_children () = 257);
  check "first layout switch keeps the runtime open"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));
  check "flat layout uses one dispatcher"
    (Plugin_runner.callback_count runner.Plugin_host.runner = callbacks_before);
  fire ~key:"churn" churn_slot Json.Null;
  check "nested layout wraps the controls" (churn_children () = 2);
  check "second layout switch keeps the runtime open"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));
  check "nested layout keeps the dispatcher"
    (Plugin_runner.callback_count runner.Plugin_host.runner = callbacks_before);
  fire ~key:"churn" churn_slot Json.Null;
  check "bare layout restored" (churn_children () = 1);
  check "obsolete layout slots reclaimed"
    (Plugin_runner.callback_count runner.Plugin_host.runner <= callbacks_before);

  Plugin_host.unload_command_plugin runner;
  check "unloading restores all built-in projections"
    ((tabs (), split (), canvas (), sections ()) = initial_workspace);
  check "unload removes surfaces" (Plugin_host.portable_surfaces () = []);

  (* A runnable invocation that spans more than one QuickJS poll slice must
     hand control back to the native mailbox between slices. Each slice is a
     32-job poll; this activation chains 96 microtasks, so it needs three.
     Rescheduling within the current drain would let one Host.drain finish it
     all and starve the native pump's frame flush. *)
  let slice_id = success (plugin_id "runner-slice-probe") in
  let slice_source =
    {|export function run() {
        let chain = Promise.resolve();
        for (let i = 0; i < 96; i++) chain = chain.then(() => {});
        return chain.then(() => []);
      }|} in
  let loading =
    observe (Plugin_host.load_command_plugin ~renderers:[] ~id:slice_id
      ~grants:[Editor_command] ~source:slice_source) in
  Host.drain ();
  check "multi-slice activation yields the mailbox between slices" (Option.is_none !loading);
  (match await loading with
   | Ok plugin -> Plugin_host.unload_command_plugin plugin
   | Error error -> failwith ("slice probe load: " ^ error_name error));

  progressive_stream_probe ();
  print_endline "ui probe ok"

let () = run Sys.argv.(1)
