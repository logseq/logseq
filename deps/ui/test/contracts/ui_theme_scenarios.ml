(* Shared CSS ownership and application-token delivery contracts.
   Runs in byte/native and Melange after Ui_services_scenarios. *)

let check label condition = if not condition then failwith label

let eqs label a b =
  if a <> b then failwith (label ^ ": expected " ^ b ^ ", got " ^ a)

let find name vars = List.assoc_opt name vars

(* Shared source declarations required by application chrome. *)
let required_ls_names =
  [ "--ls-tag-text-opacity"
  ; "--ls-tag-text-hover-opacity"
  ; "--ls-page-text-size"
  ; "--ls-page-title-size"
  ; "--ls-main-content-max-width"
  ; "--ls-main-content-max-width-wide"
  ; "--ls-font-family"
  ; "--ls-scrollbar-width"
  ; "--ls-border-radius-low"
  ; "--ls-border-radius-medium"
  ; "--ls-headbar-height"
  ; "--ls-headbar-inner-top-padding"
  ; "--ls-left-sidebar-sm-width"
  ; "--ls-left-sidebar-nav-btn-size"
  ; "--ls-native-kb-height"
  ; "--ls-highlight-color-gray"
  ; "--ls-highlight-color-red"
  ; "--ls-highlight-color-yellow"
  ; "--ls-highlight-color-green"
  ; "--ls-highlight-color-blue"
  ; "--ls-highlight-color-purple"
  ; "--ls-highlight-color-pink"
  ; "--ls-active-primary-color"
  ; "--ls-active-secondary-color"
  ; "--ls-tertiary-border-color"
  ; "--ls-guideline-color"
  ; "--ls-title-text-color"
  ; "--ls-block-bullet-border-color"
  ; "--ls-block-bullet-color"
  ; "--ls-page-mark-color"
  ; "--ls-page-mark-bg-color"
  ; "--ls-scrollbar-foreground-color"
  ; "--ls-scrollbar-background-color"
  ; "--ls-scrollbar-thumb-hover-color"
  ; "--ls-pie-bg-color"
  ; "--ls-pie-fg-color"
  ; "--ls-header-button-background"
  ; "--ls-button-background-hsl"
  ; "--ls-button-background"
  ; "--ls-block-highlight-color"
  ]

(* vars-classic names rebound per data-color accent (colors.css) or
   chained via var() to one that is — the snapshot must NOT emit them
   as --ls-* literals; canonical --lx-* var(--ls-<name>) refs only. *)
let bound_ls =
  [ "--ls-primary-background-color"
  ; "--ls-secondary-background-color"
  ; "--ls-tertiary-background-color"
  ; "--ls-quaternary-background-color"
  ; "--ls-table-tr-even-background-color"
  ; "--ls-block-properties-background-color"
  ; "--ls-page-properties-background-color"
  ; "--ls-block-ref-link-text-color"
  ; "--ls-border-color"
  ; "--ls-secondary-border-color"
  ; "--ls-menu-hover-color"
  ; "--ls-primary-text-color"
  ; "--ls-secondary-text-color"
  ; "--ls-link-text-color"
  ; "--ls-link-text-hover-color"
  ; "--ls-link-ref-text-color"
  ; "--ls-link-ref-text-hover-color"
  ; "--ls-tag-text-color"
  ; "--ls-tag-text-hover-color"
  ; "--ls-slide-background-color"
  ; "--ls-selection-background-color"
  ; "--ls-selection-text-color"
  ; "--ls-page-checkbox-color"
  ; "--ls-page-checkbox-border-color"
  ; "--ls-page-blockquote-color"
  ; "--ls-page-blockquote-bg-color"
  ; "--ls-page-blockquote-border-color"
  ; "--ls-page-inline-code-bg-color"
  ; "--ls-page-inline-code-color"
  ; "--ls-cloze-text-color"
  ; "--ls-icon-color"
  ; "--ls-search-icon-color"
  ; "--ls-search-icon-hover-color"
  ; "--ls-a-chosen-bg"
  ; "--ls-focus-ring-color"
  ; "--ls-left-sidebar-text-color"
  ]

(* canonical-only tokens (no --ls-* legacy): elevation/overlay, status
   colors, component slots, typography, and LUI semantic names *)
let required_canonical =
  [ "--lx-overlay-color"
  ; "--lx-danger-color"
  ; "--lx-success-color"
  ; "--lx-warning-color"
  ; "--lx-dialog-surface"
  ; "--lx-panel-surface"
  ; "--lx-popup-surface"
  ; "--lx-menu-hover"
  ; "--lx-item-row-selected"
  ; "--lx-text-header"
  ; "--lx-text-row"
  ; "--lx-text-input"
  ; "--lx-weight-medium"
  ; "--lx-weight-bold"
  ; "--lui-background"
  ; "--lui-foreground"
  ; "--lui-border"
  ; "--lui-ring"
  ; "--lui-destructive"
  ; "--lui-radius"
  ; "--color-level-1"
  ; "--color-level-3"
  ; "--color-level-6"
  ]

let is_var_ref v =
  String.length v > 4
  && String.sub v 0 4 = "var("
  && String.get v (String.length v - 1) = ')'

let check_variant (snap : Ui_theme.snapshot) =
  let palette = Ui_theme.css_palette snap.mode ~accent:"logseq" in
  let stylesheet = palette.body @ palette.root in
  List.iter (fun name ->
      check ("stylesheet source for " ^ name)
        (match find name stylesheet with Some value -> value <> "" | None -> false);
      check ("stylesheet owns " ^ name) (find name snap.vars = None);
      let canonical = "--lx-" ^ String.sub name 5 (String.length name - 5) in
      check ("canonical source reference for " ^ name)
        (find canonical snap.vars = Some ("var(" ^ name ^ ")")))
    required_ls_names;
  (* accent-bound names: no --ls-* literal; canonical --lx-* ref only *)
  List.iter
    (fun name ->
      let canonical =
        "--lx-" ^ String.sub name 5 (String.length name - 5)
      in
      check ("no literal " ^ name) (find name snap.vars = None);
      check ("canonical ref " ^ canonical)
        (find canonical snap.vars = Some ("var(" ^ name ^ ")")))
    bound_ls;
  List.iter
    (fun name ->
      check ("canonical present " ^ name) (find name snap.vars <> None || find name stylesheet <> None))
    required_canonical;
  (* six levels, all set *)
  check "six color levels" (Array.length snap.levels = 6);
  Array.iter (fun v -> check "level nonempty" (v <> "")) snap.levels;
  (* component slots populated *)
  let c (n, (c : Ui_theme.component)) =
    check (n ^ " slots")
      (c.surface <> "" && c.foreground <> "" && c.border <> ""
       && c.hover <> "" && c.selected <> "")
  in
  List.iter c
    [ "dialog", snap.components.dialog
    ; "panel", snap.components.panel
    ; "popup", snap.components.popup
    ; "menu", snap.components.menu
    ; "item_row", snap.components.item_row
    ];
  (* typography scale the cmdk uses *)
  let t = snap.typography in
  eqs "header size" t.text_header "0.75rem";
  eqs "row size" t.text_row "0.875rem";
  eqs "input size" t.text_input "1.25rem";
  check "weights"
    (t.weight_light = 300 && t.weight_regular = 400
     && t.weight_medium = 500 && t.weight_bold = 700)

let run () =
  let light = Ui_theme.snapshot Ui_theme.Light
  and dark = Ui_theme.snapshot Ui_theme.Dark in
  check_variant light;
  check_variant dark;
  List.iter
    (fun (snapshot, background, border) ->
      check "background retains CSS HSL channels"
        (find "--background" ((Ui_theme.css_palette snapshot.Ui_theme.mode ~accent:"logseq").root) = Some background);
      check "border retains CSS HSL channels"
        (find "--border" ((Ui_theme.css_palette snapshot.Ui_theme.mode ~accent:"logseq").root) = Some border))
    [ (light, "0 0% 100%", "300 1% 92%");
      (dark, "192 100% 11%", "192 100% 14%") ];
  (* both variants emit the same var name set — mode flips can never
     leave stale names on the root *)
  let names (s : Ui_theme.snapshot) = List.map fst s.vars |> List.sort compare in
  eqs "same var names both modes" (String.concat "," (names light))
    (String.concat "," (names dark));
  (* and differ where they must *)
  check "background differs"
    (light.colors.background <> dark.colors.background);
  check "level-1 differs" (light.levels.(0) <> dark.levels.(0));
  (* delivery: apply pushes a mode-stamped wire snapshot through the
     installed services channel *)
  Ui_theme.apply "dark";
  (match !Ui_services_scenarios.last_theme_snapshot with
   | Some (snap : Ui_services.theme_snapshot) ->
       eqs "delivered mode" snap.mode "dark";
       check "delivered vars" (snap.vars <> [])
   | None -> failwith "apply did not deliver a snapshot");
  let tab_color () =
    let snap = Option.get !Ui_services_scenarios.last_theme_snapshot in
    List.assoc "--lx-active-tab-bg" snap.vars in
  let classic = tab_color () in
  Ui_theme.apply_accent "tomato";
  let tomato = tab_color () in
  check "Dark tabs track the neutral canvas of the chosen accent" (tomato <> classic);
  Ui_theme.apply "light";
  check "Accent tabs respond to the mode switch" (tab_color () <> tomato);
  Ui_theme.apply "dark";
  eqs "Dark accent survives a mode switch" (tab_color ()) tomato;
  Ui_theme.apply_accent "none";
  check "Uncolored tabs use the base palette" (tab_color () <> classic);
  Ui_theme.apply_accent "logseq";
  eqs "Restoring the classic accent restores the original tabs" (tab_color ()) classic;
  Ui_theme.apply "light";
  (match !Ui_services_scenarios.last_theme_snapshot with
   | Some snap -> eqs "delivered light mode" snap.mode "light"
   | None -> failwith "apply did not deliver a snapshot");
  (match (try ignore (Ui_theme.apply "sepia"); None with
          | Invalid_argument _ -> Some ()) with
   | Some () -> ()
   | None -> failwith "apply accepted an unknown mode");
  (* WCAG 2.1 contrast invariants: both built-in modes must meet normal-text
     and large/muted-text contrast against every paired surface, and
     Ui_theme.Contrast.ensure_contrast must lift broken low-contrast pairs
     while leaving passing colors untouched. *)
  let check_min_contrast label ~min fg bg =
    match Ui_theme.Contrast.contrast_ratio_css fg bg with
    | Some ratio ->
        if ratio +. 0.01 < min then
          failwith
            (Printf.sprintf "%s: contrast %.2f < %.2f (fg=%s, bg=%s)"
               label ratio min fg bg)
    | None ->
        failwith (Printf.sprintf "%s: unparseable colors (fg=%s, bg=%s)" label fg bg)
  in
  let check_mode_contrast mode_name (snap : Ui_theme.snapshot) =
    let c = snap.colors in
    let text_bgs =
      [ "background", c.background
      ; "background_raised", c.background_raised
      ; "background_sunken", c.background_sunken
      ; "surface_elevated", c.surface_elevated
      ]
    in
    List.iter
      (fun (bg_name, bg) ->
        check_min_contrast (mode_name ^ ".foreground on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_normal_text c.foreground bg;
        check_min_contrast (mode_name ^ ".foreground_strong on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_normal_text c.foreground_strong bg)
      text_bgs;
    List.iter
      (fun (bg_name, bg) ->
        check_min_contrast (mode_name ^ ".foreground_muted on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_large_text c.foreground_muted bg;
        check_min_contrast (mode_name ^ ".accent on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_large_text c.accent bg;
        check_min_contrast (mode_name ^ ".danger on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_large_text c.danger bg;
        check_min_contrast (mode_name ^ ".success on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_large_text c.success bg;
        check_min_contrast (mode_name ^ ".warning on " ^ bg_name)
          ~min:Ui_theme.Contrast.wcag_aa_large_text c.warning bg)
      [ "background", c.background
      ; "background_raised", c.background_raised
      ; "surface_elevated", c.surface_elevated
      ];
    check_min_contrast (mode_name ^ ".on_accent on accent")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text c.on_accent c.accent;
    check_min_contrast (mode_name ^ ".on_active on active")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text c.on_active c.active;
    check_min_contrast (mode_name ^ ".on_selection on selection")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text c.on_selection c.selection;
    (* Theme-harmonized workspace tab chrome & theme-invariant danger palette *)
    let var_of name =
      match find name snap.vars with
      | Some v -> v
      | None -> failwith (mode_name ^ " missing var " ^ name)
    in
    let tab_bg = var_of "--lx-active-tab-bg" in
    let tab_border = var_of "--lx-active-tab-border" in
    check_min_contrast (mode_name ^ ".active_tab_bg vs background")
      ~min:Ui_theme.Contrast.wcag_surface_step tab_bg c.background;
    check_min_contrast (mode_name ^ ".active_tab_bg vs background_raised")
      ~min:Ui_theme.Contrast.wcag_surface_step tab_bg c.background_raised;
    check_min_contrast (mode_name ^ ".active_tab_border vs background")
      ~min:Ui_theme.Contrast.wcag_tab_border tab_border c.background;
    check_min_contrast (mode_name ^ ".active_tab_border vs background_raised")
      ~min:Ui_theme.Contrast.wcag_tab_border tab_border c.background_raised;
    check_min_contrast (mode_name ^ ".active_tab_border vs active_tab_bg")
      ~min:Ui_theme.Contrast.wcag_tab_border tab_border tab_bg;
    let danger_bg = var_of "--lx-danger-bg" in
    let danger_bg_hover = var_of "--lx-danger-bg-hover" in
    let danger_text = var_of "--lx-danger-text" in
    let danger_fg = var_of "--lx-danger-foreground" in
    check_min_contrast (mode_name ^ ".danger_text on background")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text danger_text c.background;
    check_min_contrast (mode_name ^ ".danger_text on surface_elevated")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text danger_text c.surface_elevated;
    check_min_contrast (mode_name ^ ".danger_text on danger_bg")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text danger_text danger_bg;
    check_min_contrast (mode_name ^ ".danger_text on danger_bg_hover")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text danger_text danger_bg_hover;
    check_min_contrast (mode_name ^ ".danger_foreground on danger")
      ~min:Ui_theme.Contrast.wcag_aa_normal_text danger_fg c.danger;
    (* Every canonical Plugin_ui semantic color must map through Ui_theme
       and emit both --lui-* and --color-* custom properties in both modes. *)
    List.iter
      (fun token ->
        eqs (mode_name ^ ".semantic_color_var " ^ token)
          (Option.value (Ui_theme.semantic_color_var token) ~default:"<none>")
          ("var(--lui-" ^ token ^ ")");
        check (mode_name ^ " emits --lui-" ^ token)
          (find ("--lui-" ^ token) snap.vars <> None);
        eqs (mode_name ^ " emits --color-" ^ token)
          (Option.value (find ("--color-" ^ token) snap.vars) ~default:"<none>")
          ("var(--lui-" ^ token ^ ")"))
      Plugin_ui.semantic_colors;
    check (mode_name ^ " rejects unknown semantic_color_var")
      (Ui_theme.semantic_color_var "muted-fg" = None
       && Ui_theme.semantic_color_var "text-primary" = None
       && Ui_theme.semantic_color_var "surface-elevated" = None);
    (* Status foreground tokens calibrated for WCAG 2.1 AA normal-text contrast *)
    List.iter
      (fun (bg_var, fg_var) ->
        check_min_contrast (mode_name ^ "." ^ fg_var ^ " on " ^ bg_var)
          ~min:Ui_theme.Contrast.wcag_aa_normal_text (var_of fg_var) (var_of bg_var))
      [ "--lui-success", "--lui-success-foreground"
      ; "--lui-warning", "--lui-warning-foreground"
      ; "--lui-error", "--lui-error-foreground"
      ]
  in
  check_mode_contrast "light" light;
  check_mode_contrast "dark" dark;
  (* Contrast math & calibration unit checks *)
  (match Ui_theme.Contrast.contrast_ratio_css "#ffffff" "#000000" with
   | Some r -> check "white/black contrast is 21" (abs_float (r -. 21.0) < 0.01)
   | None -> failwith "white/black contrast parse failed");
  eqs "ensure_contrast preserves passing color"
    (Ui_theme.Contrast.ensure_contrast
       ~target:Ui_theme.Contrast.wcag_aa_normal_text
       ~background:"#002b36" "#dfdfdf")
    "#dfdfdf";
  let lifted =
    Ui_theme.Contrast.ensure_contrast
      ~target:Ui_theme.Contrast.wcag_aa_normal_text
      ~background:"#002b36" "#08404f"
  in
  check_min_contrast "ensure_contrast lifts low-contrast dark foreground"
    ~min:Ui_theme.Contrast.wcag_aa_normal_text lifted "#002b36";
  eqs "ensure_contrast leaves var() references untouched"
    (Ui_theme.Contrast.ensure_contrast
       ~target:Ui_theme.Contrast.wcag_aa_normal_text
       ~background:"#002b36" "var(--ls-primary-text-color)")
    "var(--ls-primary-text-color)";
  (* Built-in snapshots are cached lazily (physical identity across calls) *)
  check "base_snapshot Light is memoized"
    (Ui_theme.base_snapshot Ui_theme.Light == Ui_theme.base_snapshot Ui_theme.Light);
  check "base_snapshot Dark is memoized"
    (Ui_theme.base_snapshot Ui_theme.Dark == Ui_theme.base_snapshot Ui_theme.Dark);
  (* Calibration repairs a deliberately broken low-contrast color set *)
  let broken =
    { dark.colors with
      foreground = "#063340"
    ; foreground_muted = "#083a47"
    ; on_accent = dark.colors.accent
    }
  in
  let repaired = Ui_theme.calibrate_colors broken in
  check_min_contrast "calibrate_colors repairs broken foreground"
    ~min:Ui_theme.Contrast.wcag_aa_normal_text repaired.foreground repaired.background;
  check_min_contrast "calibrate_colors repairs broken foreground_muted"
    ~min:Ui_theme.Contrast.wcag_aa_large_text repaired.foreground_muted repaired.background;
  check_min_contrast "calibrate_colors repairs broken on_accent"
    ~min:Ui_theme.Contrast.wcag_aa_normal_text repaired.on_accent repaired.accent;
  (* Transparent custom canvas (#00000000) must not be treated as opaque black *)
  let transparent_light =
    { light.colors with background = "#00000000"; background_raised = "rgba(0, 0, 0, 0)" }
  in
  let transparent_vars = Ui_theme.workspace_vars_for Ui_theme.Light transparent_light in
  (match find "--lx-tab-hover-bg" transparent_vars with
   | Some hover_bg ->
       check_min_contrast "transparent light canvas keeps readable tab hover"
         ~min:Ui_theme.Contrast.wcag_aa_normal_text light.colors.foreground hover_bg
   | None -> failwith "missing --lx-tab-hover-bg")
