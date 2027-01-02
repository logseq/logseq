module U = Unicode_samples

let check message condition = if not condition then failwith message

let () =
  let call () = Js.Promise.resolve (Js.Json.JString "ready") in
  let timed_out = Native_api_runtime.call_on_main ~timeout_seconds:0.01 call in
  check "API requests time out even when the host mailbox is stalled"
    (timed_out = Error "desktop API invocation timed out");
  Host.drain ();
  let reply = Atomic.make None in
  let thread = Thread.create (fun () ->
    Atomic.set reply (Some (Native_api_runtime.call_on_main ~timeout_seconds:2. call))) () in
  while Atomic.get reply = None do
    Host.drain ();
    Thread.delay 0.001
  done;
  Thread.join thread;
  check "Late API completions leave the next request intact"
    (Atomic.get reply = Some (Ok (Js.Json.JString "ready")))

let math_layout tex =
  match Native_katex.layout ~tex ~display:true with
  | Ok layout -> layout
  | Error message -> failwith message

let () =
  let first = math_layout "x_{1001}" in
  let second = math_layout "x_{1002}" in
  for i = 1003 to 1257 do ignore (math_layout (Printf.sprintf "x_{%d}" i)) done;
  check "One layout beyond capacity evicts only the oldest formula"
    (second == math_layout "x_{1002}" && first != math_layout "x_{1001}")

let () =
  let single = math_layout "\\text{👩}" in
  let joined = math_layout ("\\text{" ^ U.woman_technologist ^ "}") in
  check "Native math should reserve one visible cell per fallback grapheme"
    (joined.width > 0. && joined.height > 0. && joined.width = single.width
     && (math_layout ("\\text{" ^ U.woman_technologist ^ U.yosh ^ "}")).width > joined.width)

let () =
  let hit ?x_in_glyph tex glyph =
    let layout = math_layout tex in
    let item = List.find_map (function
      | Native_katex.Text item when item.text = glyph -> Some item
      | _ -> None) layout.items |> Option.get in
    let normalize value extent =
      (value *. Native_katex.raster_unit () +. Native_katex.raster_pad)
        /. Native_katex.raster_extent extent
    in
    let x = normalize (item.x +. Option.value x_in_glyph ~default:(item.advance /. 2.))
      layout.width in
    let y = normalize (layout.height -. item.y -. (item.ascent -. item.descent) /. 2.)
      (layout.height +. layout.depth) in
    Native_katex.source_offset_at layout ~x ~y
  in
  let tex = "\\frac{x}{y}" in
  let source = "😀 **$$" ^ tex ^ "$$** and $z$" in
  let offset = hit tex "y" in
  let repeated = "A $x+y$ gap $x+y$ end" in
  let repeated_hit ~occurrence ~offset =
    Edit_runs.math_caret ~block:false ~read_source:repeated repeated
      {tex = "x+y"; display = false; occurrence; count = 2; offset} in
  check "Native math clicks should map to the glyph's exact source byte position"
    (hit tex "x" = Some 6 && offset = Some 9
     && Option.bind offset (fun offset ->
         Edit_runs.math_caret ~block:false ~read_source:source source
           {tex; display = true; occurrence = 0; count = 1; offset = 2 + offset})
        = Some (String.length "😀 **$$\\frac{x}{")
     && Edit_runs.math_caret ~block:true ~read_source:tex tex
          {tex; display = true; occurrence = 0; count = 1; offset = 9} = Some 9
     && hit "x_1^2" "1" = Some 2 && hit "x_1^2" "2" = Some 4
     && hit "x+x" "x" = None && hit "\\alpha+z" "z" = None
     && hit ~x_in_glyph:0.53 "f(x)" "f" = None
     && repeated_hit ~occurrence:0 ~offset:2 = Some 4
     && repeated_hit ~occurrence:1 ~offset:2 = Some 14
     && repeated_hit ~occurrence:1 ~offset:5 = Some 17)

let () =
  match (math_layout "\\ce{H2O}").Native_katex.items with
  | [ Text h; Text two; Text o ] ->
      check "mhchem should emit H and O on the baseline with a subscript 2"
        (h.text = "H" && two.text = "2" && o.text = "O"
         && h.x < two.x && two.x < o.x && h.y = o.y && two.y < h.y)
  | _ -> failwith "mhchem did not produce a typeset water formula"

let () =
  let layout = math_layout "x+\\overbrace{a+b+c}^{n}+y" in
  let brace = List.filter_map (function Native_katex.Svg part -> Some part | _ -> None)
      layout.items in
  let text value =
    List.find_map (function Native_katex.Text part when part.text = value -> Some part | _ -> None)
      layout.items |> Option.get
  in
  match brace with
  | [ left; middle; right ] ->
      let a = text "a" and c = text "c" and n = text "n" and y = text "y" in
      let brace_end = right.sx +. right.sw in
      check "Stretchy brace should span its argument and center its annotation"
        (left.sx = a.x && left.sx < middle.sx && middle.sx < right.sx
         && c.x < brace_end && brace_end < y.x
         && n.x > middle.sx && n.x < right.sx)
  | _ -> failwith "KaTeX did not produce the three overbrace slices"

let () =
  let exponent_offset tex =
    let layout = math_layout tex in
    let x value =
      List.find_map
        (function Native_katex.Text part when part.text = value -> Some part.x | _ -> None)
        layout.items |> Option.get
    in
    x "2" -. x "x"
  in
  let bare = exponent_offset "x_{abcdefgh}^{2}" in
  let braced = exponent_offset "\\overbrace{x_{abcdefgh}^{2}+y}^{n}" in
  check "Overbrace centering should preserve the argument's exponent position"
    (Float.abs (braced -. bare) < 0.000001)

let () =
  let layout = math_layout "\\left(\\begin{matrix}a&b\\\\c&d\\end{matrix}\\right)" in
  let delimiters =
    List.filter_map (function
      | Native_katex.Text part when part.text = "(" || part.text = ")" -> Some part.font
      | _ -> None)
      layout.items
  in
  check "Matrix delimiters should use the font for the measured delimiter size"
    (delimiters = [ "KaTeX_Size3"; "KaTeX_Size3" ])

let () =
  let layout = math_layout "\\xrightarrow[long\\ label]{k}" in
  let shaft = List.find_map
      (function Native_katex.Svg part -> Some part | _ -> None)
      layout.items |> Option.get in
  let label_x value = List.find_map
      (function Native_katex.Text part when part.text = value -> Some part.x | _ -> None)
      layout.items |> Option.get in
  let label_width = (math_layout "\\scriptstyle longlabel").Native_katex.width in
  let short_label_width = (math_layout "\\scriptstyle k").Native_katex.width in
  check "Arrow labels should use script-size padding, explicit space and centered rows"
    (Float.abs (shaft.sw -. label_width -. 0.875) < 0.000001
     && Float.abs (label_x "l" -. shaft.sx -. 0.35) < 0.000001
     && Float.abs (label_x "k" -. shaft.sx -. (shaft.sw -. short_label_width) /. 2.)
        < 0.000001)

let () =
  let layout = math_layout "\\scriptscriptstyle a\\mathrlap{\\xrightarrow{k}}b" in
  check "A lapped scriptscript arrow should keep its label and shaft"
    (List.exists (function Native_katex.Text part -> part.text = "k" | _ -> false)
       layout.items
     && List.exists (function Native_katex.Svg part -> part.sw > 0. | _ -> false)
          layout.items)

let () =
  let gap tex first last =
    let layout = math_layout tex in
    let x glyph =
      List.find_map
        (function Native_katex.Text part when part.text = glyph -> Some part.x
          | _ -> None)
        layout.items |> Option.get
    in
    x last -. x first
  in
  List.iter (fun (spaced, plain, first, last, expected) ->
    check ("KaTeX spacing should use the current font size: " ^ spaced)
      (Float.abs (gap spaced first last -. gap plain first last -. expected) < 0.001))
    [ "a^{x\\kern1em y}", "a^{xy}", "x", "y", 1.
    ; "a^{v_{x\\kern1em y}}", "a^{v_{xy}}", "x", "y", 1.
    ; "a^{x\\!y}", "a^{xy}", "x", "y", -0.13664
    ; "\\tfrac{x\\;y}{z\\;w}", "\\tfrac{xy}{zw}", "x", "y", 0.22771 ];
  let fraction = math_layout "\\tfrac{x\\;y}{zw}" in
  let denominator_start = List.find_map (function
    | Native_katex.Text part when part.text = "z" -> Some part.x
    | _ -> None) fraction.items |> Option.get in
  let bar_width = List.find_map (function
    | Native_katex.Rule part -> Some part.rw
    | _ -> None) fraction.items |> Option.get in
  check "A spaced numerator should center the narrower denominator under the bar"
    (Float.abs (denominator_start -. 0.19215) < 0.001
     && Float.abs (bar_width -. 0.97098) < 0.001);
  let trailing = math_layout "\\Huge |x|\\!\\!" in
  let unspaced = math_layout "\\Huge |x|" in
  check "A trailing negative space should leave the final painted glyph in the bitmap"
    (Float.abs (trailing.width -. unspaced.width) < 0.001);
  let spaced = math_layout "x+y\\!z" in
  let lapped = math_layout "x+y\\!z\\rlap{ABC}" in
  check "An unrelated lap should still have zero width next to a negative space"
    (Float.abs (spaced.width -. lapped.width) < 0.001)

let () =
  let position layout glyph =
    List.find_map
      (function Native_katex.Text part when part.text = glyph -> Some (part.x, part.y)
        | _ -> None)
      layout.Native_katex.items |> Option.get
  in
  let integral = math_layout "\\int\\limits_{0}^{1}x" in
  let lower_x, lower_y = position integral "0" in
  let upper_x, upper_y = position integral "1" in
  let sum = math_layout "\\sum_{n=0}^{123456}x" in
  let sum_x, _ = position sum "∑" in
  check "Operator limits should center in their stack and stay inside the image"
    (Float.abs (lower_x -. 0.103) < 0.01 && lower_y < 0.
     && Float.abs (upper_x -. 0.547) < 0.01 && upper_y > 0.
     && Float.abs (sum_x -. 0.328) < 0.01);
  let nested = math_layout "\\sum_{\\xrightarrow{y}}^{n}x" in
  let shaft = List.find_map
      (function Native_katex.Svg part -> Some part | _ -> None)
      nested.items |> Option.get in
  let _, label_y = position nested "y" in
  check "An arrow inside a limit should scale its viewport below its label"
    (Float.abs (shaft.sw -. 1.0283) < 0.01
     && Float.abs (shaft.sh -. 0.3654) < 0.01 && shaft.sy < label_y);
  let wide = math_layout "\\Huge\\smallint\\limits_{W}^{1}" in
  let wide_lower_x, _ = position wide "W" in
  let wide_integral_x, _ = position wide "∫" in
  check "An overhanging lower limit should fit in the bitmap"
    (wide_lower_x >= 0. && wide_integral_x -. wide_lower_x > 0.5
     && Float.abs (wide.width -. 2.2468) < 0.01)

let () =
  List.iter
    (fun (tex, glyphs, font) ->
      let layout = math_layout tex in
      let fonts = List.filter_map
          (function
            | Native_katex.Text part when List.mem part.text glyphs -> Some part.font
            | _ -> None)
          layout.items in
      check "Stacked delimiter pieces should use the font that matches their connectors"
        (fonts = List.map (fun _ -> font) glyphs))
    [ "\\Bigg\\uparrow", [ "⏐"; "↑" ], "KaTeX_Size1"
    ; "\\left\\{\\begin{matrix}a\\\\b\\\\c\\\\d\\\\e\\\\f\\end{matrix}\\right.",
      [ "⎩"; "⎨"; "⎧" ], "KaTeX_Size4"
    ]

let () = Native_embed.with_entry_lock (fun () ->
  let previous_host = !Host.host_op in
  Fun.protect ~finally:(fun () -> Host.host_op := previous_host) (fun () ->
    Host.set_host_op (fun name payload ->
      failwith ("Native math requested a browser renderer: " ^ name ^ " " ^ payload));
    List.iter (fun (block, display) ->
      let tex = "\\frac{a}{b} + x^2" in
      let store = Lui_store.create () in
      let backend = Lui_protocol.{backend_profile=generic_profile ();
        apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
      let app = Lui_app.create backend Model.initial (fun model _ -> model)
        (fun _ _ _ -> Logseq_katex.el ~block ~display ~tex ()) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app); ignore (Lui_app.flush app);
        let urls = List.filter_map (fun id -> Lui_store.string_prop store id "url")
          (Lui_store.preorder store) in
        check "Native math did not produce a typeset image resource"
          (List.exists (fun url -> String.length url > 12 && String.sub url 0 12 = "logseq-math:")
            urls))) [true,true; false,false];
    let invalid_tex = "\\frac{x}{" in
    (match Native_katex.layout ~tex:invalid_tex ~display:true with
     | Error message ->
         check "Native KaTeX should report invalid input as a parse error"
           (Str_util.contains message "KaTeX parse error:")
     | Ok _ -> failwith "Invalid native math unexpectedly typeset");
    let check_fallback ~block tex expected =
      let store = Lui_store.create () in
      let backend = Lui_protocol.{backend_profile=generic_profile ();
        apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
      let app = Lui_app.create backend Model.initial (fun model _ -> model)
        (fun _ _ _ -> Logseq_katex.el ~block ~display:block ~tex ()) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app); ignore (Lui_app.flush app);
        let nodes = Lui_store.preorder store in
        let fallback = List.find (fun id ->
          Lui_store.string_prop store id "style-class" = Some (if block then "latex" else "latex-inline")) nodes in
        check "Only a syntax error should mark math as invalid"
          (Lui_store.string_prop store fallback "foreground" = expected);
        check "Math fallback should keep its source visible without an image"
          (List.exists (fun id -> Lui_store.string_prop store id "text" = Some tex) nodes
           && not (List.exists (fun id -> Option.is_some (Lui_store.string_prop store id "url")) nodes))) in
    List.iter (fun block ->
      check_fallback ~block invalid_tex (Some Ui_theme.Semantic.danger_text);
      check_fallback ~block (String.make 2049 'x') None) [true; false]);
  print_endline "native math typesets without a browser renderer: OK")

let () =
  let disposed = ref 0 in
  let backend = Lui_protocol.{backend_profile=generic_profile (); apply_batch=(fun _ -> true)} in
  let app : (Model.t, Action.t) Lui_app.reducer_app =
    Lui_app.create backend Model.initial (fun model _ -> model)
      (fun context _ _ ->
        Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
          Native_embed.assert_entry_owner ();
          incr disposed);
        Lui_elements.column [])
  in
  Native_embed.current_app := Some app;
  ignore (Native_embed.dispose ());
  check "Native disposal skipped UI cleanup" (!disposed = 1);
  check "Native disposal retained its application" (!(Native_embed.current_app) = None);
  ignore (Native_embed.dispose ());
  check "Native disposal ran cleanup twice" (!disposed = 1);
  Native_embed.with_entry_lock Native_embed.assert_entry_owner;
  print_endline "native lifecycle: OK"

(* Exercise the real cross-thread mailbox and SDL blocking-wait boundary. *)
let () =
  Native_embed.wakeup ();
  let sdl_ok = function Ok value -> value | Error (`Msg message) -> failwith message in
  sdl_ok (Lui_sdl3.init Lui_sdl3.Init.events);
  Fun.protect ~finally:Lui_sdl3.quit (fun () ->
    let event = Lui_sdl3.Event.create () in
    let drain () = while Lui_sdl3.poll_event (Some event) do () done in
    drain ();
    Atomic.set Bridge.pending_wakeup false;
    Bridge.note_wakeup_event_consumed ();
    Host.set_wakeup Native_embed.wakeup;
    let delivered = ref 0 in
    let wait_wake_event () =
      let deadline = Unix.gettimeofday () +. 0.1 in
      let rec wait () =
        Unix.gettimeofday () < deadline
        && Lui_sdl3.wait_event_timeout (Some event) 10
        && ((Lui_sdl3.Event.value event).kind = Lui_sdl3.Event.User 0x4c53574b
            || wait ())
      in
      wait ()
    in
    let sender = Thread.create (fun () ->
      Thread.delay 0.05;
      Host.enqueue (fun () -> incr delivered)) () in
    let started = Unix.gettimeofday () in
    let woke = Lui_sdl3.wait_event_timeout None 500 in
    Thread.join sender;
    check "Mailbox delivery did not interrupt the blocking native wait" woke;
    check "Mailbox delivery waited for the idle polling deadline"
      (Unix.gettimeofday () -. started < 0.4);
    check "Native wait consumed the mailbox notification" (wait_wake_event ());
    check "Mailbox wake lost its pending flag" (Atomic.get Bridge.pending_wakeup);
    Host.drain ();
    check "Waking the native loop lost the queued callback" (!delivered = 1);
    drain ();
    Atomic.set Bridge.pending_wakeup false;
    Bridge.note_wakeup_event_consumed ();
    Host.enqueue (fun () -> ());
    check "The first mailbox wake did not reach the SDL event queue" (wait_wake_event ());
    Bridge.note_wakeup_event_consumed ();
    Host.enqueue (fun () -> ());
    check "A mailbox wake after event consumption did not re-arm the native wait"
      (wait_wake_event ());
    Host.drain ();
    Atomic.set Bridge.pending_wakeup false;
    Bridge.note_wakeup_event_consumed ();
    for _ = 1 to 100 do Host.enqueue (fun () -> incr delivered) done;
    let notifications = ref 0 in
    while Lui_sdl3.poll_event (Some event) do incr notifications done;
    check "A mailbox burst posts duplicate native wake events" (!notifications = 1);
    Host.drain ();
    check "Coalesced wake events dropped mailbox work" (!delivered = 101);
    Atomic.set Bridge.pending_wakeup false);
  Native_embed.wakeup ();
  Atomic.set Bridge.pending_wakeup false;
  print_endline "native mailbox blocking wake: OK"

let () =
  let delivered = ref 0 in
  let schedule () = Ui_dom_native.timers.after_paint (fun () -> incr delivered) in
  schedule ();
  Host.drain ();
  check "A mailbox turn must not run work scheduled after paint" (!delivered = 0);
  Ui_dom_native.frame_painted ~layout_current:true;
  check "Frame work must run outside the paint traversal" (!delivered = 0);
  Host.drain ();
  check "A stable frame releases pending work" (!delivered = 1);
  schedule ();
  Ui_dom_native.frame_painted ~layout_current:false;
  Host.drain ();
  check "Viewport changes leave the next frame for the editor"
    (!delivered = 1 && Ui_dom_native.has_pending_paint ());
  Ui_dom_native.frame_painted ~layout_current:false;
  Host.drain ();
  check "Continuous layout changes cannot starve pending work"
    (!delivered = 2 && not (Ui_dom_native.has_pending_paint ()));
  print_endline "native post-paint delivery: OK"

let () =
  let timers = Ui_dom_native.timers in
  let ticks = ref 0 and interval = ref 0 in
  let cutoff = 1000 in
  interval := timers.interval (fun () ->
    incr ticks;
    (* Stop a runaway drain so the regression fails instead of hanging CI. *)
    if !ticks = cutoff then timers.clear_interval !interval) 0;
  Atomic.set Bridge.pending_wakeup false;
  ignore (Native_embed.keyboard_event 0 {|{"key":"Escape"}|} "{}");
  check "Recurring timer starved keyboard input" (!ticks > 0 && !ticks < cutoff);
  check "Pending timer did not wake the next frame" (Atomic.exchange Bridge.pending_wakeup false);
  let before = !ticks in
  ignore (Native_embed.pump ());
  check "Recurring timer starved the frame pump or lost its next tick"
    (!ticks > before && !ticks < cutoff);
  timers.clear_interval !interval;
  ignore (Native_embed.pump ());
  print_endline "native keyboard and pump during recurring timer: OK"

let () =
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  Host.set_wakeup Native_embed.wakeup;
  Host.drain ();
  let await_wakeup () =
    let deadline = Unix.gettimeofday () +. 2. in
    while not (Atomic.get Bridge.pending_wakeup) && Unix.gettimeofday () < deadline do
      Thread.delay 0.001
    done;
    check "A native timer did not enqueue its callback" (Atomic.exchange Bridge.pending_wakeup false) in
  Atomic.set Bridge.pending_wakeup false;
  let called = ref false in
  let id = Host.set_timeout (fun () -> called := true) 0 in
  expect "A zero-delay timer ran inline" (not !called);
  await_wakeup ();
  Host.clear_timeout id;
  Host.drain ();
  expect "Cancelling a due timer still executes its queued callback" (not !called);
  let schedule_resource weak delay =
    let resource = Bytes.make 1_048_576 'x' in
    Weak.set weak 0 (Some resource);
    Host.set_timeout (fun () -> ignore (Sys.opaque_identity resource)) delay in
  List.iter (fun delay ->
    let weak = Weak.create 1 in
    Atomic.set Bridge.pending_wakeup false;
    let id = schedule_resource weak delay in
    if delay=0 then await_wakeup ();
    Host.clear_timeout id;
    Gc.full_major (); Gc.full_major ();
    expect (Printf.sprintf "Cancelled %d ms timer retains its captured payload" delay)
      (not (Weak.check weak 0));
    Host.drain ()) [0;60_000];
  Atomic.set Bridge.pending_wakeup false;
  let order = ref [] and owner = Thread.id (Thread.self ()) in
  for index = 1 to 32 do
    ignore (Host.set_timeout (fun () ->
      expect "A native timer callback ran outside the entry thread"
        (Thread.id (Thread.self ()) = owner);
      order := index :: !order) 0)
  done;
  await_wakeup (); Thread.delay 0.02; Host.drain ();
  expect "Zero-delay timers lost registration order" (List.rev !order = List.init 32 ((+) 1));
  Atomic.set Bridge.pending_wakeup false;
  let second = ref 0 and seen = ref [] in
  ignore (Host.set_timeout (fun () -> seen := "first" :: !seen; Host.clear_timeout !second) 0);
  second := Host.set_timeout (fun () -> seen := "second" :: !seen) 0;
  await_wakeup (); Thread.delay 0.02; Host.drain ();
  expect "A callback cannot cancel another queued timer" (!seen = ["first"]);
  Atomic.set Bridge.pending_wakeup false;
  let seen = ref [] in
  let late = Host.set_timeout (fun () -> seen := "late" :: !seen) 1000 in
  ignore (Host.set_timeout (fun () -> seen := "early" :: !seen) 10);
  await_wakeup (); Host.drain (); Host.clear_timeout late;
  expect "An earlier timer did not interrupt a later deadline" (!seen = ["early"]);
  Gc.full_major (); Gc.full_major ();
  let before = (Gc.stat ()).live_words in
  for id = 1_000_000 to 1_009_999 do Host.clear_timeout id done;
  Gc.full_major (); Gc.full_major ();
  let retained = ((Gc.stat ()).live_words - before) * (Sys.word_size / 8) in
  Printf.printf "clearing inactive timers retained %d bytes\n%!" retained;
  expect "Clearing inactive timer handles retains cancellation records" (retained < 65_536);
  Atomic.set Bridge.pending_wakeup false;
  List.iter prerr_endline (List.rev !failures);
  check "Native timer cancellation and ownership" (!failures = []);
  print_endline "native timer cancellation and ownership: OK"


(* Component menus own native key handling. The legacy DOM menu path must
   neither scan the document nor consume keys belonging to these controls. *)
let () = Native_embed.with_entry_lock (fun () ->
  let previous_context = !Popups_state.active in
  let scheduler = Signal.scheduler () in
  let context = Popups_state.make scheduler in
  let queries = ref 0 and commands = ref 0 in
  let base = Ui_dom_native.el_of (Js.Json.JObject []) in
  let menu = {base with Ui_services.rect=(fun () -> (0., 0., 240., 32.)); focus=(fun () -> ()); scroll_into_view_nearest=(fun () -> ())} in
  let dom = {Ui_dom_native.ops with
    by_id=(fun _ -> incr queries; Some menu);
    dispatch_json=(fun name detail -> if name="ls:editor-command" then incr commands
      else Ui_dom_native.ops.dispatch_json name detail)} in
  Platform.install_ui_services ~paints_caret:true ~assert_owner:Native_embed.assert_entry_owner
    ~request_flush:(fun () -> ()) ~dom ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  check "Native block menus use the shared popover implementation"
    (not (Ui_services.env_component_menus ()));
  let target = {base with Ui_services.closest=(fun _ -> Some base)} in
  let event key =
    {(Ui_dom_native.ev_of (Js.Json.JObject ["key", Js.Json.JString key]))
     with Ui_services.target=Some target} in
  let cm : Popups_state.cm =
    {epoch=0;cx=0.;cy=0.;atop=0.;abot=0.;flip=false;block_id="context-fixture";occurrence_id=None;occurrence_type=None;scope="main";
     multi=false;entries=[Ci_item ("Action",None,"fixture-action")];
     sub_open=(-1);sub_xy=(0.,0.);sub_focus_first=false;highlighted=None;tag=None;
     ref_target=None;link_target=None;math_tex=None} in
  Signal.set context.vs {ac=None;cm=Some cm;pv=None};
  Signal.stabilize scheduler;
  List.iter (fun key ->
    check ("Shared menu path consumed native key " ^ key)
      (Popups_view.menu_keydown context (event key)))
    ["ArrowDown";"ArrowUp";"Home";"End"];
  check "Shared menu Enter dispatched the highlighted action"
    (Popups_view.menu_keydown context (event "Enter") && !commands = 1);
  List.iter (fun key ->
    check ("Shared menu path ignored ordinary native key " ^ key)
      (not (Popups_view.menu_keydown context (event key))))
    ["a";"你";"Escape"];
  let ev=event "a" in
  Gc.full_major ();
  let before=Gc.allocated_bytes () in
  for _=1 to 200 do ignore (Popups_view.menu_keydown context ev) done;
  let allocated=Gc.allocated_bytes () -. before in
  check "Ordinary typing allocates legacy menu snapshots" (allocated < 65_536.);
  Popups_state.active:=previous_context;
  print_endline "native shared menu keyboard ownership: OK")

let () = Native_embed.with_entry_lock (fun () ->
  let before_body = "[^note]: $x+y$\nBody $x" in
  let source = before_body ^ "+y$" in
  let footnote_hit occurrence =
    Edit_runs.math_caret ~block:false ~read_source:source source
      {tex = "x+y"; display = false; occurrence; count = 2; offset = 2} in
  check "Native math clicks should follow the rendered order of footnote definitions"
    (footnote_hit 0 = Some (String.length before_body)
     && footnote_hit 1 = Some (String.length "[^note]: $x"));
  let read_source = "  " ^ source in
  let editor_source = String.trim read_source in
  let hit occurrence =
    Edit_runs.math_caret ~block:false ~read_source editor_source
      {tex = "x+y"; display = false; occurrence; count = 2; offset = 2} in
  check "Editor entry trim must preserve read-mode formula order"
    (hit 0 = Some (String.length "[^note]: $x")
     && hit 1 = Some (String.length before_body)))

(* Window notifications must reach the shared sidebar observer on the UI entry. *)
let () =
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  let previous_app = !Native_embed.current_app
  and previous_flush = !Runtime.app_flush
  and previous_read = !Runtime.read_model
  and previous_sidebar = !Sidebar_state.st_ref
  and previous_model = !Sidebar_state.model_signal
  and previous_width = Host.inner_width ()
  and previous_height = Host.inner_height () in
  let listeners = Hashtbl.copy Platform.window_listeners in
  let mounted = ref None in
  Fun.protect ~finally:(fun () ->
    Native_embed.with_entry_lock (fun () ->
      Option.iter (fun app -> ignore (Lui_app.dispose app)) !mounted;
      Native_embed.current_app := previous_app;
      Runtime.app_flush := previous_flush;
      Runtime.read_model := previous_read;
      Sidebar_state.st_ref := previous_sidebar;
      Sidebar_state.model_signal := previous_model;
      Host.set_window_size previous_width previous_height;
      Hashtbl.clear Platform.window_listeners;
      Hashtbl.iter (Hashtbl.replace Platform.window_listeners) listeners)) (fun () ->
    let sidebar = ref None and observed = ref [] in
    Native_embed.with_entry_lock (fun () ->
      Host.drain ();
      Host.set_window_size 1440. 900.;
      Sidebar_state.st_ref := None;
      Sidebar_state.model_signal := None;
      let backend = Lui_protocol.{backend_profile=generic_profile (); apply_batch=(fun _ -> true)} in
      let app = Lui_app.create backend Model.initial Update.apply
        (fun _ ms _ ->
          sidebar := Some (Sidebar_state.ensure ms);
          Lui_elements.column []) in
      mounted := Some app;
      Native_embed.current_app := Some app;
      Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
      Runtime.read_model := (fun () -> Lui_app.model app);
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      Ui_services.dom_on_window_event "resize" (fun _ ->
        Native_embed.assert_entry_owner ();
        observed := (Ui_services.dom_viewport_width (), Ui_services.dom_viewport_height ()) :: !observed));
    let st = Option.get !sidebar in
    let resize width height =
      Native_embed.platform_event
        (Printf.sprintf "window-size\n{\"width\":%g,\"height\":%g}" width height) in
    let pump () = ignore (Native_embed.pump ()) in
    Native_embed.with_entry_lock (fun () -> Runtime.signal_set st.left_width 288.);
      let initial = Signal.get (Signal.value st.left_width) in
      List.iter (fun (width,height) ->
        let count = List.length !observed in
        resize width height;
        expect "Native resize ran an observer outside the application pump"
          (List.length !observed = count);
        pump ();
        expect "Native resize did not deliver the updated viewport to observers"
          (List.length !observed = count + 1 && List.hd !observed = (width,height));
        expect "Native resize left the shared sidebar viewport stale"
          (Signal.get (Signal.value st.viewport_w) = width);
        expect "Native window resizing changed the left sidebar pixel width"
          (abs_float (Signal.get (Signal.value st.left_width) -. initial) < 0.0001))
        [1000.,700.; 1600.,1000.; 1600.,800.; 1600.,800.; 1440.,900.];
    observed := [];
    List.iter (fun (w,h) -> resize w h) [1200.,800.; 1000.,700.; 1440.,900.];
    pump ();
    expect "Queued native resizes lost their viewport ordering"
      (List.rev !observed = [1200.,800.; 1000.,700.; 1440.,900.]);
    expect "A native resize burst drifted the sidebar width"
      (abs_float (Signal.get (Signal.value st.left_width) -. 288.) < 0.0001));
  List.iter prerr_endline (List.rev !failures);
  check "Native window resize delivery and shared sidebar geometry" (!failures = []);
  print_endline "native window resize delivery and shared sidebar geometry: OK"

let () =
  let previous = !Host.host_op and requests = Queue.create () in
  let drain () = Native_embed.with_entry_lock Host.drain in
  Fun.protect ~finally:(fun () -> Host.host_op := previous) (fun () ->
    Host.set_host_op (fun name payload -> Queue.add (name,payload) requests);
    let seen = ref [] in
    let write text = Native_embed.with_entry_lock (fun () ->
      let task = Ui_services.clipboard_write_text text in
      ignore (Ui_task.catch
        (Ui_task.bind task (fun () -> seen := (text,Ok ()) :: !seen; Ui_task.resolve ()))
        (fun error -> seen := (text,Error error) :: !seen; Ui_task.resolve ()));
      task) in
    let first = write "first" and second = write "second" in
    drain ();
    check "Native clipboard enqueue must not acknowledge OS ownership" (!seen = []);
    let request () =
      let name,payload = Queue.take requests in
      check "Task writes must use the identity-bearing operation" (name="clipboard-write");
      Yojson.Safe.Util.(Yojson.Safe.from_string payload |> member "request-id" |> to_string) in
    let older = request () and newer = request () in
    let reply id fields =
      Native_embed.platform_event ("clipboard-write-result\n" ^ Yojson.Safe.to_string
        (`Assoc (("request-id",`String id)::fields)));
      drain () in
    reply newer ["ok",`Bool false;"error",`String "ownership refused"];
    check "A failed write must reject only its own task"
      (match !seen with
       | ["second",Error (Failure _)] -> true
       | _ -> false);
    reply older ["ok",`Bool true];
    check "A successful ACK must complete the matching older write"
      (match !seen with
       | ["first",Ok ();"second",Error (Failure _)] -> true
       | _ -> false);
    reply older ["ok",`Bool true];
    check "Duplicate terminals must not redeliver completion" (List.length !seen=2);
    List.iter (fun body ->
      let rejected = try Native_embed.platform_event ("clipboard-write-result\n" ^ body); false
        with Invalid_argument _ | Yojson.Json_error _ -> true in
      check "Malformed clipboard result must fail fast" rejected)
      ["{"; "[]"; "{}";
       Printf.sprintf {|{"request-id":"%s","ok":false}|} older;
       Printf.sprintf {|{"request-id":"%s","ok":true,"error":"unexpected"}|} older;
       Printf.sprintf {|{"request-id":"%s","ok":true,"ok":true}|} older;
       Printf.sprintf {|{"request-id":"0%s","ok":true}|} older;
       {|{"request-id":"999999999","ok":true}|}];
    ignore first; ignore second;
    let cancelled = write "cancelled" in
    let id = request () in
    Native_embed.with_entry_lock (fun () -> Ui_task.cancel cancelled); drain ();
    reply id ["ok",`Bool true];
    check "A late ACK must not revive cancellation"
      (match !seen with ("cancelled",Error Ui_task.Cancelled)::_ -> List.length !seen=3 | _ -> false);
    ignore (write "disposed");
    let id = request () in
    ignore (Native_embed.dispose ()); drain ();
    reply id ["ok",`Bool true];
    check "Disposal must reject pending writes rather than deliver late success"
      (match !seen with ("disposed",Error Ui_task.Cancelled)::_ -> List.length !seen=4 | _ -> false));
  print_endline "native clipboard identity and terminal lifecycle: OK"

let () =
  let previous = !Host.host_op and revision = Version.revision () in
  let writes = Queue.create () and links = Queue.create () in
  let run rev expected =
    let store = Lui_store.create () in
    let backend = Lui_protocol.{backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    Version.set_revision rev;
    let app = Lui_app.create backend () (fun () _ -> ())
      (fun _ _ _ -> Help_view.resources ~shortcuts:true ()) in
    let entry = Native_embed.with_entry_lock in
    let icon name = List.exists (fun id ->
      Lui_store.string_prop store id "name" = Some ("app:" ^ name)) (Lui_store.preorder store) in
    Fun.protect ~finally:(fun () -> entry (fun () -> ignore (Lui_app.dispose app))) (fun () ->
      entry (fun () ->
        ignore (Lui_app.start app); ignore (Lui_app.flush app);
        let id = match Lui_store.find_identifier store "hm-copy-version" with
          | Some id -> id | None -> failwith "Missing Help version copy control" in
        (match Lui_store.find_identifier store "hm-revision" with
         | None -> check "Only builds without a revision omit the link" (rev = "")
         | Some link ->
             check "Activate the revision separately" (Lui_app.dispatch_event app (Press link));
             ignore (Lui_app.flush app);
             Host.drain ();
             check "Open the matching commit without copying"
               (rev <> "" && Queue.take links = "https://github.com/logseq/logseq/commit/" ^ rev
                && Queue.is_empty writes));
        check "Activate the Help copy button" (Lui_app.dispatch_event app (Press id));
        ignore (Lui_app.flush app);
        Host.drain ());
      check "Keep the copy icon until the clipboard confirms" (icon "copy" && not (icon "check"));
      check "Copy sends one clipboard request without navigating" (Queue.length writes = 1 && Queue.is_empty links);
      let payload = Queue.take writes in
      let field key = Yojson.Safe.Util.(payload |> member key |> to_string) in
      check "Copy only the displayed build details" (field "text" = expected);
      Native_embed.platform_event ("clipboard-write-result\n" ^ Yojson.Safe.to_string
        (`Assoc ["request-id",`String (field "request-id"); "ok",`Bool true]));
      entry (fun () -> Host.drain (); ignore (Lui_app.flush app));
      check "Show the checkmark only after confirmation" (icon "check" && not (icon "copy"))) in
  Fun.protect ~finally:(fun () -> Host.host_op := previous; Version.set_revision revision) (fun () ->
    Host.set_host_op (fun name payload ->
      if name = "clipboard-write" then Queue.add (Yojson.Safe.from_string payload) writes
      else if name = "open-url" then Queue.add payload links);
    let version = "Logseq " ^ Version.app in
    run "123abc456" (version ^ "\nRevision: 123abc456");
    run "" version);
  print_endline "native Help copies version and optional revision: OK"

let () = Native_embed.with_entry_lock (fun () ->
  let module S = Editor_state in
  let module A = Editor_actions in
  let previous_host = !Host.host_op and previous_state = !S.st
  and previous_frame = !S.active_frame and previous_generation = !Runtime.load_gen in
  let requests = Queue.create () in
  Fun.protect ~finally:(fun () ->
    Outliner_ops.cancel_pending_save ();
    Host.host_op := previous_host; S.st := previous_state;
    S.active_frame := previous_frame; Runtime.load_gen := previous_generation)
    (fun () ->
      Host.set_host_op (fun name payload -> Queue.add (name,payload) requests);
      let cut (prefix, selected, suffix) =
        let buffer = prefix ^ selected ^ suffix in
        let anchor = String.length prefix and focus = String.length (prefix ^ selected) in
        List.iter (fun scenario ->
          let scheduler = Signal.scheduler () in
          let editing () =
            let e = S.mk_editing ~uuid:"clipboard-block" ~buffer
                ~scope:"main" ~base:buffer () in
            S.with_model e (Edit_model.select e.S.model ~anchor ~focus) in
          S.st := Some (Signal.state scheduler {S.initial with editing = Some (editing ())});
          S.active_frame := Some (Signal.state scheduler Edit_input.empty_frame);
          let outcome = ref None in
          let task = A.cut_editing_text "clipboard-block" in
          ignore (Ui_task.catch
            (Ui_task.bind task (fun () -> outcome := Some (Ok ()); Ui_task.resolve ()))
            (fun error -> outcome := Some (Error error); Ui_task.resolve ()));
          Host.drain ();
          check (scenario ^ ": cut deleted before ownership ACK")
            (A.live_buffer "clipboard-block" = buffer && !outcome = None);
          let name,payload = Queue.take requests in
          check "Cut bypassed the shared clipboard task" (name = "clipboard-write");
          let id = Yojson.Safe.Util.(Yojson.Safe.from_string payload |> member "request-id" |> to_string) in
          let change f = S.set_silent (fun st ->
            {st with S.editing = Option.map f st.S.editing}) in
          (match scenario with
           | "source-ABA" ->
               change (fun e -> S.with_model e (Edit_model.set_source e.S.model "other"));
               change (fun e -> S.with_model e (Edit_model.set_source e.S.model buffer))
           | "selection-ABA" ->
               change (fun e -> S.with_model e (Edit_model.select e.S.model ~anchor:0 ~focus:0));
               change (fun e -> S.with_model e (Edit_model.select e.S.model ~anchor ~focus))
           | "owner-ABA" -> S.set_silent (fun st -> {st with S.editing = Some (editing ())})
           | "mount-ABA" -> S.active_frame := Some (Signal.state scheduler Edit_input.empty_frame)
           | "route-generation-ABA" -> Runtime.load_gen := !Runtime.load_gen + 2
           | "dispose" -> A.cancel_clipboard_actions ()
           | "cancel" -> Ui_task.cancel task
           | "success" | "failure" -> ()
           | _ -> assert false);
          let fields = if scenario = "failure" then
            ["ok",`Bool false; "error",`String "ownership refused"] else ["ok",`Bool true] in
          Native_embed.platform_event ("clipboard-write-result\n" ^ Yojson.Safe.to_string
            (`Assoc (("request-id",`String id)::fields)));
          Host.drain ();
          check (scenario ^ ": cut mutated a stale or failed source")
            (A.live_buffer "clipboard-block" = (if scenario = "success" then prefix ^ suffix else buffer));
          check (scenario ^ ": cut terminal outcome is incorrect")
            (match scenario, !outcome with
             | "success",Some (Ok ()) -> true
             | "failure",Some (Error (Failure _)) -> true
             | ("source-ABA" | "selection-ABA" | "owner-ABA" | "mount-ABA"
               | "route-generation-ABA" | "dispose" | "cancel"),
               Some (Error Ui_task.Cancelled) -> true
             | _ -> false);
          Outliner_ops.cancel_pending_save ())
          ["success"; "failure"; "source-ABA"; "selection-ABA"; "owner-ABA";
           "mount-ABA"; "route-generation-ABA"; "dispose"; "cancel"] in
      List.iter cut ["a", "lp", "ha"; U.rare_nfd, (U.jamo ^ U.woman_technologist_medium), (U.hebrew ^ U.un_flag)]);
  print_endline "native deferred cut source and owner freshness: OK")

let () = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=generic_profile ();
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let previous = !Virt_list.table_windows in
  Virt_list.enable_table_windows ();
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun ctx _ _ ->
       let items = Signal.constant ctx.Lui_ui.ui_scheduler (List.init 221 string_of_int) in
       Virt_list.table ~initial_rows:12 ~key_of:Fun.id ~row_height:33 ~items
         ~on_end:ignore ~render:(fun _ -> failwith "Expected recycled native rows")
         ~render_live:(fun right value ->
           Lui_elements.row [Lui_elements.text ~value_signal:value [];
             Ui_parts.int_prop Lui_protocol.WidthValue ~value_signal:right (Lui_elements.box [])])) in
  Fun.protect ~finally:(fun () ->
    Virt_list.table_windows := previous;
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    let flush () = ignore (Lui_app.flush app) in
    flush ();
    let height = 330. in
    let scroll ?(right = 800) y =
      let rect_of _ = Some (y, 221. *. 33., right) in
      let changed = Virt_list.update_view_rows ~rect_of ~height ~pinned:(fun _ -> false) in
      if changed then flush ();
      check "Visible table rows must be complete before paint"
        (not (Virt_list.has_visible_spacer ~height ~rect_of));
      let rows = List.filter_map (fun id ->
        Option.map int_of_string (Lui_store.string_prop store id "text"))
        (Lui_store.preorder store) in
      let first = max 0 (int_of_float (floor (-.y /. 33.))) in
      let last = min 221 (int_of_float (ceil ((height -. y) /. 33.))) in
      check "Table only mounts the viewport and overscan" (List.length rows <= last - first + 5);
      for index = first to last - 1 do
        check "A visible row was skipped" (List.mem index rows)
      done;
      check "A stationary table never replaces the visible rows"
        (not (Virt_list.update_view_rows ~rect_of ~height ~pinned:(fun _ -> false)))
    in
    scroll 165.;
    scroll ~right:1200 165.;
    scroll 165.;
    check "Scrolling left retains the revealed columns"
      (List.exists (fun id -> Lui_store.int_prop store id "width" = Some 1200)
         (Lui_store.preorder store));
    let offscreen y =
      let rect_of _ = Some (y, 221. *. 33., 800) in
      check "Jumping past a table must not recycle rows outside the viewport"
        (not (Virt_list.update_view_rows ~rect_of ~height ~pinned:(fun _ -> false))) in
    offscreen (-221. *. 33.);
    scroll 98.5;
    scroll (-1848.5);
    offscreen height;
    List.iter (fun y -> scroll y) [0.; -33.; -1848.5; -6963.; -2376.; 0.]);
  check "Disposing a table must remove the viewport subscription"
    (not (Virt_list.has_view_rows ())))

let () = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_codemirror.register registry;
  Logseq_katex.register registry;
  Logseq_editor.register registry;
  let previous_host = !Host.host_op and previous_model = !Runtime.read_model in
  let previous_worker = !Runtime.worker in
  let opened = ref [] and downloads = ref [] in
  let repo = "logseq_db_File assets" in
  let uuid = "00000000-0000-4000-8000-000000000001" in
  let remote = "https://example.invalid/notes.md" in
  let block = {(Model.empty_block ~uuid ~title:"notes" ~is_page:false) with
    block_asset_type=Some "md"; block_asset_url=Some remote} in
  let local = Wire.Map [
    Wire.kw "block/uuid", Wire.Uuid uuid;
    Wire.kw "block/title", Wire.String "Settings";
    Wire.kw "logseq.property.asset/type", Wire.String "json"] in
  Fun.protect ~finally:(fun () ->
    Host.host_op := previous_host;
    Runtime.worker := previous_worker;
    Runtime.read_model := previous_model) (fun () ->
    Runtime.read_model := (fun () -> {Model.initial with repo=Some repo});
    Runtime.worker := Some {Worker_client.invoke_fn=(fun name args ->
        if name = "thread-api/db-sync-request-asset-download" then downloads := args :: !downloads;
        Js.Promise.resolve Wire.Nil);
      on_message=(fun _ _ -> ());
      dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    Host.set_host_op (fun kind payload -> if kind = "open-url" then opened := payload :: !opened);
    let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
      (fun _ _ _ -> Lui_elements.column [
        Asset_dom.content_view uuid block;
        Asset_dom.content_view uuid {block with block_asset_type=Some "txt";
          block_asset_url=Some "custom:notes"};
        Asset_dom.gallery_cover ~width:220 ~height:120 local]) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app); ignore (Lui_app.flush app);
      let module W = Lui_window in
      let ui = W.Ui.create () and rects = W.Rects.create () in
      let input event =
        List.iter (function
          | W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
          | _ -> ()) (W.Ui.handle ui store rects event);
        ignore (Lui_app.flush app)
      in
      let key code = input (W.Input.Key_down (code, W.Input.mods_none, false)) in
      let click suffix button =
        let id = List.find (fun id ->
          Option.exists (String.ends_with ~suffix) (Lui_store.string_prop store id "text"))
            (Lui_store.preorder store) in
        Hashtbl.reset rects;
        let rec place id =
          Hashtbl.replace rects id Lui_scene.{x=0.; y=0.; w=200.; h=24.};
          Option.iter place (Lui_store.parent store id)
        in
        place id;
        let x = 100. and y = 12. in
        input (W.Input.Move (x,y));
        input (W.Input.Button_down (x,y,button,1,W.Input.mods_none));
        input (W.Input.Button_up (x,y,button,W.Input.mods_none))
      in
      click ".txt" W.Input.Left;
      check "An unsupported external scheme stays inert" (!opened = []);
      click ".md" W.Input.Right;
      check "Secondary click leaves file attachments closed" (!opened = []);
      click "notes.md" W.Input.Left;
      check "A file block opens its external URL exactly once" (!opened = [remote]);
      click ".json" W.Input.Left;
      check "A missing gallery attachment requests a download before it can open"
        (!downloads = [[Wire.String repo; Wire.String uuid]] && !opened = [remote]);
      Asset_dom.on_asset_write_finish ~repo':repo ~asset_id:uuid;
      ignore (Lui_app.flush app);
      click ".json" W.Input.Left;
      let file = Platform.resource_url (Asset_store.asset_path repo (uuid ^ ".json")) in
      check "A gallery file opens the stored graph asset, independent of its title"
        (!opened = [file; remote]);
      opened := [];
      let activate_next () = key W.Input.Tab; key W.Input.Return in
      activate_next ();
      activate_next ();
      check "Tab and Return activate each available file exactly once"
        (!opened = [file; remote]))))

let () = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=generic_profile ();
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let measurements = ref 0 in
  let text_width ~font_family:_ ~font_size:_ labels =
    incr measurements;
    match labels with
    | ["short"] -> Some 48.5
    | ["long"] -> Some 396.
    | ["A B"] -> Some 24.
    | ["unmeasured"] -> None
    | _ -> Some 5000. in
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun _ _ _ -> Drag_drop.Preview.view ~flush:(fun () -> ())
      ~font_family:Settings_state.application_font_family ~text_width) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let preview = Option.get (Lui_store.find_identifier store "drag-preview") in
    let show ?max_width label x =
      Drag_drop.Preview.show ?max_width ~x ~y:80. label;
      ignore (Lui_app.flush app);
      Option.get (Lui_store.int_prop store preview "width") in
    check "Short drag labels fit without excess space" (show "short" 50. = 71);
    check "Motion reuses the label measurement" (show "short" 70. = 71 && !measurements = 1);
    check "Long labels expand the preview" (show "long" 70. = 418);
    let viewport = Ui_services.dom_viewport_width () in
    let left () = Lui_store.float_prop store preview "inset-left" in
    check "Long labels stay inside the right edge"
      (show "long" viewport = 418 && left () = Some (viewport -. 430.));
    check "Oversized labels stay within the window"
      (show "oversized" viewport = int_of_float viewport - 12 && left () = Some 0.);
    check "The capped preview can follow the pointer to the right edge"
      (show ~max_width:320 "oversized" viewport = 320 && left () = Some (viewport -. 332.));
    check "The preview cap leaves short labels at their natural width"
      (show ~max_width:320 "short" 50. = 71);
    check "Measure a single visible line" (show "A  \n\t B" 50. = 46);
    check "Without measurement the preview stays near the pointer"
      (show "unmeasured" 50. = 200 && left () = Some 64.);
    Drag_drop.Preview.hide ()))

let test_image_resize ~align ~start_width ~minimum = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_codemirror.register registry;
  Logseq_katex.register registry;
  Logseq_editor.register registry;
  let uuid = "00000000-0000-4000-8000-000000000092" in
  let block = {(Model.empty_block ~uuid ~title:"Photo" ~is_page:false) with
    block_asset_type=Some "png"; block_asset_url=Some "https://example.invalid/photo.png";
    block_asset_width=Some 800; block_asset_height=Some 400; block_asset_resize=Some start_width;
    block_asset_align=align} in
  let writes = ref [] in
  let previous_model = !Runtime.read_model and previous_worker = !Runtime.worker in
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
    (fun _ _ _ -> Asset_dom.block_view uuid block) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Runtime.read_model := previous_model;
    Runtime.worker := previous_worker) (fun () ->
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "resize"});
    Runtime.worker := Some {Worker_client.invoke_fn=(fun name args ->
        if name = "thread-api/apply-outliner-ops" then writes := args :: !writes;
        Js.Promise.resolve (if name = "thread-api/get-latest-journals" then Wire.Array [] else Wire.Nil));
      on_message=(fun _ _ -> ()); dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let nodes = Lui_store.preorder store in
    let image = List.find (fun id -> Lui_store.kind store id = "image") nodes in
    let size w h = Lui_store.int_prop store image "width" = Some w
      && Lui_store.int_prop store image "height" = Some h in
    check "Images reopen at the saved width" (size start_width (start_width / 2));
    let handle side =
      let found = List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"
        = Some ("asset-resize-" ^ side ^ "-" ^ uuid)) nodes in
      check ("Missing " ^ side ^ " image resize handle") (Option.is_some found);
      Option.get found in
    let left = handle "left" and right = handle "right" in
    let dispatch event = ignore (Lui_app.dispatch_event app event); ignore (Lui_app.flush app) in
    let point x = Lui_query.detail_of store image x 50. Lui_input.mods_none 0 in
    let layout = Lui_layout.create () in
    let position id =
      Lui_layout.sync ~width:800. ~height:600. layout store;
      (Option.get (Lui_layout.rect layout id)).Lui_scene.x in
    let resizing () = Lui_query.data_attr store image "data-asset-resizing" = Some "true" in
    let module W = Lui_window in
    let ui = W.Ui.create () and rects = W.Rects.create () in
    ignore (W.Ui.store_changed ui store);
    Lui_layout.sync ~width:800. ~height:600. layout store;
    List.iter (fun id -> Option.iter (Hashtbl.replace rects id) (Lui_layout.rect layout id)) nodes;
    W.Ui.set_content_rect ui (W.Rects.get rects);
    let hover x y =
      W.Ui.handle ui store rects (W.Input.Move (x, y))
      |> List.iter (function W.Dispatch event -> dispatch event | _ -> ()) in
    let preview = W.Rects.get rects image in
    let visible id = Lui_store.float_prop store id "opacity" = Some 1. in
    check "Handles are hidden until hover" (not (visible left || visible right));
    hover (preview.x +. preview.w /. 2.) (preview.y +. preview.h /. 2.);
    check "Hover reveals both handles" (visible left && visible right);
    let left_x = position left and right_x = position right in
    dispatch (PointerDown (left, point left_x));
    List.iter (fun dx ->
      dispatch (PointerMove (left, point (left_x +. dx)));
      check "Left grip tracks the captured pointer" (position left = left_x +. dx);
      if align <> Some "center" then
        check "The opposite grip stays in place" (position right = right_x);
      check "The mounted image stays in live resize mode" (resizing () && !writes = []))
      [-4.; -20.; -8.; 0.];
    hover (-1.) (-1.);
    check "Handles remain visible during capture" (visible left && visible right);
    dispatch (PointerMove (left, point (left_x +. 180.)));
    check "Left drag previews the minimum width without saving" (size minimum (minimum / 2) && !writes = []);
    dispatch (PointerCancel (left, point (left_x +. 180.)));
    check "Cancel restores the original size" (size start_width (start_width / 2) && !writes = [] && not (visible left));
    check "Cancel restores the grip and releases the preview" (position left = left_x && not (resizing ()));
    if start_width = minimum then begin
      dispatch (PointerDown (right, point right_x));
      dispatch (PointerUp (right, point (right_x -. 5.)));
      check "Inward drag on a small image does not enlarge or save it"
        (size start_width (start_width / 2) && !writes = [])
    end;
    dispatch (PointerDown (right, point right_x));
    dispatch (PointerUp (right, point right_x));
    check "Click without dragging does not save" (!writes = []);
    dispatch (PointerDown (right, point right_x));
    let growth, final_growth = if align = Some "center" then 140, 160 else 70, 80 in
    let move_width = start_width + growth and final_width = start_width + final_growth in
    let move_x = right_x +. 70. in
    dispatch (PointerMove (right, point move_x));
    check "Right grip tracks the captured pointer"
      (position right = move_x && resizing ());
    check "Right drag preserves aspect ratio" (size move_width (move_width / 2) && !writes = []);
    dispatch (PointerUp (right, point (right_x +. 80.)));
    check "Release saves the final width once on the asset" (size final_width (final_width / 2) && not (resizing ()) &&
      match !writes with
      | [[Wire.String "resize"; Wire.Array [op]; _]] ->
          op = Outliner_ops.set_block_property uuid "logseq.property.asset/resize-metadata"
            (Wire.Map [Wire.Keyword "width", Wire.Int final_width])
      | _ -> false)))

let () =
  List.iter (fun align -> test_image_resize ~align ~start_width:200 ~minimum:60)
    [None; Some "center"; Some "right"];
  test_image_resize ~align:None ~start_width:40 ~minimum:40;
  List.iter (fun align -> test_image_resize ~align ~start_width:16 ~minimum:16)
    [None; Some "center"; Some "right"];
  print_endline "native image resize: OK"

let () = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=generic_profile ();
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let asset ext = Wire.Map [
    Wire.kw "block/uuid", Wire.Uuid "00000000-0000-0000-0000-000000000090";
    Wire.kw "block/title", Wire.String "Gallery fixture";
    Wire.kw "logseq.property.asset/type", Wire.String ext;
    Wire.kw "logseq.property.asset/external-url", Wire.String "https://example.invalid/fixture"] in
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun _ _ _ -> Lui_elements.column
      (List.map (fun ext ->
         Asset_dom.gallery_cover ~width:220 ~height:286 ~captioned:true (asset ext))
         ["png"; "zip"; "pdf"])) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let nodes = Lui_store.preorder store in
    let image = List.find (fun id -> Lui_store.kind store id = "image") nodes in
    check "A missing gallery image must not paint a second caption"
      (Lui_store.string_prop store image "alt" = Some ""
       && Lui_store.string_prop store image "accessibility-label" = Some "Gallery fixture");
    let labels = List.filter_map (fun id -> Lui_store.string_prop store id "text") nodes in
    check "File covers show the format without repeating the caption"
      (labels = ["ZIP"; "PDF"])))

let () = Native_embed.with_entry_lock (fun () ->
  let module V = Views_state in
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=generic_profile ();
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let refresh = ref (fun () -> ()) in
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun ctx _ _ ->
      let inst = V.make ~sched:ctx.Lui_ui.ui_scheduler ~kind:(V.KTagPage "network")
          ~feature:"class-objects" ~owner:Wire.Nil in
      let column = Views_table.builtin_column "block/title" "Tailscale名称" "string" () in
      let data rows = Views_wire.VGrouped
        [{gv=Wire.String "a"; grows=rows}; {gv=Wire.String "b"; grows=[]}] in
      Signal.set inst.st {(V.get inst) with view_uuid="network"; columns=[column]; loading=false; data=data []};
      refresh := (fun () -> Signal.set inst.st {(V.get inst) with data=data ["laptop"]});
      Views_view.body_el inst) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    let flush () = ignore (Lui_app.flush app) in
    let handles () = List.filter (fun id -> Lui_store.string_prop store id "style-class" =
      Some "ls-table-resize-handle") (Lui_store.preorder store) in
    let header id = Option.get (Lui_store.parent store (Option.get (Lui_store.parent store id))) in
    ignore (Lui_app.start app); flush ();
    let initial = handles () in
    List.iter2 (fun id width ->
      ignore (Lui_app.dispatch_event app (FrameChanged (header id,0.,0.,width,32.))))
      initial [139.; 186.];
    !refresh (); flush ();
    check "Loading rows retains the header nodes" (handles () = initial);
    let handle = List.hd (handles ()) in
    let pointer x = Lui_protocol.{x;y=10.;button=0;modifiers=0;target_class=""} in
    ignore (Lui_app.dispatch_event app (PointerDown (handle, pointer 135.)));
    ignore (Lui_app.dispatch_event app (PointerMove (handle, pointer 155.)));
    flush ();
    check "Refreshed flexible headers resize from their own group's measured width"
      (Lui_store.int_prop store (header handle) "width" = Some 159)))

let test_table_column_fit ?(file = false) ?(windowed = false) kind = Native_embed.with_entry_lock (fun () ->
  let module V = Views_state in
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=generic_profile ();
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let measure = !Platform.text_width_hook in
  let cell_id = ref "" in
  let column = Views_table.builtin_column (if file then "file" else "block/title") "Value" "string" () in
  let full = Views_wire.VFlat {rows=["a";"b"];count=2;previews=Hashtbl.create 0;qprops=[]} in
  let saved_ops = !V.ops_ref in
  let change_rows = ref false in
  if windowed then begin
    Views_view.install_ops ();
    V.install_ops { (V.ops ()) with o_full_action_rows = (fun ?current inst done_ ->
      ignore (V.new_fetch inst);
      if !change_rows then incr V.view_data_revision;
      if (Option.get current) () then done_ (Ok full)
      else done_ (Error "View context changed")) }
  end;
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun ctx _ _ ->
      let inst = V.make ~sched:ctx.Lui_ui.ui_scheduler ~kind
          ~feature:(if windowed then "class-objects" else "query") ~owner:Wire.Nil in
      let state = V.get inst in
      List.iter (fun (id, value) -> Hashtbl.add state.blocks id
        (Wire.Map [Wire.kw "block/title", Wire.String value;
                   Wire.kw "logseq.property.asset/type", Wire.String "zip"]))
        ["a", "narrow"; "b", (if file then "wide" else "[wide](https://example.org/a-long-hidden-destination)");
         "unrelated", "ignored"];
      cell_id := Views_table.cell_id inst ~group_key:None "a" column.c_id;
      Signal.set inst.st {state with view_uuid="fit"; columns=[column]; sized=V.Smap.singleton column.c_id 180;
        data=(if windowed then Views_wire.VFlat {rows=["a"];count=2;previews=Hashtbl.create 0;qprops=[]}
              else full)};
      Views_table.table_el inst (V.get inst)) in
  Fun.protect ~finally:(fun () ->
    V.ops_ref := saved_ops;
    Platform.text_width_hook := measure;
    ignore (Lui_app.dispose app)) (fun () ->
    let wide = ref 204.5 in
    Platform.text_width_hook := (fun ~font_family:_ ~font_size:_ labels ->
      Some (List.fold_left (fun w label -> max w (match label with
        | "wide" | "wide.zip" -> !wide | "ignored" -> 700. | text when String.contains text '[' -> 700. | _ -> 32.)) 0. labels));
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let handle = List.find (fun id -> Lui_store.string_prop store id "style-class" =
      Some "ls-table-resize-handle") (Lui_store.preorder store) in
    let cell = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier" =
      Some !cell_id) (Lui_store.preorder store) in
    let width () = Lui_store.int_prop store cell "width" in
    let pointer x = Lui_protocol.{x;y=10.;button=0;modifiers=0;target_class=""} in
    let click x =
      ignore (Lui_app.dispatch_event app (PointerDown (handle,pointer 180.)));
      ignore (Lui_app.dispatch_event app (PointerUp (handle,pointer x)));
      ignore (Lui_app.flush app) in
    let parent id = Option.get (Lui_store.parent store id) in
    let header_width () = Lui_store.int_prop store (parent (parent handle)) "width" in
    ignore (Lui_app.dispatch_event app (PointerDown (handle, pointer 180.)));
    ignore (Lui_app.dispatch_event app (PointerMove (handle, pointer 220.)));
    ignore (Lui_app.flush app);
    check "The header and cells resize together before release"
      (header_width () = Some 220 && width () = Some 220);
    ignore (Lui_app.dispatch_event app (PointerCancel (handle, pointer 220.)));
    ignore (Lui_app.flush app);
    check "Cancelling restores the previous header and cell widths"
      (header_width () = Some 180 && width () = Some 180);
    if windowed then begin
      change_rows := true;
      click 180.; click 180.;
      check "A database change cancels an in-flight column fit" (width () = Some 180);
      change_rows := false
    end;
    click 180.;
    check "A single separator click leaves the query column alone" (width () = Some 180);
    click 181.;
    check "Double-click fits the widest query cell plus padding and divider" (width () = Some 222);
    click 160.;
    check "Dragging after fitting still resizes the query column" (width () = Some 202);
    click 180.; click 182.;
    check "A two-pixel drag after a click commits the manual width" (width () = Some 204);
    wide := 10.;
    click 180.; click 180.;
    check "A shorter column shrinks only as far as its header" (width () = Some 68);
    wide := 700.;
    click 180.; click 180.;
    check "Double-click respects the manual width limit" (width () = Some 500);
    wide := 10.;
    click 220.; click 180.;
    check "A drag against the width limit cannot start a double-click" (width () = Some 500)))

let () = test_table_column_fit ~file:true (Views_state.KTagPage "assets")
let () = test_table_column_fit ~windowed:true (Views_state.KTagPage "tag")
let () = List.iter (fun kind -> test_table_column_fit kind)
  [Views_state.KQuery {block_uuid="query"}; Views_state.KTagPage "tag";
   Views_state.KPropertyPage "property"]

let () = Native_embed.with_entry_lock (fun () ->
  let defaults lang =
    Code_mirror_options.effective_options ~line_wrap_override:None
      ~lang:(Code_mirror_options.normalize_lang lang)
      ~surface_read_only:false ~ignore_user_read_only:false in
  List.iter (fun name ->
    check "Canonical Lisp names keep default bracket matching"
      (defaults name).match_brackets) ["Clojure"; "ClojureScript"; "Scheme"];
  check "Calculator output stays aligned with input" (not (defaults "calc").line_wrapping))

let () = Native_embed.with_entry_lock (fun () ->
  let module S = Editor_state in
  let module V = Views_state in
  let store = Lui_store.create () in
  let backend = Lui_protocol.{backend_profile=generic_profile ();
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let previous = !Virt_list.table_windows and editor = !S.st
  and render = !Render_state.block_row_static in
  let scope = ref "" and renders = ref 0 in
  Virt_list.enable_table_windows ();
  Render_state.block_row_static := (fun ?highlight:_ ~collapse_scope ~persist_collapse:_ block ->
    incr renders;
    scope := collapse_scope;
    Lui_elements.text ~value:block.Model.block_title []);
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun ctx _ _ ->
      let sched = ctx.Lui_ui.ui_scheduler in
      S.st := Some (Signal.state sched S.initial);
      let inst = V.make ~sched ~kind:V.KLinkedRefs ~feature:"linked-references" ~owner:Wire.Nil in
      let state = V.get inst in
      Hashtbl.replace state.blocks "ref"
        (Wire.Map [Wire.kw "block/uuid", Wire.Uuid "ref";
                   Wire.kw "block/title", Wire.String "Reference body"]);
      Views_table.block_line {inst with V.virtualize=false} state "ref") in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    S.st := editor;
    Render_state.block_row_static := render;
    Virt_list.table_windows := previous) (fun () ->
    ignore (Lui_app.start app);
    let flush () = ignore (Lui_app.flush app) in
    flush ();
    let scroll ?(pin=false) y =
      let rect_of _ = Some (y, 73., 800) in
      if Virt_list.update_view_rows ~rect_of ~height:400. ~pinned:(fun _ -> pin) then flush ();
      check "A visible reference must mount before paint"
        (not (Virt_list.has_visible_spacer ~height:400. ~rect_of)) in
    let present () = List.exists (fun id ->
        Lui_store.string_prop store id "text" = Some "Reference body") (Lui_store.preorder store) in
    scroll 1200.;
    check "Offscreen references should not build block trees" (!renders = 0 && not (present ()));
    scroll 350.;
    check "A nearby reference must render" (!renders = 1 && present ());
    scroll 650.; scroll 350.;
    check "A short reversal must keep the mounted row" (!renders = 1);
    scroll ~pin:true 1200.;
    check "A focused control must retain its reference" (present ());
    let set_editor state = Signal.set (S.state ()) state; flush () in
    set_editor {S.initial with selection_scope = !scope; selected=S.String_set.singleton "ref"};
    scroll 1200.;
    check "An offscreen selection must retain its source scope" (present ());
    let editing = S.mk_editing ~uuid:"ref" ~scope:!scope ~buffer:"draft" ~base:"" () in
    set_editor {S.initial with editing=Some editing};
    scroll 1200.;
    check "An active editor must retain its reference" (present ());
    set_editor S.initial;
    scroll 1200.;
    let spacer () = not (present ()) && List.exists (fun id ->
        Lui_store.int_prop store id "min-height" = Some 73) (Lui_store.preorder store) in
    check "An evicted reference must retain its measured height" (spacer ());
    Lazy_children.export_windows_begin ();
    Fun.protect ~finally:(fun () -> Lazy_children.export_windows_end (); flush ()) (fun () ->
      flush ();
      check "PDF export must include offscreen references" (present ()));
    check "Export must restore the reference spacer" (spacer ());
    scroll 200.;
    check "A reference must remount on return" (present ()));
  print_endline "native linked reference viewport and export: OK")

let () = Native_embed.with_entry_lock (fun () ->
  let previous_host = !Host.host_op in
  let errors = ref [] and accepted = ref false in
  Ui_services.dom_on_document_event "ls:toast" (fun ev ->
    errors := ev.Ui_services.detail "key" :: !errors);
  Ui_services.dom_on_document_event "ls:toast-close" (fun ev ->
    let key = ev.Ui_services.detail "key" in
    errors := List.filter (fun k -> k = None || k <> key) !errors);
  Fun.protect ~finally:(fun () -> Host.host_op := previous_host) (fun () ->
    Host.host_op := (fun _ _ -> ());
    let pick fields =
      Browser_ui.open_file_picker ~directory:true (fun _ -> accepted := true);
      Platform.emit_event "files-picked" (Js.Json.JObject
        (("request", Js.Json.JNumber (float_of_int !Browser_ui.pick_req)) :: fields));
      Host.drain () in
    pick ["error", Js.Json.JString "Unreadable import path"];
    check "An invalid directory reports an import error" (List.length !errors = 1);
    pick ["cancelled", Js.Json.JBoolean true];
    check "Cancelling keeps the import error" (not !accepted && List.length !errors = 1);
    Ui_services.dom_dispatch_json "ls:toast" (Json.Object ["key", Json.String "unrelated"]);
    pick ["files", Js.Json.JArray [|Js.Json.JObject ["name", Js.Json.JString "note.md"]|]];
    check "A directory retry clears only the import error" (!accepted && !errors = [Some "unrelated"])))

let () =
  let store = Lui_store.create () in
  let backend = Lui_protocol.{ backend_profile = profile MacOS GenericHost;
    apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let app = Lui_app.create backend () (fun () _ -> ())
    (fun _ _ _ -> Lui_elements.column ~width:400 [
      Lui_elements.column ~height:20 []; Lui_elements.column ~height:20 [] ]) in
  let callback = Result.get_ok (Plugin_protocol.command_callback_id ~owner:923 ~slot:1) in
  let calls = ref 0 and clock = ref 0. in
  let project ~seconds:_ request =
    incr calls;
    if !calls = 1 then clock := 0.006;
    let frame x = Json.Object ["x", Number x; "y", Number 0.; "width", Number 200.; "height", Number 20.] in
    match Json.get "method" request with
    | Some (String "widths") -> Some (Json.Array [| Number 200.; Number 200. |])
    | _ -> Some (Json.Object ["height", Number 20.; "frames", Array [|frame 0.; frame 200.|]]) in
  let uninstall = Plugin_layout.install callback ~project in
  Fun.protect ~finally:(fun () -> uninstall (); ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let layout = Lui_layout.create () in
    let budget = Plugin_layout.create ~now:(fun () -> !clock) in
    let parent = List.find (fun id -> List.length (Lui_store.child_ids store id) = 2)
        (Lui_store.preorder store) in
    let right = List.nth (Lui_store.child_ids store parent) 1 in
    Lui_layout.set_custom_layout_provider layout (Some (fun id ->
      if id <> parent then None else Some {
        Lui_layout.sizing = (fun _ -> Lui.Custom_layout.Constrained);
        algorithm = (fun _ -> Plugin_layout.algorithm budget (Plugin_protocol.layout_token callback)) }));
    let invalidations = ref 0 in
    let frame () =
      Plugin_layout.begin_frame ~invalidate:(fun () -> incr invalidations; Lui_layout.invalidate layout) budget;
      Lui_layout.sync ~width:400. ~height:200. layout store;
      (Option.get (Lui_layout.rect layout right)).x in
    check "budget fallback stacks children" (frame () = 0.);
    check "same-width frame retries skipped placement" (frame () = 200.);
    check "retry reuses completed widths and settles" (frame () = 200. && !calls = 2 && !invalidations = 1))
