(* Resolve the shared CSS palette and application tokens for native paint.
   Custom properties compute before inheritance, as on Web:
   https://www.w3.org/TR/css-variables-1/#cycles *)

module J = Yojson.Safe

let light_vars : (string, string) Hashtbl.t = Hashtbl.create 16
let dark_vars : (string, string) Hashtbl.t = Hashtbl.create 16
let light_dirty = ref true
let dark_dirty = ref true
let light_overrides : (string, string) Hashtbl.t = Hashtbl.create 256
let dark_overrides : (string, string) Hashtbl.t = Hashtbl.create 256
let mode : Lui_theme.mode ref = ref Lui_theme.Light
let dark_atomic = Atomic.make false
let accent = ref "logseq"
let code_uses_radix = ref false
let generation = ref 0
let resolution_revision = ref 0

let raw_vars_of_mode = function
  | Lui_theme.Dark -> dark_vars
  | Lui_theme.Light -> light_vars

let dirty_of_mode = function
  | Lui_theme.Dark -> dark_dirty
  | Lui_theme.Light -> light_dirty

let overrides_of_mode = function
  | Lui_theme.Dark -> dark_overrides
  | Lui_theme.Light -> light_overrides

include Ui_theme_vars

let rebuild mode =
  let palette =
    Ui_theme.css_palette
      (match mode with
      | Lui_theme.Light -> Ui_theme.Light
      | Dark -> Ui_theme.Dark)
      ~accent:!accent
  in
  let overrides = Hashtbl.fold (fun name value values -> (name, value) :: values)
    (overrides_of_mode mode) [] in
  let application = resolve_layers ~root:palette.root ~body:palette.body
    ~application:palette.application ~overrides in
  let table = raw_vars_of_mode mode in
  Hashtbl.reset table;
  Hashtbl.iter (Hashtbl.replace table) application;
  dirty_of_mode mode := false;
  incr resolution_revision

let ensure_mode mode =
  if !(dirty_of_mode mode) then rebuild mode

let vars_of_mode mode =
  ensure_mode mode;
  raw_vars_of_mode mode

let set_dark is_dark =
  let next = if is_dark then Lui_theme.Dark else Lui_theme.Light in
  if next <> !mode then incr generation;
  mode := next;
  Atomic.set dark_atomic is_dark

let current_dark () = Atomic.get dark_atomic

let set_accent value =
  if not (List.mem value Ui_theme_css.accents) then
    invalid_arg ("Unknown theme accent: " ^ value);
  if value <> !accent then begin
    accent := value;
    light_dirty := true;
    dark_dirty := true;
    incr resolution_revision;
    incr generation
  end

let set_var name value =
  if Hashtbl.find_opt (overrides_of_mode !mode) name <> Some value then begin
    Hashtbl.replace (overrides_of_mode !mode) name value;
    rebuild !mode;
    incr generation
  end

let install_snapshot payload =
  let open J.Util in
  let snapshot = J.from_string payload in
  let mode =
    match Ui_theme.mode_of_string (snapshot |> member "mode" |> to_string) with
    | Ui_theme.Light -> Lui_theme.Light
    | Ui_theme.Dark -> Lui_theme.Dark
  in
  let overrides = overrides_of_mode mode in
  Hashtbl.reset overrides;
  snapshot |> member "vars" |> to_assoc
  |> List.iter (fun (name, value) ->
      Hashtbl.replace overrides name (to_string value));
  rebuild mode;
  incr generation

let current_value name = Hashtbl.find_opt (vars_of_mode !mode) name
let resolve_value value = substitute current_value value

let color_of_uncached s =
  let spec =
    if s = "scrim" then "hsl(var(--background) / 0.9)"
    else
      match Ui_theme.semantic_color_var s with Some value -> value | None -> s
  in
  Option.bind (resolve_value spec) (fun value ->
      match Lui_window.Theme.color_of_hex value with
      | Some _ as color -> color
      | None -> (
          match Lui_theme.color_of !mode value with
          | Some _ as color -> color
          | None -> Lui_window.Theme.color_of value))

(* Paint resolves the same small set of theme tokens once per node. Keep
   only the current mode/resolution and bound extension-controlled keys. *)
module String_tbl = Hashtbl.Make (String)

let color_cache : Lui_theme.color option String_tbl.t = String_tbl.create 256
let color_cache_revision = ref (-1)
let color_cache_mode = ref Lui_theme.Light
let color_cache_limit = 1024

let color_of s =
  if !color_cache_revision <> !resolution_revision || !color_cache_mode <> !mode then begin
    String_tbl.reset color_cache;
    color_cache_revision := !resolution_revision;
    color_cache_mode := !mode
  end;
  match String_tbl.find color_cache s with
  | color -> color
  | exception Not_found ->
    let color = color_of_uncached s in
    if String_tbl.length color_cache < color_cache_limit then
      String_tbl.replace color_cache s color;
    color

let count_of_mode m = if !(dirty_of_mode m) then 0 else Hashtbl.length (raw_vars_of_mode m)
