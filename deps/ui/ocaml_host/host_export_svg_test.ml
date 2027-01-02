module U = Unicode_samples

open Plugin_ui

let failures = ref []

let check name condition =
  if not condition then failures := name :: !failures

let contains needle haystack =
  let n = String.length needle and h = String.length haystack in
  let rec loop i =
    if i + n > h then false
    else if String.sub haystack i n = needle then true
    else loop (i + 1)
  in
  n = 0 || loop 0

let text_style ?(size = 16.) content color =
  Text { content; style = { size = Some size; weight = Some 300; line_height = Some 20.; color = Some color; mono = false; align = None } }

let test_canvas prefix =
  let canvas layout =
    Canvas
      { children =
          [| Canvas_path
               { key = "edge"; x = 2.; y = 3.;
                 commands = [| Move_to { x = 1.; y = 2. }; Line_to { x = 3.; y = 4. } |];
                 stroke = "#ff0000"; stroke_width = 1.5 }
           ; Canvas_node
               { key = "node"; x = 10.; y = 20.; measure = false;
                 child =
                   Button
                     { label = "node"; on_press = 1; on_navigate = None; navigation_target = false; variant = Ghost; icon = None;
                       children =
                         [| Column
                              { layout; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None; main = None; cross = None; background = None;
                                border_color = None; border_width = 0; corner_radius = 0;
                                shadow = false;
                                width = None; max_width = None; height = None; width_viewport = None; height_viewport = None; shrink = None;
                                children = [| text_style (prefix ^ "A&B<node>") "#112233" |] } |] } }
           |];
        background = Some "#445566"; offset_x = 10.; offset_y = 20.; scale = 2.;
        pan_enabled = false; zoom_enabled = false; cursor = None; on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
  in
  check "SVG rejects unavailable measured child frames"
    (Host_export_svg.render ~width:100. ~height:80. (canvas (Some "pair")) = None);
  let canvas = canvas None in
  let tree = Overlay { alignment = Center; children = [| Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } |] } in
  match Host_export_svg.render ~width:100. ~height:80. tree with
  | None ->
      check "nested canvas serializes" false
  | Some svg ->
      check "svg viewport" (contains "<svg" svg && contains "width=\"100\"" svg && contains "height=\"80\"" svg);
      check "canvas background" (contains "fill=\"#445566\"" svg);
      check "typed path serialized" (contains "<path" svg && contains "M2 4 L6 8" svg);
      check "viewport transform" (contains "translate(14 26)" svg);
      check "scaled stroke" (contains "stroke-width=\"3\"" svg);
      check "scaled text font serialized" (contains "font-size=\"32\"" svg && contains "font-weight=\"300\"" svg);
      check "text escaped" (contains (prefix ^ "A&amp;B&lt;node&gt;") svg);
      check "svg clipped to viewport" (contains "clip-path=\"url(#viewport)\"" svg);
      if !failures <> [] then begin
        prerr_endline svg;
        List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
        exit 1
      end;
      print_endline "host export svg ok"

let install_theme mode accent =
  let snapshot = Ui_theme.snapshot mode in
  Theme_vars.install_snapshot
    (Theme_vars.J.to_string
       (`Assoc
         [ "mode", `String (if mode = Ui_theme.Dark then "dark" else "light")
         ; "vars", `Assoc (List.map (fun (k, v) -> k, `String v) snapshot.vars)
         ]));
  Theme_vars.set_dark (mode = Ui_theme.Dark);
  Theme_vars.set_accent accent

let hex_of_scene (c : Lui_scene.color) =
  Printf.sprintf "#%02x%02x%02x" c.r c.g c.b

let test_semantic_tokens () =
  List.iter
    (fun mode ->
      let mode_name = if mode = Ui_theme.Dark then "dark" else "light" in
      List.iter
        (fun accent ->
          install_theme mode accent;
          List.iter
            (fun token ->
              let var_ref = Ui_theme.semantic_color_var token in
              check
                (Printf.sprintf "Ui_theme.semantic_color_var %s/%s/%s" mode_name accent token)
                (var_ref = Some ("var(--lui-" ^ token ^ ")"));
              let resolved = Theme_vars.color_of token in
              check
                (Printf.sprintf "Theme_vars.color_of resolves %s/%s/%s" mode_name accent token)
                (Option.is_some resolved);
              check
                (Printf.sprintf "Theme_vars.color_of matches --lui- %s/%s/%s" mode_name accent token)
                (resolved = Theme_vars.color_of ("var(--lui-" ^ token ^ ")"));
              check
                (Printf.sprintf "Theme_vars.color_of matches --color- %s/%s/%s" mode_name accent token)
                (resolved = Theme_vars.color_of ("var(--color-" ^ token ^ ")")))
            Plugin_ui.semantic_colors;
          check
            (Printf.sprintf "Theme_vars.color_of resolves transparent %s/%s" mode_name accent)
            (Theme_vars.color_of "transparent" = Some (Lui_scene.color 0 0 0 0)))
        [ "none"; "logseq"; "orange"; "blue" ])
    [ Ui_theme.Light; Ui_theme.Dark ];
  install_theme Ui_theme.Dark "logseq";
  let semantic_canvas =
    Canvas
      { children =
          [| Canvas_path
               { key = "edge"; x = 0.; y = 0.;
                 commands = [| Move_to { x = 0.; y = 0. }; Line_to { x = 10.; y = 10. } |];
                 stroke = "info"; stroke_width = 2. }
           ; Canvas_node
               { key = "card"; x = 4.; y = 4.; measure = false;
                 child =
                   Column
                     { layout = None; gap = 4; padding = 6; padding_horizontal = None;
                       padding_vertical = None; main = None; cross = None;
                       background = Some "popover"; border_color = Some "border";
                       border_width = 1; corner_radius = 4; shadow = false;
                       width = None; max_width = None; height = None;
                       width_viewport = None; height_viewport = None; shrink = None;
                       children =
                         [| text_style "Popover" "popover-foreground"
                          ; Circle { diameter = 12; fill = "muted"; stroke = Some "surface-raised"; stroke_width = 1. }
                         |] } }
          |];
        background = Some "surface"; offset_x = 0.; offset_y = 0.; scale = 1.;
        pan_enabled = false; zoom_enabled = false; cursor = None;
        on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
  in
  (match Host_export_svg.render ~width:120. ~height:90. semantic_canvas with
   | None -> check "semantic canvas serializes" false
   | Some svg ->
       let expect_hex label token attr_name =
         let c = Option.get (Theme_vars.color_of token) in
         check label (contains (Printf.sprintf "%s=\"%s\"" attr_name (hex_of_scene c)) svg)
       in
       expect_hex "svg resolves surface background" "surface" "fill";
       expect_hex "svg resolves popover fill" "popover" "fill";
       expect_hex "svg resolves border stroke" "border" "stroke";
       expect_hex "svg resolves popover-foreground text" "popover-foreground" "fill";
       expect_hex "svg resolves info path stroke" "info" "stroke";
       expect_hex "svg resolves muted circle fill" "muted" "fill";
       expect_hex "svg resolves surface-raised circle stroke" "surface-raised" "stroke");
  (* Portable theme with translucent raised & elevated surfaces preserves alpha
     through Theme_vars.color_of and SVG export while keeping HSL channel slash
     alpha working for callers like scrim and secondary buttons. *)
  let translucent_doc =
    Json.Object
      [ "specVersion", Json.Number 1.
      ; "appearance", Json.String "adaptive"
      ; "shared", Json.Object
          [ "colors", Json.Object
              [ "surface", Json.Object
                  [ "canvas", Json.String "#00000000"
                  ; "raised", Json.String "#22334480"
                  ; "elevated", Json.String "#11223399"
                  ]
              ]
          ]
      ]
  in
  let validated =
    match Theme_document.validate translucent_doc with
    | Ok doc -> doc
    | Error err -> failwith ("translucent portable theme rejected: " ^ Theme_document.error_name err)
  in
  let compiled =
    match Theme_compile.compile validated with
    | Ok res -> res
    | Error err -> failwith ("translucent portable theme compile failed: " ^ Theme_compile.error_name err)
  in
  let install_compiled mode (snap : Ui_theme.snapshot) =
    let palette = Ui_theme.css_palette mode ~accent:"logseq" in
    let resolved =
      Ui_theme_vars.resolve_layers ~root:palette.root ~body:palette.body
        ~application:palette.application ~overrides:(snap.vars @ snap.palette_overrides)
    in
    let vars = Hashtbl.fold (fun k v acc -> (k, `String v) :: acc) resolved [] in
    Theme_vars.install_snapshot
      (Theme_vars.J.to_string
         (`Assoc
           [ "mode", `String (if mode = Ui_theme.Dark then "dark" else "light")
           ; "vars", `Assoc vars
           ]));
    Theme_vars.set_dark (mode = Ui_theme.Dark)
  in
  install_compiled Ui_theme.Dark compiled.dark_snapshot;
  check "portable theme surface keeps raised RGBA alpha"
    (Theme_vars.color_of "surface" = Some (Lui_scene.color 0x22 0x33 0x44 0x80));
  check "portable theme secondary keeps raised RGBA alpha"
    (Theme_vars.color_of "secondary" = Some (Lui_scene.color 0x22 0x33 0x44 0x80));
  check "portable theme popover keeps elevated RGBA alpha"
    (Theme_vars.color_of "popover" = Some (Lui_scene.color 0x11 0x22 0x33 0x99));
  check "portable theme background keeps transparent canvas alpha"
    (Theme_vars.color_of "background" = Some (Lui_scene.color 0 0 0 0));
  check "portable theme keeps HSL channels for slash-alpha callers"
    (match Theme_vars.color_of "hsl(var(--secondary) / 0.7)", Theme_vars.color_of "scrim" with
     | Some sec, Some scrim -> sec.a > 170 && sec.a < 185 && scrim.a > 220
     | _ -> false);
  (match Host_export_svg.render ~width:120. ~height:90. semantic_canvas with
   | None -> check "translucent semantic canvas serializes" false
   | Some svg ->
       check "svg preserves translucent surface fill-opacity"
         (contains "fill=\"#223344\" fill-opacity=\"0.502\"" svg);
       check "svg preserves translucent popover fill-opacity"
         (contains "fill=\"#112233\" fill-opacity=\"0.6\"" svg));
  install_theme Ui_theme.Light "logseq";
  if !failures <> [] then begin
    List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
    exit 1
  end;
  print_endline "host export svg semantic tokens ok"

let () =
  List.iter test_canvas [""; (U.chinese ^ U.e_nfd ^ U.woman_technologist_medium); (U.hebrew ^ " " ^ U.devanagari ^ " " ^ U.yosh)];
  test_semantic_tokens ()
