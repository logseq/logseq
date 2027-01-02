module U = Unicode_samples

(* Theme document and theme-kind manifest validation contracts. *)

let check label condition = if not condition then failwith label

let obj entries = Json.Object entries
let str s = Json.String s
let num n = Json.Number n
let arr values = Json.Array (Array.of_list values)

let ref_color token =
  obj [ "type", str "ref"; "token", str token ]

let valid_document =
  obj
    [ "specVersion", num 1.
    ; "appearance", str "adaptive"
    ; "shared", obj
        [ "colors", obj
            [ "text", obj [ "primary", str "#403f53" ]
            ; "accent", obj [ "primary", str "#2AA298" ]
            ]
        ; "typography", obj
            [ "body", obj
                [ "size", obj [ "px", num 16. ]
                ; "lineHeight", num 1.5
                ]
            ]
        ]
    ; "modes", obj
        [ "dark", obj
            [ "colors", obj
                [ "text", obj [ "primary", str "#d6deeb" ]
                ; "editor", obj [ "link", str "#82AAFF" ]
                ]
            ]
        ]
    ]

let expect_error label expected json =
  match Theme_document.validate json with
  | Ok _ -> failwith (label ^ ": unexpectedly valid")
  | Error error ->
      let name = Theme_document.error_name error in
      check (label ^ ": expected " ^ expected ^ ", got " ^ name)
        (String.length name >= String.length expected
         && String.sub name 0 (String.length expected) = expected)

let test_valid_merge () =
  match Theme_document.validate valid_document with
  | Error error -> failwith ("valid document rejected: " ^ Theme_document.error_detail error)
  | Ok document ->
      check "light inherits shared text"
        (Theme_document.value_at "colors.text.primary" document.Theme_document.light
         = Some (str "#403f53"));
      check "dark overrides shared text"
        (Theme_document.value_at "colors.text.primary" document.Theme_document.dark
         = Some (str "#d6deeb"));
      check "dark sparse tree keeps shared accent"
        (Theme_document.value_at "colors.accent.primary" document.Theme_document.dark
         = Some (str "#2AA298"))

let test_malformed () =
  let replace_tokens tokens =
    obj [ "specVersion", num 1.; "shared", tokens ]
  in
  expect_error "unknown token" "theme:unknown-token"
    (replace_tokens (obj [ "colors", obj [ "text", obj [ "invented", str "#fff" ] ] ]));
  expect_error "css strings rejected" "theme:invalid-value"
    (replace_tokens (obj [ "colors", obj [ "text", obj [ "primary", str "var(--evil)" ] ] ]));
  expect_error "length unit rejected" "theme:invalid-value"
    (replace_tokens (obj [ "layout", obj [ "blockPadding", obj [ "vw", num 2. ] ] ]));
  expect_error "asset escape rejected" "theme:invalid-asset"
    (obj
       [ "specVersion", num 1.
       ; "assets", obj
           [ "fonts", arr
               [ obj
                   [ "id", str "bad-font"; "family", str "Bad"
                   ; "path", str "../bad.woff2"; "weight", num 400.; "style", str "normal" ] ]
           ; "images", arr []
           ]
       ]);
  let cyclic =
    obj
      [ "specVersion", num 1.
      ; "shared", obj
          [ "colors", obj
              [ "accent", obj
                  [ "primary", ref_color "colors.accent.hover"
                  ; "hover", ref_color "colors.accent.primary" ] ] ]
      ]
  in
  expect_error "reference cycle rejected" "theme:reference-cycle" cyclic

let manifest_json entries = obj entries

let test_manifest_kind () =
  let base =
    [ "id", str "night-owl"; "name", str "Night Owl"; "version", str "1.0.0"
    ; "kind", str "theme" ]
  in
  List.iter (fun name ->
    let fields = ("name", str name) :: List.remove_assoc "name" base in
    match Plugin_manifest.validate (manifest_json fields) with
    | Ok manifest -> check "theme manifest preserves name" (manifest.name = name)
    | Error error -> failwith (Plugin_manifest.error_name error))
    [U.rare_nfd_emoji; U.rtl_spaced; U.indic_thai];
  (match Plugin_manifest.validate (manifest_json base) with
   | Error error -> failwith ("theme manifest rejected: " ^ Plugin_manifest.error_name error)
   | Ok manifest ->
       check "theme entry default"
         (match manifest.Plugin_manifest.kind with
          | Plugin_manifest.Theme { entry } -> entry = "theme.json"
          | _ -> false);
       check "theme has no main" (manifest.Plugin_manifest.main = ""));
  (match Plugin_manifest.validate (manifest_json (base @ [ "main", str "main.js" ])) with
   | Error (Plugin_manifest.Invalid_field "main") -> ()
   | _ -> failwith "theme manifest accepted main");
  (match Plugin_manifest.validate
           (manifest_json (base @ [ "capabilities", arr [ str "editor-read" ] ])) with
   | Error (Plugin_manifest.Invalid_field "capabilities") -> ()
   | _ -> failwith "theme manifest accepted capabilities");
  match Plugin_manifest.validate
          (manifest_json (base @ [ "capabilities", arr []; "entry", str "theme/theme.json" ])) with
  | Error error -> failwith ("theme custom entry rejected: " ^ Plugin_manifest.error_name error)
  | Ok manifest ->
      check "theme custom entry"
        (match manifest.Plugin_manifest.kind with
         | Plugin_manifest.Theme { entry } -> entry = "theme/theme.json"
         | _ -> false)


let test_compile_and_generation () =
  match Theme_document.validate valid_document with
  | Error error -> failwith ("valid compile input rejected: " ^ Theme_document.error_name error)
  | Ok document -> (
      match Theme_compile.compile document with
      | Error error -> failwith ("compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          check "compiled light primary" (compiled.Theme_compile.light_snapshot.Ui_theme.colors.foreground = "#403f53");
          check "compiled dark primary" (compiled.dark_snapshot.Ui_theme.colors.foreground = "#d6deeb");
          check "compiled dark link" (compiled.dark_snapshot.editor.link = "#82aaff");
          check "typography compiled" (compiled.light_snapshot.typography.page_text_size = "16px");
          let before = Ui_theme.active_theme_generation () in
          Ui_theme.install_theme ~theme_id:"test-theme" ?forced_mode:compiled.forced_mode
            ~light_snapshot:compiled.light_snapshot ~dark_snapshot:compiled.dark_snapshot ();
          check "generation changes atomically" (Ui_theme.active_theme_generation () = before + 1);
          check "active id" (Ui_theme.active_theme_id () = Some "test-theme");
          check "snapshot comes from theme" ((Ui_theme.snapshot Ui_theme.Dark).colors.foreground = "#d6deeb");
          Ui_theme.clear_active_theme ();
          check "clear restores builtin" ((Ui_theme.snapshot Ui_theme.Dark).colors.foreground <> "#d6deeb"))


(* The scene/compositor tokens compile into typed snapshot slots: the
   wallpaper paint resolves references to concrete colors, the veil keeps
   its alpha, and font assets travel with the compiled generation so the
   package store can register them while it is active. *)
let test_scene_compile () =
  let document =
    obj
      [ "specVersion", num 1.
      ; "appearance", str "adaptive"
      ; "assets", obj
          [ "fonts", arr
              [ obj
                  [ "id", str "writer-mono"; "family", str "Writer Mono"
                  ; "path", str "fonts/writer-mono.ttf"; "weight", num 400.; "style", str "normal" ] ]
          ; "images", arr []
          ]
      ; "shared", obj
          [ "colors", obj [ "accent", obj [ "primary", str "#2AA298" ] ]
          ; "typography", obj
              [ "body", obj [ "font", obj [ "asset", str "writer-mono"; "fallback", str "monospace" ] ] ]
          ]
      ; "modes", obj
          [ "dark", obj
              [ "scene", obj
                  [ "wallpaper", obj
                      [ "paint", obj
                          [ "type", str "linear-gradient"
                          ; "stops", arr
                              [ obj [ "color", str "#011627"; "offset", num 0. ]
                              ; obj [ "color", ref_color "colors.accent.primary"; "offset", num 1. ] ]
                          ]
                      ]
                  ; "veil", obj [ "type", str "mix"; "color", str "#000000"; "with", str "transparent"; "ratio", num 0.3 ]
                  ]
              ]
          ]
      ]
  in
  match Theme_document.validate document with
  | Error error -> failwith ("scene document rejected: " ^ Theme_document.error_detail error)
  | Ok validated -> (
      match Theme_compile.compile validated with
      | Error error -> failwith ("scene compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          check "linear wallpaper compiles"
            (match compiled.Theme_compile.dark_snapshot.Ui_theme.scene.wallpaper with
             | Ui_theme.Wallpaper_linear stops ->
                 Array.length stops = 2 && snd stops.(1) = "#2aa298"
             | _ -> false);
          check "veil keeps alpha"
            (compiled.dark_snapshot.scene.veil = Some "#0000004d");
          check "light without wallpaper stays empty"
            (compiled.light_snapshot.scene.wallpaper = Ui_theme.Wallpaper_none
             && compiled.light_snapshot.scene.veil = None);
          check "font assets travel with the generation"
            (match compiled.fonts with
             | [ font ] ->
                 font.Theme_document.font_path = "fonts/writer-mono.ttf"
                 && font.font_family = "Writer Mono"
             | _ -> false);
          check "font asset resolves the body family"
            (compiled.light_snapshot.typography.font_family = "Writer Mono");
          (* radial gradients compile into their own typed slot: the paint
             is never approximated, hosts without the primitive degrade to
             no wallpaper instead *)
          let radial =
            obj
              [ "specVersion", num 1.
              ; "shared", obj
                  [ "scene", obj
                      [ "wallpaper", obj
                          [ "paint", obj
                              [ "type", str "radial-gradient"
                              ; "stops", arr
                                  [ obj [ "color", str "#011627"; "offset", num 0. ]
                                  ; obj [ "color", str "#151a13"; "offset", num 1. ] ]
                              ]
                          ]
                      ]
                  ]
              ]
          in
          (match Theme_document.validate radial with
           | Error error -> failwith ("radial document rejected: " ^ Theme_document.error_detail error)
           | Ok radial_document -> (
               match Theme_compile.compile radial_document with
               | Error error -> failwith ("radial compile failed: " ^ Theme_compile.error_name error)
               | Ok radial_compiled ->
                   check "radial wallpaper stays typed"
                     (match radial_compiled.Theme_compile.light_snapshot.Ui_theme.scene.wallpaper with
                      | Ui_theme.Wallpaper_radial stops -> Array.length stops = 2
                      | _ -> false))))

let rec json_of_yojson (value : Yojson.Safe.t) : Json.t =
  match value with
  | `Null -> Json.Null
  | `Bool b -> Json.Bool b
  | `Int n -> Json.Number (float_of_int n)
  | `Float n -> Json.Number n
  | `String s -> Json.String s
  | `List items -> Json.Array (Array.of_list (List.map json_of_yojson items))
  | `Assoc entries -> Json.Object (List.map (fun (k, v) -> (k, json_of_yojson v)) entries)
  | `Intlit s -> (match float_of_string_opt s with Some n -> Json.Number n | None -> Json.Null)

let read_file path =
  let path = if Sys.file_exists path then path else Filename.concat "test/contracts" path in
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in_noerr ic)
    (fun () -> really_input_string ic (in_channel_length ic))

(* This fixture is the Night Owl demo package document. Keeping it in the
   validator suite makes the first real-world port a regression test rather
   than an example validated only by inspection. *)
let test_night_owl_fixture () =
  let json = json_of_yojson (Yojson.Safe.from_string (read_file "night-owl-theme.json")) in
  match Theme_document.validate json with
  | Error error -> failwith ("night owl fixture rejected: " ^ Theme_document.error_name error)
  | Ok document -> (
      match Theme_compile.compile document with
      | Error error -> failwith ("night owl compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          check "night owl dark canvas" (compiled.Theme_compile.dark_snapshot.Ui_theme.colors.background = "#011627");
          check "night owl dark link" (compiled.dark_snapshot.editor.link = "#82aaff");
          check "night owl light link" (compiled.light_snapshot.editor.link = "#4876d6");
          check "night owl font size" (compiled.light_snapshot.typography.page_text_size = "1em"))

(* Regression: a scale step referencing itself through the short alias
   (accent.1 instead of scales.accent.1) passed validation because the
   dependency edges never matched the canonical step paths, then looped
   forever in compile_color on the UI thread. *)
let test_scale_alias_cycle () =
  let scale steps =
    obj
      [ "specVersion", num 1.
      ; "shared", obj [ "scales", obj [ "accent", arr steps ] ]
      ]
  in
  let self_step =
    ref_color "accent.1" :: List.init 11 (fun _ -> str "#2aa298")
  in
  expect_error "self-referencing scale step alias rejected" "theme:reference-cycle"
    (scale self_step);
  let mutual_a =
    ref_color "neutral.1" :: List.init 11 (fun _ -> str "#2aa298")
  and mutual_b =
    ref_color "scales.accent.1" :: List.init 11 (fun _ -> str "#1d3b53")
  in
  let mutual =
    obj
      [ "specVersion", num 1.
      ; "shared", obj
          [ "scales", obj [ "accent", arr mutual_a; "neutral", arr mutual_b ] ]
      ]
  in
  expect_error "mutual scale step cycle rejected" "theme:reference-cycle" mutual


(* Regression: a mode overriding a shared length with a different unit
   deep-merged both unit keys into one object, which validate_length then
   rejected — valid themes never loaded. Leaf values replace atomically. *)
let test_mode_unit_replacement () =
  let doc =
    obj
      [ "specVersion", num 1.
      ; "shared", obj
          [ "typography", obj [ "body", obj [ "size", obj [ "px", num 16. ] ] ] ]
      ; "modes", obj
          [ "dark", obj
              [ "typography", obj [ "body", obj [ "size", obj [ "em", num 1.1 ] ] ] ] ]
      ]
  in
  match Theme_document.validate doc with
  | Error error ->
      failwith ("mode unit replacement rejected: " ^ Theme_document.error_name error
                ^ " — " ^ Theme_document.error_detail error)
  | Ok document ->
      check "dark size replaces rather than merges"
        (Theme_document.value_at "typography.body.size" document.Theme_document.dark
         = Some (obj [ "em", num 1.1 ]));
      check "light keeps shared size"
        (Theme_document.value_at "typography.body.size" document.Theme_document.light
         = Some (obj [ "px", num 16. ]))


(* Regression: references to omitted built-in roles raised out of compile
   because semantic_fallback omitted the role or supplied rgb()/rgba()
   host strings that parse_hex rejected. *)
let test_builtin_color_reference () =
  let doc token =
    obj
      [ "specVersion", num 1.
      ; "shared", obj
          [ "colors", obj [ "text", obj [ "primary", ref_color token ] ] ]
      ]
  in
  let compile_token token =
    match Theme_document.validate (doc token) with
    | Error error ->
        failwith ("builtin ref document rejected: " ^ Theme_document.error_name error)
    | Ok document -> (
        match Theme_compile.compile document with
        | Error error -> failwith ("builtin ref compile failed: " ^ Theme_compile.error_name error)
        | Ok compiled -> compiled.Theme_compile.light_snapshot.Ui_theme.colors.foreground)
  in
  check "border.focus reference resolves through rgba host default"
    (compile_token "colors.border.focus" = "#4285f480");
  check "editor.codeLineNumber reference resolves"
    (compile_token "colors.editor.codeLineNumber" = "#6f6a64");
  check "editor.codeActiveLine reference resolves"
    (compile_token "colors.editor.codeActiveLine" = "#f7f7f7")

(* Regression: a transparent-style theme with a light wallpaper gradient,
   an 8-digit-alpha veil and a transparent canvas in both modes. The
   application root background resolves var(--lx-gray-01) before
   --ls-primary-background-color, and the built-in light palette pins
   --lx-gray-01 to the opaque radix step #fcfcfc, so without the compile
   bridge the light scene wallpaper stayed invisible under a flat opaque
   canvas while dark — whose palette chains --lx-gray-01 to
   --ls-primary-background-color — composited correctly. *)
let test_transparent_scene_canvas () =
  let mode_scene wallpaper_stops veil =
    obj
      [ "colors", obj [ "surface", obj [ "canvas", str "#00000000" ] ]
      ; "scene", obj
          [ "wallpaper", obj
              [ "paint", obj
                  [ "type", str "linear-gradient"
                  ; "stops", arr
                      [ obj [ "color", str (fst wallpaper_stops); "offset", num 0. ]
                      ; obj [ "color", str (snd wallpaper_stops); "offset", num 1. ] ]
                  ]
              ]
          ; "veil", str veil
          ]
      ]
  in
  let document =
    obj
      [ "specVersion", num 1.
      ; "appearance", str "adaptive"
      ; "modes", obj
          [ "light", mode_scene ("#E8F5EE", "#C8E6D4") "#FFFFFF14"
          ; "dark", mode_scene ("#0A1F16", "#123324") "#06090629"
          ]
      ]
  in
  match Theme_document.validate document with
  | Error error -> failwith ("probe document rejected: " ^ Theme_document.error_name error ^ " " ^ Theme_document.error_detail error)
  | Ok validated -> (
      match Theme_compile.compile validated with
      | Error error -> failwith ("probe compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          let describe wallpaper =
            match wallpaper with
            | Ui_theme.Wallpaper_none -> "none"
            | Wallpaper_solid _ -> "solid"
            | Wallpaper_linear stops -> Printf.sprintf "linear(%d)" (Array.length stops)
            | Wallpaper_radial _ -> "radial"
            | Wallpaper_image _ -> "image"
          in
          check ("light wallpaper: " ^ describe compiled.Theme_compile.light_snapshot.Ui_theme.scene.wallpaper)
            (match compiled.Theme_compile.light_snapshot.Ui_theme.scene.wallpaper with
             | Ui_theme.Wallpaper_linear stops -> Array.length stops = 2
             | _ -> false);
          check ("dark wallpaper: " ^ describe compiled.dark_snapshot.scene.wallpaper)
            (match compiled.dark_snapshot.scene.wallpaper with
             | Ui_theme.Wallpaper_linear stops -> Array.length stops = 2
             | _ -> false);
          check "light veil keeps 8-digit hex alpha"
            (compiled.light_snapshot.scene.veil = Some "#ffffff14");
          check "dark veil keeps 8-digit hex alpha"
            (compiled.dark_snapshot.scene.veil = Some "#06090629");
          check "light canvas transparent" (compiled.light_snapshot.colors.background = "#00000000");
          check "dark canvas transparent" (compiled.dark_snapshot.colors.background = "#00000000");
          let gray01 overrides = List.assoc_opt "--lx-gray-01" overrides in
          check "light canvas bridges to lx-gray-01"
            (gray01 compiled.light_snapshot.palette_overrides = Some "#00000000");
          check "dark canvas bridges to lx-gray-01"
            (gray01 compiled.dark_snapshot.palette_overrides = Some "#00000000");
          (* End-to-end through the same layer resolution the host applies:
             the root view background chain must resolve to the transparent
             canvas in both modes, not the opaque radix step. *)
          let resolve_root_background mode snapshot =
            let palette = Ui_theme.css_palette mode ~accent:"logseq" in
            let table =
              Ui_theme_vars.resolve_layers ~root:palette.root ~body:palette.body
                ~application:palette.application
                ~overrides:(snapshot.Ui_theme.vars @ snapshot.palette_overrides)
            in
            Ui_theme_vars.substitute
              (fun name -> Hashtbl.find_opt table name)
              "var(--lx-gray-01, var(--ls-primary-background-color, hsl(var(--background))))"
          in
          check "light root background resolves transparent"
            (resolve_root_background Ui_theme.Light compiled.light_snapshot = Some "#00000000");
          check "dark root background resolves transparent"
            (resolve_root_background Ui_theme.Dark compiled.dark_snapshot = Some "#00000000"));
  (* a theme that does not define the canvas must not disturb the
     built-in scale step either *)
  match Theme_document.validate valid_document with
  | Error error -> failwith ("valid document rejected: " ^ Theme_document.error_name error)
  | Ok validated -> (
      match Theme_compile.compile validated with
      | Error error -> failwith ("compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          check "no canvas bridge without a canvas token"
            (List.assoc_opt "--lx-gray-01" compiled.Theme_compile.light_snapshot.Ui_theme.palette_overrides = None))

(* Regression: translucent portable theme surfaces (canvas, raised, elevated)
   must preserve alpha through --lui-* semantic tokens while keeping HSL
   channel format on --background/--secondary/--popover for callers that add
   their own slash alpha. *)
let test_translucent_semantic_surfaces () =
  let document =
    obj
      [ "specVersion", num 1.
      ; "appearance", str "adaptive"
      ; "shared", obj
          [ "colors", obj
              [ "surface", obj
                  [ "canvas", str "#00000000"
                  ; "raised", str "#22334480"
                  ; "elevated", str "#11223399"
                  ]
              ; "text", obj
                  [ "primary", str "#eef0f2cc"
                  ; "secondary", str "#99aabb80"
                  ]
              ; "border", obj
                  [ "primary", str "#ffffff40"
                  ; "focus", str "#4285f480"
                  ]
              ; "accent", obj
                  [ "primary", str "#3366ffcc"
                  ; "onAccent", str "#ffffffe6"
                  ]
              ]
          ]
      ]
  in
  let resolve_table mode (snapshot : Ui_theme.snapshot) =
    let palette = Ui_theme.css_palette mode ~accent:"logseq" in
    Ui_theme_vars.resolve_layers ~root:palette.root ~body:palette.body
      ~application:palette.application
      ~overrides:(snapshot.vars @ snapshot.palette_overrides)
  in
  let resolve_expr table expr =
    Ui_theme_vars.substitute (fun name -> Hashtbl.find_opt table name) expr
  in
  match Theme_document.validate document with
  | Error error ->
      failwith ("translucent theme rejected: " ^ Theme_document.error_name error)
  | Ok validated -> (
      match Theme_compile.compile validated with
      | Error error ->
          failwith ("translucent theme compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          List.iter
            (fun (mode_name, mode, (snapshot : Ui_theme.snapshot)) ->
              let table = resolve_table mode snapshot in
              let check_semantic token expected =
                let ref_expr = Option.get (Ui_theme.semantic_color_var token) in
                check (mode_name ^ " semantic " ^ token ^ " preserves alpha")
                  (resolve_expr table ref_expr = Some expected);
                check (mode_name ^ " --color-" ^ token ^ " preserves alpha")
                  (resolve_expr table ("var(--color-" ^ token ^ ")") = Some expected)
              in
              check_semantic "background" "#00000000";
              check_semantic "secondary" "#22334480";
              check_semantic "surface" "#22334480";
              check_semantic "popover" "#11223399";
              check_semantic "foreground" "#eef0f2cc";
              check_semantic "surface-foreground" "#eef0f2cc";
              check_semantic "muted-foreground" "#99aabb80";
              check_semantic "border" "#ffffff40";
              check_semantic "ring" "#4285f480";
              check_semantic "primary" "#3366ffcc";
              check_semantic "info" "#3366ffcc";
              check_semantic "primary-foreground" "#ffffffe6";
              check_semantic "info-foreground" "#ffffffe6";
              (* HSL channel aliases remain valid for slash-alpha callers. *)
              List.iter
                (fun (channel, slash) ->
                  let resolved = resolve_expr table ("hsl(var(" ^ channel ^ ") / " ^ slash ^ ")") in
                  check (mode_name ^ " " ^ channel ^ " keeps HSL channel format for slash alpha")
                    (match resolved with
                     | Some value ->
                         String.starts_with ~prefix:"hsl(" value
                         && not (String.contains value '#')
                         && String.contains value '%'
                         && String.contains value '/'
                     | None -> false))
                [ "--background", "0.9"
                ; "--secondary", "0.7"
                ; "--popover", "0.5"
                ; "--foreground", "0.8"
                ; "--border", "0.6"
                ];
              (* Built-in snapshots retain channel aliases without custom overrides. *)
              let builtin = Ui_theme.base_snapshot mode in
              check (mode_name ^ " builtin popover keeps hsl channel alias")
                (List.assoc_opt "--lui-popover" builtin.vars = Some "hsl(var(--popover))");
              check (mode_name ^ " builtin secondary keeps hsl channel alias")
                (List.assoc_opt "--lui-secondary" builtin.vars = Some "hsl(var(--secondary))");
              (* Overridden --lui-* keys appear exactly once in snapshot.vars. *)
              List.iter
                (fun key ->
                  let count =
                    List.length (List.filter (fun (name, _) -> name = key) snapshot.vars)
                  in
                  check (mode_name ^ " unique var " ^ key) (count = 1))
                [ "--lui-background"; "--lui-secondary"; "--lui-popover" ])
            [ "light", Ui_theme.Light, compiled.light_snapshot
            ; "dark", Ui_theme.Dark, compiled.dark_snapshot ]);
  (* A sparse theme omitting surface.elevated keeps the built-in channel alias. *)
  match Theme_document.validate valid_document with
  | Error error -> failwith ("valid document rejected: " ^ Theme_document.error_name error)
  | Ok validated -> (
      match Theme_compile.compile validated with
      | Error error -> failwith ("valid document compile failed: " ^ Theme_compile.error_name error)
      | Ok compiled ->
          check "sparse theme without surface.elevated keeps builtin popover alias"
            (List.assoc_opt "--lui-popover" compiled.light_snapshot.vars
             = Some "hsl(var(--popover))"))

let () =
  test_transparent_scene_canvas ();
  test_translucent_semantic_surfaces ();
  test_valid_merge ();
  test_malformed ();
  test_manifest_kind ();
  test_compile_and_generation ();
  test_scene_compile ();
  test_night_owl_fixture ();
  test_scale_alias_cycle ();
  test_mode_unit_replacement ();
  test_builtin_color_reference ()
