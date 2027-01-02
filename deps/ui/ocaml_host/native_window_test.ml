open Lui_protocol

let check message condition = if not condition then failwith message
external blend_titlebar : unit -> unit = "logseq_native_titlebar_blend"
external input_chain : int -> bool = "logseq_native_input_chain"
external expose_unlocked : int -> unit = "logseq_native_test_expose_unlocked"
external install_menus : bool -> unit = "logseq_native_install_menus"
external menu_action : int -> bool -> unit = "logseq_native_test_menu_action"
external menu_key_action : int -> string -> int -> string -> int -> unit
  = "logseq_native_test_menu_key_action"
external titlebar_press : int -> float -> float -> bool * bool
  = "logseq_native_test_titlebar_press"
external client_hit : int -> int -> int -> bool = "logseq_native_test_client_hit"
external control_gesture : int -> float -> float -> bool * bool
  = "logseq_native_test_control_gesture"
external titlebar_click : int -> bool * bool * bool = "logseq_native_test_titlebar_click"

let menu_runtime_regression () =
  if Host_platform.is_macos then begin
    let calls = ref [] in
    Callback.register "ocaml_host_menu_command" (fun tag ->
      ignore (Sys.opaque_identity (Bytes.make 4096 'x'));
      Gc.minor ();
      calls := tag :: !calls;
      if tag = 101 then menu_action 102 false);
    install_menus true;
    menu_action 101 false;
    check "Nested menu dispatch lost its runtime lock" (!calls = [102;101]);
    menu_action 103 true;
    check "An idle menu action did not reacquire the runtime" (!calls = [103;102;101]);
    menu_action 104 false;
    Gc.minor ();
    check "Idle menu dispatch left the runtime in the wrong state" (!calls = [104;103;102;101]);
    let command=1 lsl 20 and shift=1 lsl 17 and caps=1 lsl 16 and alt=1 lsl 19 in
    List.iter (fun (tag,key,mods) ->
      calls := [];
      menu_key_action tag key mods (String.uppercase_ascii key) (mods lor caps);
      menu_key_action tag key mods key mods;
      check "Physical shortcuts handled by SDL must not dispatch menu commands twice" (!calls=[]);
      menu_action tag false;
      check "Direct menu actions must dispatch exactly once" (!calls=[tag]);
      calls := [];
      menu_key_action tag key mods "\r" 0;
      check "Keyboard menu navigation must still activate its action" (!calls=[tag]);
      calls := [];
      menu_key_action tag key mods key (mods lor alt);
      check "Unrelated modifier combinations must not suppress a menu action" (!calls=[tag]))
      [6,"z",command;7,"z",command lor shift;8,"x",command;
       9,"c",command;10,"v",command;11,"a",command;
       27,"w",command;28,"w",command lor shift];
    List.iter (fun (tag,key) ->
      calls := [];
      menu_key_action tag key command key command;
      check "OS and application menu shortcuts retain their dispatch" (!calls=[tag]))
      [5,"q";12,"f";14,"r";17,"w"];
    print_endline "native menu runtime boundary: OK"
  end
let physical_footprint () =
  let footprint,rss,peak = Native_window.memory_usage () in
  check "Native SDK memory sample has invalid physical, resident, or peak bytes"
    (footprint > 0 && rss > 0 && peak >= footprint);
  footprint

external window_opaque : int -> bool = "logseq_native_window_opaque"
external software_composite : int -> bytes = "logseq_native_software_composite"
external software_image_ids : int -> int array = "logseq_native_software_image_ids"
external has_sidebar_material : int -> bool = "logseq_native_has_sidebar_material"

let () =
  check "System theme availability must match the native platform"
    (Option.is_some (Native_window.prefers_dark ()) = Host_platform.is_macos);
  let open Sdl3.Sdl in
  let unreached name () = failwith ("Unexpected fallback call: " ^ name) in
  check "Omarchy dark overrides SDL, portal, and GNOME"
    (Native_window.resolve_linux_prefers_dark
       ~omarchy:(Some true)
       ~sdl_theme:system_theme_light
       ~portal:(unreached "portal")
       ~gnome_desktop:true
       ~gnome_dark:(unreached "gnome"));
  check "Omarchy light overrides SDL, portal, and GNOME"
    (not (Native_window.resolve_linux_prefers_dark
            ~omarchy:(Some false)
            ~sdl_theme:system_theme_dark
            ~portal:(unreached "portal")
            ~gnome_desktop:true
            ~gnome_dark:(unreached "gnome")));
  check "SDL dark takes precedence over portal and GNOME"
    (Native_window.resolve_linux_prefers_dark
       ~omarchy:None
       ~sdl_theme:system_theme_dark
       ~portal:(unreached "portal")
       ~gnome_desktop:true
       ~gnome_dark:(unreached "gnome"));
  check "SDL light takes precedence over portal and GNOME"
    (not (Native_window.resolve_linux_prefers_dark
            ~omarchy:None
            ~sdl_theme:system_theme_light
            ~portal:(unreached "portal")
            ~gnome_desktop:true
            ~gnome_dark:(unreached "gnome")));
  check "Portal dark resolves on non-GNOME desktops when SDL is unknown"
    (Native_window.resolve_linux_prefers_dark
       ~omarchy:None
       ~sdl_theme:system_theme_unknown
       ~portal:(fun () -> Some true)
       ~gnome_desktop:false
       ~gnome_dark:(unreached "gnome"));
  check "Portal light overrides GNOME fallback when SDL is unknown"
    (not (Native_window.resolve_linux_prefers_dark
            ~omarchy:None
            ~sdl_theme:system_theme_unknown
            ~portal:(fun () -> Some false)
            ~gnome_desktop:true
            ~gnome_dark:(unreached "gnome")));
  check "GNOME dark fallback applies when SDL and portal are unavailable"
    (Native_window.resolve_linux_prefers_dark
       ~omarchy:None
       ~sdl_theme:system_theme_unknown
       ~portal:(fun () -> None)
       ~gnome_desktop:true
       ~gnome_dark:(fun () -> true));
  check "GNOME light fallback applies when SDL and portal are unavailable"
    (not (Native_window.resolve_linux_prefers_dark
            ~omarchy:None
            ~sdl_theme:system_theme_unknown
            ~portal:(fun () -> None)
            ~gnome_desktop:true
            ~gnome_dark:(fun () -> false)));
  check "Non-GNOME desktop without portal resolves to light without querying GNOME"
    (not (Native_window.resolve_linux_prefers_dark
            ~omarchy:None
            ~sdl_theme:system_theme_unknown
            ~portal:(fun () -> None)
            ~gnome_desktop:false
            ~gnome_dark:(unreached "gnome")));
  let has_session_bus =
    match Sys.getenv_opt "DBUS_SESSION_BUS_ADDRESS" with
    | Some addr when addr <> "" -> true
    | _ -> false
  in
  if not has_session_bus then begin
    check "Portal color-scheme must be unavailable without a session bus"
      (Native_window.portal_prefers_dark () = None);
    if Host_platform.platform_code = 4 then
      check "Linux reduced-motion must default to false without a session bus"
        (not (Native_window.reduced_motion ()))
  end;
  print_endline "native system theme lookup: OK"

let software_memory_regression () =
  let sdl_ok = function Ok x -> x | Error (`Msg message) -> failwith message in
  sdl_ok (Lui_sdl3.init Lui_sdl3.Init.video);
  let window = sdl_ok (Lui_sdl3.create_window "Native software memory regression"
    ~w:1440 ~h:900 Lui_sdl3.Window.high_pixel_density) in
  let id = Lui_sdl3.get_window_id window in
  Native_window.software_begin id (2880,1800,64);
  let band = Bytes.make (2880*64*4) '\255' in
  let event = Lui_sdl3.Event.create () in
  let peak = ref 0 in
  for frame=0 to 119 do
    for index=0 to 28 do
      let y=index*64 in
      Native_window.software_tile id (y,min 64 (1800-y),2880*4,band)
    done;
    Native_window.software_present id;
    while Lui_sdl3.poll_event (Some event) do () done;
    let footprint,rss,lifetime_peak = Native_window.memory_usage () in
    peak := Int.max !peak lifetime_peak;
    check "Software presentation exceeded the external 200 MB safety limit"
      (footprint <= 200_000_000 && rss <= 200_000_000);
    Unix.sleepf (1. /. 120.)
  done;
  Printf.printf "Full-size software presentation peak: %d bytes\n%!" !peak;
  Native_window.software_dispose id;
  Lui_sdl3.destroy_window window;
  Lui_sdl3.quit ();
  check "Software presentation exceeded its 100 MB isolation budget"
    (!peak <= 100_000_000)

let software_band_compression_regression id =
  let width=2048 and height=131 and rows=64 in
  let budget_errors=ref [] in
  let budget message condition = if not condition then budget_errors := message :: !budget_errors in
  Native_window.software_begin id (width,height,rows);
  let pixel buffer at (b,g,r,a) =
    List.iteri (fun channel value -> Bytes.set buffer (at+channel) (Char.chr value)) [b;g;r;a] in
  let fill color =
    let result=Bytes.create (width*height*4) in
    for i=0 to width*height-1 do pixel result (i*4) color done;
    result in
  let upload expected =
    for index=0 to (height+rows-1)/rows-1 do
      let y=index*rows and count=min rows (height-index*rows) in
      Native_window.software_tile id (y,count,width*4,
        Bytes.sub expected (y*width*4) (count*width*4))
    done;
    Native_window.software_present id;
    Gc.full_major ();
    check "Compressed bands changed retained pixels"
      (Native_window.software_read id = expected);
    let actual=software_composite id in
    if actual <> expected then begin
      let first=ref 0 in
      while !first < Bytes.length expected && Bytes.get expected !first = Bytes.get actual !first do incr first done;
      Printf.eprintf "Composited band mismatch at byte %d: expected=%d actual=%d\n%!"
        !first (Char.code (Bytes.get expected !first)) (Char.code (Bytes.get actual !first));
      failwith "Compressed Core Animation layers changed displayed pixels"
    end in
  List.iter (fun color ->
    let expected=fill color in
    upload expected;
    let owned=Native_window.software_owned_bytes id in
    Printf.printf "Uniform band snapshot owned %d bytes\n%!" owned;
    budget "Uniform backgrounds allocate image backing storage" (owned = 0)
  ) [255,255,255,255;0,0,0,0;31,47,63,128;37,99,235,255;1,0,1,1;254,127,63,254];
  List.iter (fun (left,right) ->
    let expected=fill (31,47,63,128) in
    for y=0 to height-1 do
      for x=left to right-1 do
        pixel expected ((y*width+x)*4)
          (if y mod 3=0 then (0,0,0,0) else (7,y mod 97,19,128))
      done
    done;
    upload expected;
    let owned=Native_window.software_owned_bytes id in
    Printf.printf "Sparse band snapshot [%d,%d) owned %d bytes\n%!" left right owned;
    budget "Sparse band ownership includes uniform margins" (owned <= 131_072)
  ) [700,720;0,20;width-20,width];
  List.iter (fun (first,last,limit) ->
    let expected=fill (31,47,63,128) in
    for y=0 to height-1 do
      List.iter (fun left ->
        for x=left to left+19 do
          pixel expected ((y*width+x)*4)
            (if y mod 3=0 then (0,0,0,0) else (7,y mod 97,19,128))
        done
      ) [first;last]
    done;
    upload expected;
    let owned=Native_window.software_owned_bytes id in
    Printf.printf "Separated band snapshots [%d,%d] owned %d bytes\n%!" first last owned;
    budget "Separated content retains its empty horizontal gap" (owned <= limit)
  ) [0,width-20,131_072;100,width-120,147_456];
  List.iter (fun (outside,inside,opposite) ->
    List.iter (fun textured ->
      let expected=fill outside in
      for y=0 to height-1 do
        for x=600 to width-601 do
          pixel expected ((y*width+x)*4) inside
        done;
        for x=width-600 to width-1 do
          pixel expected ((y*width+x)*4) opposite
        done;
        if textured then List.iter (fun left ->
          for x=left to left+19 do
            pixel expected ((y*width+x)*4)
              (if y mod 3=0 then (0,0,0,0) else (7,y mod 97,19,128))
          done) [600;width-620]
      done;
      upload expected;
      let owned=Native_window.software_owned_bytes id in
      Printf.printf "Multicolor band textured=%b owned %d bytes\n%!" textured owned;
      budget "Different solid colors are retained as pixel images"
        (owned <= if textured then 147_456 else 0);
      let identities=software_image_ids id in
      upload expected;
      budget "Unchanged multicolor bands replace presentation resources"
        (software_image_ids id=identities);
      pixel expected ((65*width+width/2)*4) opposite;
      upload expected
    ) [false;true]
  ) [(127,127,127,255),(255,255,255,255),(127,127,127,255);
     (127,127,127,255),(255,255,255,255),(37,99,235,255);
     (31,47,63,128),(7,19,31,64),(0,0,0,0)];
  let stripes=Bytes.init (width*height*4) (fun i ->
    let x=(i/4) mod width in
    if i mod 4=3 then '\255' else Char.chr ((x*13+i mod 4*17) land 255)) in
  upload stripes;
  let dense=Bytes.init (width*height*4) (fun i ->
    if i mod 4=3 then '\255' else Char.chr ((i*13+i/width) land 255)) in
  upload dense;
  upload (fill (0,0,0,0));
  budget "Uniform replacement retains the previous dense images"
    (Native_window.software_owned_bytes id = 0);
  Native_window.software_dispose id;
  List.iter prerr_endline (List.rev !budget_errors);
  check "Software band memory regression" (!budget_errors = [])

let software_upload_budget () =
  let sdl_ok = function
    | Ok value -> value
    | Error (`Msg message) -> failwith message
  in
  sdl_ok (Lui_sdl3.init Lui_sdl3.Init.video);
  let window =
    sdl_ok
      (Lui_sdl3.create_window "Native software upload budget" ~w:1440 ~h:932
         Lui_sdl3.Window.hidden)
  in
  Fun.protect
    ~finally:(fun () ->
      Lui_sdl3.destroy_window window;
      Lui_sdl3.quit ())
    (fun () ->
      let id = Lui_sdl3.get_window_id window in
      let width = 2880 and height = 1864 and rows = 64 in
      Native_window.software_begin id (width, height, rows);
      Fun.protect
        ~finally:(fun () -> Native_window.software_dispose id)
        (fun () ->
          let within_budget = ref true in
          let measure label ~dense ~flat budget_ms =
            let tiles =
              Array.init 2 (fun frame ->
                  Bytes.init
                    (width * rows * 4)
                    (fun offset ->
                      let channel = offset mod 4 in
                      let x = offset / 4 mod width
                      and y = offset / (width * 4) in
                      let ink =
                        dense
                        || (not flat)
                           && ((x >= 200 && x < 224) || (x >= 2656 && x < 2680))
                      in
                      Char.chr
                        (if channel = 3 then 255
                         else if ink then
                           ((y * 13) + (channel * 17) + frame) land 127
                         else if x >= 224 && x < 2656 then 254 - frame
                         else 126 + frame)))
            in
            let samples = Array.make 40 0. in
            for frame = 0 to 43 do
              let tile = tiles.(frame mod 2) in
              let before = Unix.gettimeofday () in
              for band = 0 to ((height + rows - 1) / rows) - 1 do
                let y = band * rows in
                Native_window.software_tile id
                  (y, min rows (height - y), width * 4, tile)
              done;
              let elapsed = (Unix.gettimeofday () -. before) *. 1000. in
              Native_window.software_present id;
              if frame >= 4 then samples.(frame - 4) <- elapsed
            done;
            let pixels = Native_window.software_read id in
            check "Upload budget fixture changed the retained image size"
              (Bytes.length pixels = width * height * 4);
            for band = 0 to ((height + rows - 1) / rows) - 1 do
              let y = band * rows
              and count = min rows (height - (band * rows)) in
              check "Upload budget fixture changed retained pixels"
                (Bytes.sub pixels (y * width * 4) (count * width * 4)
                = Bytes.sub tiles.(1) 0 (count * width * 4))
            done;
            Array.sort Float.compare samples;
            let p95 = samples.(37) in
            Printf.printf
              "Native full-window %s upload p50=%.3f p95=%.3f ms (budget %.1f)\n\
               %!"
              label samples.(19) p95 budget_ms;
            within_budget := !within_budget && p95 <= budget_ms
          in
          (* Upload budgets reserve the rest of the 8.33 ms frame for rendering.
             Dense pixels also require immutable full-width surface copies. *)
          measure "sparse" ~dense:false ~flat:false 2.;
          measure "dense" ~dense:true ~flat:false 3.;
          measure "flat" ~dense:false ~flat:true 1.;
          check "Native band upload exceeds its frame-budget share"
            !within_budget;
          check "Native upload fixture exceeded the physical-memory guard"
            (physical_footprint () <= 200_000_000)))

let software_span_reuse_regression id =
  let width=2048 and height=151 and rows=64 in
  let errors=ref [] in
  let verify message condition = if not condition then errors:=message::!errors in
  List.iter (fun y0 ->
    Native_window.software_begin id (width,height,rows);
    let expected=Bytes.init (width*height*4) (fun index ->
      let channel=index mod 4 and x=(index/4) mod width and y=index/(width*4) in
      Char.chr (if channel=3 then 128 else
        if (x>=100 && x<120) || (x>=1900 && x<1920) then (y*13+channel*17) mod 127
        else 31)) in
    let upload y = Native_window.software_tile id
      (y,min rows (height-y),width*4,
       Bytes.sub expected (y*width*4) (min rows (height-y)*width*4)) in
    List.iter upload [0;64;128];Native_window.software_present id;
    let offset=(y0/rows)*5 in
    let initial=software_image_ids id in
    check "Span reuse fixture needs two separate image surfaces"
      (initial.(offset+3)<>0 && initial.(offset+4)<>0);
    List.iter (fun change ->
      let previous=Bytes.copy expected and before=software_image_ids id in
      (match change with
       | 0 | 1 ->
           let at=((y0+1)*width+(if change=0 then 105 else 1905))*4 in
           Bytes.set expected at (Char.chr ((Char.code (Bytes.get expected at)+1) mod 127))
       | 2 ->
           for y=y0 to min height (y0+rows)-1 do
             for x=100 to 129 do
               for channel=0 to 2 do
                 Bytes.set expected ((y*width+x)*4+channel)
                   (Char.chr (if x<110 then 31 else (y*13+channel*17) mod 127))
               done
             done
           done
       | 3 ->
           for y=y0 to min height (y0+rows)-1 do
             for x=130 to 1899 do
               Bytes.set expected ((y*width+x)*4) '\007'
             done
           done
       | 4 ->
           for y=y0 to min height (y0+rows)-1 do
             for x=110 to 139 do
               for channel=0 to 2 do
                 Bytes.set expected ((y*width+x)*4+channel)
                   (Char.chr (if x<120 then 31 else (y*13+channel*17) mod 127))
               done
             done
           done
       | 5 ->
           for y=y0 to min height (y0+rows)-1 do
             for x=140 to 149 do
               for channel=0 to 2 do
                 Bytes.set expected ((y*width+x)*4+channel)
                   (Char.chr ((y*13+channel*17) mod 127))
               done
             done
           done
       | 6 ->
           let at=(y0*width+120)*4 in
           Bytes.set expected at (Char.chr ((Char.code (Bytes.get expected at)+1) mod 127))
       | _ -> assert false);
      upload y0;
      let after=software_image_ids id in
      if change<>1 then
        verify "Changing the left span or background replaces the unchanged right image"
          (before.(offset+4)=after.(offset+4));
      if change=1 || change=3 || change=4 then
        verify "Changing the right span or background replaces the unchanged left image"
          (before.(offset+3)=after.(offset+3));
      if change<3 || change>=5 then
        verify "Changed image pixels or bounds keep their previous surface identity"
          (before.(offset+(if change=1 then 4 else 3))
           <>after.(offset+(if change=1 then 4 else 3)));
      check "A pending span update mutates the frame still owned by the compositor"
        (software_composite id=previous);
      Native_window.software_present id;
      check "Retaining unchanged image spans loses updated pixels"
        (software_composite id=expected && Native_window.software_read id=expected);
      check "Span reuse expands immutable surface ownership"
        (Native_window.software_owned_bytes id<=131_072)
    ) [0;1;2;3;4;5;6]
  ) [0;64;128];
  List.iter prerr_endline (List.rev !errors);
  check "Independent immutable image span reuse failed" (!errors=[]);
  print_endline "native independent immutable image spans: OK"

let software_scroll_raster_regression id =
  let open Lui_scene in
  let module Tiles = Lui_raster.Tile_renderer in
  let tiles = Tiles.create () and previous = Scroll_raster.create () in
  let bands = Native_window.scroll_bands () in
  let width = 128 and rows = Tiles.band_height in
  let mask_atlas = Atlas.create ~bpp:1 ~w:16 ~h:16 in
  let scene = create ~mask_atlas ~color_atlas:(Atlas.create ~bpp:4 ~w:8 ~h:8) in
  let white = color 255 255 255 255 and ink = color 30 60 90 255 in
  let zero = 0., 0., 0., 0. in
  let fill frect fcolor =
    Fill { frect; fcolor; fpaint=Solid; fradii=zero; fcontinuous=false; fgradient=zero;
           fcolor2=fcolor; fborder=zero; fborder_color=fcolor; fdashed=false;
           fwide=0; fopacity=1. } in
  let glyph = { gid=new_glyph_id (); gbox={gx=9.; gy=246.; gw=8.; gh=8.};
                gu=0; gv=0; guw=8; gvh=8; gcolor=ink; gwide=0;
                gcolored=false; gsubpixel=false; gthin=false } in
  let write_mask c =
    Atlas.put mask_atlas ~x:0 ~y:0 ~w:8 ~h:8 ~src:(Bytes.make 64 c) ~stride:8 in
  let offset = ref 0 in
  let frame ?(height=517) ?(selection=false) ?(header=32) dy =
    offset := !offset + dy;
    reset scene ~width ~height ~scale:1. ~clear:white;
    glyph.gbox.gy <- 246. -. float !offset;
    scene.glyphs <- [glyph];
    let items = List.init 40 (fun i ->
      fill (rect 26. (float (i*25 - !offset)) 60. 16.) (color i (i*4) 120 255)) in
    scene.ops <-
      [fill (rect 0. 0. (float width) (float header)) ink;
       Push_clip { crect=rect 0. (float header) (float width) (float (height-header));
                   cradii=zero; ccontinuous=false }] @ items @
      [Glyphs {gstart=0; gend=1; gpaint=Solid; gcolor=ink; gcolor2=ink;
               ggradient=zero; gwide2=0; gopacity=1.}] @
      (if selection then [fill (rect 6. 303. 90. 12.) (color 0 0 240 70)] else []) @
      [Pop_clip];
    Native_window.software_begin id (width, height, rows);
    let upload = Native_window.scroll_tiles bands id ~width ~height ~rows ~dy in
    let drawn = ref 0 in
    Scroll_raster.render ~workers:4 tiles previous ~dy ~phase:(Native_window.scroll_phase bands)
      scene ~emit:(fun y h image ->
        drawn := !drawn + h;
        upload (y,h,image.Lui_raster.Image.stride,image.pix));
    Native_window.software_present id;
    let expected = (Lui_raster.render ~workers:1 ~scene ()).pix in
    check "Scroll damage must agree with an independent full redraw"
      (Native_window.software_read id = expected && software_composite id = expected);
    !drawn in
  Fun.protect ~finally:(fun () -> Tiles.release tiles; Native_window.software_dispose id) (fun () ->
    write_mask '\255';
    ignore (frame 0);
    let drawn = frame 44 in
    check "A short scroll should leave the retained interior unrasterized"
      (drawn >= 44 && drawn < 200);
    ignore (frame ~selection:true 13);
    check "Window maintenance must preserve document-aligned bands" (frame ~selection:true 0 = 0);
    check "A second stationary paint must restore sparse damage" (frame ~selection:true 0 = 0);
    write_mask '\065';
    ignore (frame ~header:43 (-7));
    ignore (frame (-50));
    ignore (frame 264);
    ignore (frame (-264));
    ignore (frame ~height:364 11);
    ignore (frame 530);
    ignore (frame (-530)));
  print_endline "native partial scroll rasterization: OK"

let software_scroll_regression id =
  let width = 256 and height = 517 and rows = 32 in
  let stride = width * 4 and state = Native_window.scroll_bands () in
  let offset = ref 0 and previous = ref None in
  List.iter (fun dy ->
    let before = if !previous = None then [||] else software_image_ids id in
    Native_window.software_begin id (width, height, rows);
    let upload = Native_window.scroll_tiles state id ~width ~height ~rows ~dy in
    offset := !offset + dy;
    let expected = Bytes.init (height * stride) (fun i ->
      let x = i / 4 mod width and y = i / stride in
      let document_y = if y < 36 || x < 10 then 0 else y + !offset in
      Char.chr (if i mod 4 = 3 then 255 else (x + document_y) land 255)) in
    (* Workers can finish tiles out of order. *)
    for index = (height - 1) / rows downto 0 do
      let y = index * rows in
      let count = min rows (height - y) in
      upload (y, count, stride, Bytes.sub expected (y * stride) (count * stride))
    done;
    Option.iter (fun pixels ->
      check "A pending scroll changed the visible frame" (software_composite id = pixels))
      !previous;
    Native_window.software_present id;
    check "Scrolled layers disagree with fresh pixels"
      (Native_window.software_read id = expected && software_composite id = expected);
    if dy = 44 then begin
      let after = software_image_ids id in
      let image = 5 * 5 + 3 in
      check "A translated interior band should keep its IOSurface"
        (before.(image) <> 0 && before.(image) = after.(image - 5))
    end;
    previous := Some expected)
    [0; 44; -12; 1; -33; 264; -264; -17; 0; 768; -768]

let software_band_reuse_regression id =
  let width=2048 and height=131 and rows=64 in
  let errors=ref [] in
  let verify message condition = if not condition then errors := message :: !errors in
  Native_window.software_begin id (width,height,rows);
  let upload bytes =
    for index=0 to (height+rows-1)/rows-1 do
      let y=index*rows and count=min rows (height-index*rows) in
      Native_window.software_tile id (y,count,width*4,
        Bytes.sub bytes (y*width*4) (count*width*4))
    done in
  List.iter (fun pattern ->
    let expected=Bytes.init (width*height*4) (fun index ->
      let channel=index mod 4 and x=(index/4) mod width and y=index/(width*4) in
      let colored=pattern=2 || (pattern=1 && (x<20 || x>=width-20)) in
      Char.chr (if channel=3 then 128 else if colored then (x+y+channel*17) mod 128 else 31)) in
    upload expected;
    let ids=software_image_ids id in
    check "Software identity fixture did not allocate its snapshot" (Array.exists ((<>) 0) ids);
    for _=1 to 4 do
      upload expected;
      verify "Identical band replaced an immutable presentation image"
        (software_image_ids id=ids)
    done;
    Native_window.software_present id;
    check "Repeated uploads before presentation changed displayed pixels"
      (software_composite id=expected);
    check "Repeated uploads changed retained pixels" (Native_window.software_read id=expected);
    upload expected;
    verify "Identical presented bands replaced their resources" (software_image_ids id=ids);
    let before_update=software_image_ids id in
    (* Change the last pixel in the short final band, then upload it twice
       before presenting: an equal upload must preserve pending changes. *)
    Bytes.set expected (Bytes.length expected-4) '\007';
    let last_y=128 in
    let last=Bytes.sub expected (last_y*width*4) ((height-last_y)*width*4) in
    Native_window.software_tile id (last_y,height-last_y,width*4,last);
    let changed=software_image_ids id in
    check "Changed pixels retained every previous image identity" (changed<>before_update);
    Native_window.software_tile id (last_y,height-last_y,width*4,last);
    verify "A repeated pending update replaced its resources" (software_image_ids id=changed);
    for i=0 to 9 do
      verify "Updating the last band replaced an unrelated band" (changed.(i)=before_update.(i))
    done;
    Native_window.software_present id;
    check "A repeated pending update lost the changed final pixel"
      (software_composite id=expected && Native_window.software_read id=expected);
    let before_background=software_image_ids id in
    let at=(65*width+width/2)*4+1 in
    Bytes.set expected at (Char.chr ((Char.code (Bytes.get expected at)+1) mod 128));
    let middle=Bytes.sub expected (64*width*4) (64*width*4) in
    Native_window.software_tile id (64,64,width*4,middle);
    let changed_background=software_image_ids id in
    check "Changed background pixels retained every previous identity"
      (changed_background<>before_background);
    Native_window.software_tile id (64,64,width*4,middle);
    verify "A repeated background update replaced its resources"
      (software_image_ids id=changed_background);
    Native_window.software_present id;
    check "A repeated background update lost its changed pixel"
      (software_composite id=expected && Native_window.software_read id=expected)
  ) [0;1;2];
  List.iter prerr_endline (List.rev !errors);
  check "Immutable software band reuse failed" (!errors=[]);
  print_endline "native immutable software band reuse: OK"

let software_scene_replay ~tiled path duration =
  let scene : Lui_scene.t = In_channel.with_open_bin path Marshal.from_channel in
  let sdl_ok = function Ok x -> x | Error (`Msg message) -> failwith message in
  sdl_ok (Lui_sdl3.init Lui_sdl3.Init.video);
  let window = sdl_ok (Lui_sdl3.create_window "Native scene replay"
    ~w:1440 ~h:900 Lui_sdl3.Window.high_pixel_density) in
  let id = Lui_sdl3.get_window_id window in
  let rows = if tiled then Lui_raster.Tile_renderer.band_height else scene.height in
  Native_window.software_begin id (scene.width,scene.height,rows);
  let upload_seconds = ref 0. in
  let upload y height (image : Lui_raster.Image.t) =
    let before = Unix.gettimeofday () in
    Native_window.software_tile id (y,height,image.stride,image.pix);
    upload_seconds := !upload_seconds +. (Unix.gettimeofday () -. before) in
  let draw,release =
    if tiled then begin
      let renderer = Lui_raster.Tile_renderer.create () in
      ((fun () -> Lui_raster.Tile_renderer.render ~workers:4 renderer scene
          ~emit:(fun area image -> upload area.Lui_scene.y0 (area.y1-area.y0) image)),
       (fun () -> Lui_raster.Tile_renderer.release renderer))
    end else begin
      let renderer = Lui_raster.Renderer.create () in
      ((fun () ->
          ignore (Lui_raster.Renderer.render ~workers:4 renderer scene);
          upload 0 scene.height (Lui_raster.Renderer.image renderer)),
       (fun () -> Lui_raster.Renderer.release renderer))
    end in
  let glyphs = scene.glyphs in
  let event = Lui_sdl3.Event.create () in
  let started = Unix.gettimeofday () in
  let capacity = int_of_float (Float.ceil (duration *. 120.)) + 1 in
  let samples = Array.make capacity 0.
  and draw_samples = Array.make capacity 0.
  and present_samples = Array.make capacity 0. in
  let frame = ref 0 and peak = ref 0 in
  while Unix.gettimeofday () -. started < duration do
    scene.glyphs <- List.map (fun (glyph : Lui_scene.glyph) ->
      { glyph with
        gbox = { glyph.gbox with gy = glyph.gbox.gy -. float (!frame mod 10) } })
      glyphs;
    Lui_scene.touch scene;
    let before = Unix.gettimeofday () in
    upload_seconds := 0.;
    draw ();
    let drawn = Unix.gettimeofday () in
    Native_window.software_present id;
    let presented = Unix.gettimeofday () in
    check "Scene replay exceeded its paced sample capacity" (!frame < capacity);
    samples.(!frame) <- (presented -. before) *. 1000.;
    draw_samples.(!frame) <- (drawn -. before -. !upload_seconds) *. 1000.;
    present_samples.(!frame) <- (presented -. drawn +. !upload_seconds) *. 1000.;
    while Lui_sdl3.poll_event (Some event) do () done;
    let footprint,rss,lifetime_peak = Native_window.memory_usage () in
    peak := Int.max !peak lifetime_peak;
    check "Scene replay exceeded the external 200 MB safety limit"
      (footprint <= 200_000_000 && rss <= 200_000_000);
    incr frame;
    let remaining = 1. /. 120. -. (Unix.gettimeofday () -. before) in
    if remaining > 0. then Unix.sleepf remaining
  done;
  let percentile p values =
    let values = Array.sub values 0 !frame in
    Array.sort Float.compare values;
    values.(int_of_float (p *. float (Array.length values-1))) in
  Printf.printf "Native OCaml %s %dx%d replay tiled=%b frames=%d seconds=%.3f physical_peak=%d visible=%b\n\
                 total p50=%.3f p95=%.3f p99=%.3f draw_p95=%.3f present_p95=%.3f\n%!"
    Sys.ocaml_version scene.width scene.height tiled !frame (Unix.gettimeofday () -. started) !peak
    (Native_window.presentable id) (percentile 0.5 samples) (percentile 0.95 samples)
    (percentile 0.99 samples) (percentile 0.95 draw_samples) (percentile 0.95 present_samples);
  Native_window.software_dispose id;
  release ();
  Lui_sdl3.destroy_window window;
  Lui_sdl3.quit ()

let expose_notification_child () =
  let sdl_ok = function Ok value -> value | Error (`Msg message) -> failwith message in
  sdl_ok (Lui_sdl3.init Lui_sdl3.Init.video);
  let window=sdl_ok (Lui_sdl3.create_window "Native expose notification regression"
    ~w:64 ~h:64 Lui_sdl3.Window.hidden) in
  let ready=Atomic.make 0 in
  Native_window.install window (fun () ->
    Atomic.incr ready;
    Thread.delay 0.002);
  let notifier=Thread.create (fun () ->
    for turn=1 to 20 do
      while Atomic.get ready < turn do Thread.yield () done;
      ignore (Bridge.notify_event_loop ())
    done) () in
  for _=1 to 20 do expose_unlocked (Lui_sdl3.get_window_id window) done;
  Thread.join notifier;
  check "Expose notifications lost a repaint" (Atomic.get ready=20);
  Native_window.dispose window;
  Lui_sdl3.destroy_window window;
  Lui_sdl3.quit ()

let expose_notification_regression () =
  let child=Unix.create_process Sys.executable_name
    [|Sys.executable_name;"--expose-notification"|] Unix.stdin Unix.stdout Unix.stderr in
  let deadline=Unix.gettimeofday () +. 5. in
  let rec wait () =
    match Unix.waitpid [Unix.WNOHANG] child with
    | 0,_ when Unix.gettimeofday () < deadline -> Unix.sleepf 0.01; wait ()
    | 0,_ ->
      Unix.kill child Sys.sigkill;
      ignore (Unix.waitpid [] child);
      failwith "Native expose and mailbox notification deadlocked"
    | _,status -> check "Native expose notification child failed" (status=Unix.WEXITED 0)
  in
  wait ();
  print_endline "native expose and mailbox lock ordering: OK"

let () =
  if Array.length Sys.argv=2 && Sys.argv.(1)="--expose-notification" then begin
    expose_notification_child ();
    exit 0
  end

let () =
  if Array.length Sys.argv = 4 &&
    (Sys.argv.(1) = "--software-replay" || Sys.argv.(1) = "--software-tile-replay") then begin
    software_scene_replay ~tiled:(Sys.argv.(1) = "--software-tile-replay")
      Sys.argv.(2) (float_of_string Sys.argv.(3));
    exit 0
  end

let () =
  if Array.length Sys.argv = 7 && Sys.argv.(1)="--compare-software-capture" then begin
    let path = Sys.argv.(2) in
    let scene : Lui_scene.t = In_channel.with_open_bin path Marshal.from_channel in
    let captured = In_channel.with_open_bin (path ^ ".bgra") In_channel.input_all in
    check "Captured backing dimensions must match the scene"
      (String.length captured = scene.width * scene.height * 4);
    let x = int_of_string Sys.argv.(3) and y = int_of_string Sys.argv.(4)
    and width = int_of_string Sys.argv.(5) and height = int_of_string Sys.argv.(6) in
    check "Pixel comparison must remain inside the captured viewport"
      (x >= 0 && y >= 0 && width > 0 && height > 0
       && x+width <= scene.width && y+height <= scene.height);
    let renderer = Lui_raster.Renderer.create () in
    ignore (Lui_raster.Renderer.render ~workers:4 renderer scene);
    let expected = Lui_raster.Renderer.image renderer in
    let mismatched = ref 0 and maximum = ref 0 in
    for row=y to y+height-1 do
      for column=x to x+width-1 do
        let source=row*scene.width*4+column*4
        and target=row*expected.stride+column*4 in
        let delta = ref 0 in
        for channel=0 to 3 do
          delta := max !delta (abs (Char.code captured.[source+channel]
            - Char.code (Bytes.get expected.pix (target+channel))))
        done;
        maximum := max !maximum !delta;
        if !delta > 2 then incr mismatched
      done
    done;
    Lui_raster.Renderer.release renderer;
    Printf.printf "native backing comparison: %d/%d pixels differ, max channel delta=%d\n%!"
      !mismatched (width*height) !maximum;
    check "Native backing pixels must match direct rendering of the captured scene"
      (!mismatched=0);
    exit 0
  end

let () =
  if Array.length Sys.argv = 2 && Sys.argv.(1) = "--software-upload-budget" then begin
    software_upload_budget ();
    exit 0
  end

let () =
  if Array.length Sys.argv = 2 && Sys.argv.(1) = "--software-memory" then begin
    software_memory_regression ();
    exit 0
  end

let () =
  if Host_platform.is_macos then begin
    expose_notification_regression ();
    let status = Unix.system (Filename.quote Sys.executable_name ^ " --software-memory") in
    check "Cold full-size software presentation memory regression"
      (status = Unix.WEXITED 0)
  end;
  let store = Lui_store.create () in
  let nodes = Host_interaction.geometry_nodes () in
  let apply ops =
    let batch = { generation=1; ops } in
    Lui_store.apply_batch store batch;
    Host_interaction.update_geometry_nodes nodes store batch in
  let drag_regions rect_of =
    Native_window.drag_regions ~candidates:nodes.drag_candidates
      ~store ~rect_of ~scale:2. ~blocked:[] in
  apply
    [CreateNode (1, Row); SetProp (1, DataAttrs, StringValue {|{"data-window-titlebar":"true"}|});
     CreateNode (2, Button); InsertChild (1,2,0)];
  let rect_of = function
    | 1 -> Lui_scene.rect 0. 0. 800. 96.
    | 7 -> Lui_scene.rect 100. 16. 200. 64.
    | 5 -> Lui_scene.rect 16. 160. 64. 64.
    | 6 -> Lui_scene.rect 350. 16. 100. 64.
    | _ -> Lui_scene.rect 16. 16. 64. 64. in
  let regions = drag_regions rect_of in
  apply [CreateNode (5,Button);InsertChild (1,5,1)];
  check "An outliner button below the header must not update native drag regions"
    (drag_regions rect_of = regions);
  let draggable regions x y =
    let rec find i =
      if i = Array.length regions then false
      else if x >= regions.(i+1) && y >= regions.(i+2)
        && x < regions.(i+1) +. regions.(i+3)
        && y < regions.(i+2) +. regions.(i+4) then regions.(i)=1.
      else find (i+5) in find 0 in
  check "Header button became a window drag area" (not (draggable regions 20. 20.));
  check "Header blank space cannot drag the window" (draggable regions 200. 20.);
  apply [CreateNode (6,Row); InsertChild (1,6,2); SetProp (6,PointerCapture,BoolValue true)];
  check "A workspace tab must receive the pointer instead of dragging the window"
    (not (draggable (drag_regions rect_of) 200. 20.));
  apply [RemoveProp (6,PointerCapture)];
  check "Releasing the pointer region restores titlebar dragging"
    (draggable (drag_regions rect_of) 200. 20.);
  apply [CreateNode (7,Slider); InsertChild (1,7,3)];
  check "The recent days slider receives drags in the titlebar"
    (not (draggable (drag_regions rect_of) 80. 20.));
  check "Document content became a window drag area" (not (draggable regions 200. 100.));
  apply
    [CreateNode (3,Box);InsertChild (1,3,1);CreateNode (4,Box);InsertChild (3,4,0);
     SetProp (4,PressEnabled,BoolValue true)];
  let overlay_rect id=if id=3 || id=4 then Lui_scene.rect 0. 0. 800. 600. else rect_of id in
  let active = drag_regions overlay_rect in
  check "An active shade lets its covered titlebar drag the window" (not (draggable active 200. 20.));
  apply [SetProp (3,Inert,BoolValue true)];
  let inactive = drag_regions overlay_rect in
  check "An inert retained shade blocks titlebar dragging" (draggable inactive 200. 20.);
  let sdl_ok = function Ok x -> x | Error (`Msg message) -> failwith message in
  sdl_ok (Lui_sdl3.init Lui_sdl3.Init.video);
  let window = sdl_ok (Lui_sdl3.create_window "Native window regression"
      ~w:400 ~h:300 Lui_sdl3.Window.(hidden + resizable)) in
  Native_window.set_drag_regions (Lui_sdl3.get_window_id window) regions;
  if Sys.win32 then begin
    let id = Lui_sdl3.get_window_id window in
    let width, height = Lui_sdl3.get_window_size window in
    check "The Windows resize frame must not consume the scrollbar"
      (client_hit id (width - 5) 100 && client_hit id (width - 1) 100
       && client_hit id 100 (height - 1));
    check "Titlebar space must still drag the window" (not (client_hit id 200 20))
  end;
  if Host_platform.is_macos then begin
    List.iter (fun (x,y,expected) ->
      let draggable, background = titlebar_press (Lui_sdl3.get_window_id window) x y in
      check "Titlebar presses must use their origin, not the previous hover region"
        (draggable = expected && not background))
      [200.,20.,true;20.,20.,false;200.,20.,true;8.,8.,false;
       39.,39.,false;200.,100.,false];
    let id = Lui_sdl3.get_window_id window in
    Native_window.set_drag_regions id [|0.;100.;8.;32.;32.;1.;0.;0.;400.;48.|];
    let locked, restored = control_gesture id 120. 20. in
    check "AppKit must not move the window during a control press" locked;
    check "Mouse release must restore the window's original movability" restored;
    Native_window.set_drag_regions id regions;
    let pressed, small_motion, cancelled = titlebar_click id in
    check "A stationary titlebar press must not move the window" pressed;
    check "Pointer jitter must not start a titlebar drag" small_motion;
    check "Titlebar release must cancel its pending drag and retain the movement threshold" cancelled;
    print_endline "native titlebar click threshold, ownership and gesture lock: OK"
  end;
  check "An invisible window is eligible for rendering"
    (not (Native_window.presentable (Lui_sdl3.get_window_id window)));
  if Host_platform.is_macos then begin
    check "SDL listener is missing before titlebar customization"
      (input_chain (Lui_sdl3.get_window_id window));
    blend_titlebar ();
    check "Titlebar customization detached SDL's mouse event responder"
      (input_chain (Lui_sdl3.get_window_id window));
    let window_id = Lui_sdl3.get_window_id window in
    check "Titlebar customization must preserve opaque window composition"
      (window_opaque window_id);
    check "Titlebar customization must preserve the application sidebar surface"
      (not (has_sidebar_material window_id));
    software_band_compression_regression window_id;
    software_band_reuse_regression window_id;
    software_scroll_regression window_id;
    software_scroll_raster_regression window_id;
    software_span_reuse_regression window_id;
    Native_window.software_begin window_id (17,131,64);
    let band = Bytes.make (17 * 64 * 4) '\255' in
    List.iter (fun y ->
      Native_window.software_tile window_id (y,min 64 (131-y),17*4,band)) [0;64;128];
    check "Uniform pixel snapshots allocate IOSurface storage"
      (Native_window.software_owned_bytes window_id = 0);
    Bytes.fill band 0 (Bytes.length band) '\000';
    Gc.full_major ();
    check "Software image still references the caller's reusable band"
      (Bytes.get (Native_window.software_read window_id) 0 = '\255');
    Native_window.software_present window_id;
    check "Software view detached SDL's input responder" (input_chain window_id);
    check "Software view intercepts native mouse gestures"
      (not (Native_window.software_hit window_id));
    Native_window.software_begin window_id (9,73,64);
    check "Software resize retained old full-size images"
      (Native_window.software_owned_bytes window_id = 0);
    let resized = Bytes.make (9 * 64 * 4) '\128' in
    List.iter (fun y ->
      Native_window.software_tile window_id (y,min 64 (73-y),9*4,resized)) [0;64];
    check "Software resize has incomplete pixels"
      (Native_window.software_read window_id = Bytes.make (9*73*4) '\128');
    Native_window.software_present window_id;
    let update = Bytes.init (9*64*4) (fun i -> Char.chr ((i*13+7) land 255)) in
    Native_window.software_tile window_id (64,9,9*4,update);
    let expected = Bytes.make (9*73*4) '\128' in
    Bytes.blit update 0 expected (9*64*4) (9*9*4);
    Bytes.fill update 0 (Bytes.length update) '\000';
    Native_window.software_present window_id;
    check "Partial software update lost unchanged bands or borrowed mutable bytes"
      (Native_window.software_read window_id = expected);
    Native_window.software_begin window_id (9,73,64);
    Native_window.software_present window_id;
    check "An unchanged software frame lost its retained pixels"
      (Native_window.software_read window_id = expected);
    Native_window.software_dispose window_id;
    check "Software disposal retained pixel ownership"
      (Native_window.software_owned_bytes window_id = 0);
    let width,height = Lui_sdl3.get_window_size_in_pixels window in
    let before_metal = physical_footprint () in
    let renderer = match Lui_metal.init_window (Lui_sdl3.unsafe_ptr_of_window window) with
      | Ok renderer -> renderer | Error message -> failwith message in
    let errors = ref [] in
    let verify message condition = if not condition then errors := message :: !errors in
    let cold_peak = ref (physical_footprint ()) in
    for _ = 1 to 5 do
      Unix.sleepf 0.1;
      cold_peak := Int.max !cold_peak (physical_footprint ())
    done;
    Printf.printf "Invisible Metal initialization added %d physical bytes\n%!"
      (!cold_peak - before_metal);
    verify "Invisible Metal initialization exceeds its 20 MB memory budget"
      (!cold_peak - before_metal <= 20_000_000);
    verify "Native window retains a third drawable"
      (Lui_metal.drawable_count renderer = 2);
    verify "Window initialization allocates a duplicate frame target"
      (Lui_metal.owned_target_bytes renderer = 0);
    verify "Window initialization reserves full-sized drawables before its first frame"
      (Lui_metal.drawable_size renderer = Some (1,1));
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:8 ~h:8)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:8 ~h:8) in
    scene.width <- width; scene.height <- height;
    scene.clear <- Lui_scene.color 255 0 0 255;
    Lui_metal.render renderer scene;
    let before = Lui_metal.read_frame renderer ~w:width ~h:height in
    verify "Window rendering retains a duplicate frame target"
      (Lui_metal.owned_target_bytes renderer = 0);
    Lui_metal.trim renderer;
    Lui_metal.trim renderer;
    verify "Idle window retains full-sized spare drawables"
      (Lui_metal.drawable_size renderer = Some (1,1));
    verify "Trimming discarded the rendered frame"
      (Lui_metal.read_frame renderer ~w:width ~h:height = before);
    scene.clear <- Lui_scene.color 0 255 0 255;
    Lui_metal.render renderer scene;
    verify "Rendering after idle did not restore the original drawable size"
      (Lui_metal.drawable_size renderer = Some (width,height));
    let restored = Lui_metal.read_frame renderer ~w:width ~h:height in
    verify "Rendering after idle did not update the complete frame"
      (Bytes.get restored 1 = '\255' && Bytes.get restored (Bytes.length restored - 3) = '\255');
    Lui_metal.trim renderer;
    scene.width <- width / 2; scene.height <- height / 2;
    Lui_metal.render renderer scene;
    verify "Resize after idle retained old drawable dimensions"
      (Lui_metal.drawable_size renderer = Some (scene.width,scene.height));
    ignore (Lui_metal.read_frame renderer ~w:scene.width ~h:scene.height);
    verify "Window resize allocates a duplicate frame target"
      (Lui_metal.owned_target_bytes renderer = 0);
    Lui_metal.release renderer;
    List.iter prerr_endline (List.rev !errors);
    check "Native drawable memory regression" (!errors = [])
  end;
  Lui_sdl3.start_text_input window;
  let input = Native_window.text_input window in
  Native_window.hold_pointer input true;
  Native_window.request_text_input input false;
  check "Focus loss changes the AppKit responder between mouse down and up"
    (Lui_sdl3.is_text_input_active window);
  Native_window.hold_pointer input false;
  check "Text input remains active after the pointer gesture finishes"
    (not (Lui_sdl3.is_text_input_active window));
  Native_window.hold_pointer input true;
  Native_window.request_text_input input true;
  Native_window.request_text_input input false;
  Native_window.hold_pointer input false;
  check "A cancelled focus transition starts stale text input"
    (not (Lui_sdl3.is_text_input_active window));
  let other = sdl_ok (Lui_sdl3.create_window "Independent text input"
      ~w:64 ~h:64 Lui_sdl3.Window.hidden) in
  Fun.protect ~finally:(fun () -> Lui_sdl3.destroy_window other) (fun () ->
    Lui_sdl3.start_text_input other;
    Native_window.request_text_input input true;
    Native_window.request_text_input input false;
    check "One window stopped another window's text input"
      (Lui_sdl3.is_text_input_active other);
    check "The owning window failed to stop text input"
      (not (Lui_sdl3.is_text_input_active window));
    Lui_sdl3.stop_text_input other);
  let repaints = ref 0 in
  Native_window.install window (fun () -> incr repaints);
  Lui_sdl3.push_expose_event window;
  check "Live resize waits for the blocked polling loop before painting" (!repaints=1);
  let foreign = Thread.create (fun () -> Lui_sdl3.push_expose_event window) () in
  Thread.join foreign;
  check "A foreign SDL thread entered the window repaint callback" (!repaints=1);
  expose_unlocked (Lui_sdl3.get_window_id window);
  check "An idle expose failed to reacquire the runtime before repainting" (!repaints=2);
  Native_window.install window (fun () ->
    incr repaints;
    ignore (Sys.opaque_identity (Bytes.make 128 'x'));
    Lui_sdl3.push_expose_event window);
  expose_unlocked (Lui_sdl3.get_window_id window);
  check "A nested expose reentered the current repaint" (!repaints=3);
  Gc.minor ();
  Native_window.dispose window;
  Lui_sdl3.push_expose_event window;
  expose_unlocked (Lui_sdl3.get_window_id window);
  check "Disposed window retained its live resize callback" (!repaints=3);
  menu_runtime_regression ();
  Lui_sdl3.destroy_window window;
  Lui_sdl3.quit ();
  print_endline "native window drag and live resize: OK"


let () =
  let module S = Lui_sdl3 in
  let module I = Lui_window.Input in
  let old_mods = S.get_mod_state () in
  Fun.protect ~finally:(fun () -> S.set_mod_state old_mods) (fun () ->
    let failures = ref [] in
    let expect name condition = if not condition then failures := name :: !failures in
    let event kind = S.Event.of_event (S.Event.make kind) in
    let key state ~down keymod =
      let payload = S.Event.{scancode=S.Scancode.lshift; keycode=0; modified_keycode=0; keymod; repeat=false} in
      Native_window.input_of_event state
        (event (if down then S.Event.Key_down payload else S.Event.Key_up payload)) in
    let mouse state ~down =
      let payload = S.Event.{x=216.25; y=342.5; button=1; clicks=1} in
      Native_window.input_of_event state
        (event (if down then S.Event.Mouse_button_down payload else S.Event.Mouse_button_up payload)) in
    let text state = Native_window.input_of_event state (event (S.Event.Text_input "x")) in
    let wheel state = Native_window.input_of_event state (event (S.Event.Mouse_wheel (1.25, 2.5))) in
    let mods = function
      | Some (I.Button_down (_,_,_,_,m) | I.Button_up (_,_,_,m)
              | I.Wheel_mods (_,_,m)) -> m
      | _ -> failwith "Expected a pointer input" in
    let state = Native_window.input_state ~keymod:0 ~mac:Host_platform.is_macos in
    let mac_state = Native_window.input_state ~keymod:0 ~mac:true in
    let layout_key keymod scancode letter modified =
      let payload = S.Event.{scancode; keycode=Char.code letter;
                             modified_keycode=Char.code modified; keymod; repeat=false} in
      match Native_window.input_of_event mac_state (event (S.Event.Key_down payload)) with
      | Some (I.Key_down (I.Other sc,_,_)) -> sc
      | _ -> failwith "Expected a letter"
    in
    let w = S.Scancode.a + 22 in
    expect "AZERTY Command+W became Undo" (layout_key S.Kmod.gui S.Scancode.z 'w' 'w' = w);
    expect "AZERTY Command+Shift+Z became Close Window"
      (layout_key (S.Kmod.gui lor S.Kmod.shift) w 'z' 'Z' = S.Scancode.z);
    expect "AZERTY Control+W became Undo"
      (layout_key S.Kmod.ctrl S.Scancode.z 'w' 'w' = w);
    expect "Dvorak-QWERTY Command+W uses the Command layout"
      (layout_key S.Kmod.gui S.Scancode.z 'z' 'w' = w);
    expect "Dvorak Control+Option+B keeps the Dvorak letter"
      (layout_key (S.Kmod.ctrl lor S.Kmod.alt) (S.Scancode.a + 13) 'b' '#'
       = S.Scancode.a + 1);
    expect "Typing lost its physical key" (layout_key 0 w 'z' 'z' = w);
    expect "SDL3 pointer coordinates lost their fractional precision"
      (match mouse state ~down:true with
       | Some (I.Button_down (x,y,_,_,_)) -> x = 216.25 && y = 342.5
       | _ -> false);
    expect "SDL3 wheel deltas lost their fractional precision"
      (match wheel state with
       | Some (I.Wheel_mods (x,y,_)) -> x = 1.25 && y = 2.5
       | _ -> false);
    (* SDL has already pumped the later release, but the application's
       dequeue position is still before it. *)
    S.set_mod_state 0;
    ignore (key state ~down:true S.Kmod.lshift);
    expect "Queued Shift mouse-down loses its modifier to a later release"
      (mods (mouse state ~down:true)).I.shift;
    expect "Queued Shift mouse-up loses its modifier to a later release"
      (mods (mouse state ~down:false)).I.shift;
    expect "Document pointer events disagree with the queued Shift state"
      (Native_window.current_modifiers state).I.shift;
    ignore (key state ~down:false 0);
    S.set_mod_state S.Kmod.lshift;
    expect "A released modifier leaks from future global state into a click"
      (not (mods (mouse state ~down:false)).I.shift);
    expect "A released modifier leaks into document pointer events"
      (not (Native_window.current_modifiers state).I.shift);
    S.set_mod_state 0;
    ignore (key state ~down:true S.Kmod.lctrl);
    expect "A queued Ctrl shortcut also inserts its committed text"
      (text state = None);
    expect "A queued modified wheel reads future keyboard state"
      (mods (wheel state)).I.ctrl;
    ignore (key state ~down:false 0);
    S.set_mod_state S.Kmod.lctrl;
    expect "Plain typing after release is suppressed by a future Ctrl press"
      (text state = Some (I.Text_input "x"));
    S.set_mod_state 0;
    ignore (key state ~down:true (S.Kmod.lctrl lor S.Kmod.ralt));
    expect "AltGr text must remain admissible" (text state = Some (I.Text_input "x"));
    ignore (key state ~down:true S.Kmod.lgui);
    expect "A queued Meta shortcut also inserts its committed text" (text state = None);
    let initial = Native_window.input_state ~keymod:S.Kmod.lshift ~mac:Host_platform.is_macos in
    expect "The initial held modifier is not preserved"
      (mods (mouse initial ~down:true)).I.shift;
    let loss = event (S.Event.Window (Focus_lost, 0, 0)) in
    ignore (Native_window.input_of_event initial loss);
    S.set_mod_state S.Kmod.lshift;
    expect "Focus loss leaves a stale modifier on later input"
      (not (mods (mouse initial ~down:false)).I.shift);
    let gain = event (S.Event.Window (Focus_gained, 0, 0)) in
    ignore (Native_window.input_of_event initial gain);
    expect "Focus gain does not recover a modifier held outside the window"
      (mods (mouse initial ~down:true)).I.shift;
    List.iter prerr_endline (List.rev !failures);
    check "Native queued input modifier semantics" (!failures = []));
  print_endline "native queued input modifiers: OK"

let () =
  let open Lui_sdl3.Scancode in
  let actions editing = Native_window.selection_items ~editing ~label:Fun.id in
  let copy = c, "ui/copy" and all = a, "editor/select-all" in
  check "Reading selection cannot mutate text" (actions false = [copy; all]);
  check "Editor selection routes native editing shortcuts"
    (actions true = [x, "editor/cut"; copy; v, "editor/paste"; all]);
  let events = ref [] in
  let note action = events := action :: !events in
  List.iter (Native_window.selection_action ~copy:(fun () -> note `Copy)
    ~select_all:(fun () -> note `Select_text) ~clipboard:(fun action -> note (`Clipboard action)))
    [x; v; c; a; a; 0];
  check "Repeated Select All stays in the text selection and dismissal does nothing"
    (List.rev !events = [`Clipboard `Cut; `Clipboard `Paste; `Copy; `Select_text; `Select_text])
