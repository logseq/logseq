module Lui_text = Host_platform.Text

(* Platform-request service for the OCaml native host — the in-process
   host-side platform_request + dom-ops handlers — the OCaml host
   answers them in-process.

   Envelopes arrive via Bridge as "name\npayload" strings from
   Host.enqueue. The "dom-op" envelope's payload is itself
   "<inner-op>\n<json-body>" — the generic element surface
   (measurement, scrolling, imperative mutation, focus) the app drives
   through Host.dom_op. Replies go back through
   Native_embed.platform_event, the same channel the C bridge's
   lui_ocaml_platform_event feeds to the host. *)

open Lui_protocol
open Lui_window

module J = Yojson.Safe
module Lui_shell = Host_platform.Shell

let log fmt = Printf.eprintf (fmt ^^ "\n%!")

let spawn_native_window ?(env = Unix.environment ()) ?stdin ?stdout executable args =
  let null_path = if Sys.win32 then "NUL" else "/dev/null" in
  let null = Unix.openfile null_path [Unix.O_RDWR; Unix.O_CLOEXEC] 0 in
  Fun.protect ~finally:(fun () -> Unix.close null) (fun () ->
    Unix.create_process_env executable (Array.of_list (executable :: args))
      env (Option.value stdin ~default:null) (Option.value stdout ~default:null) null)

let spawn_auxiliary_window ~stdin ?stdout args =
  let env = Unix.environment () |> Array.to_list
    |> List.filter (fun value ->
      not (String.starts_with ~prefix:"LOGSEQ_NATIVE_INPUT_FIFO=" value))
    |> Array.of_list in
  spawn_native_window ~env ~stdin ?stdout Sys.executable_name args

let open_native_window executable args =
  try
    let process = spawn_native_window executable args in
    ignore (Thread.create (fun () -> ignore (Unix.waitpid [] process)) ())
  with Unix.Unix_error (error, operation, _) ->
    log "open native window failed: %s: %s" operation (Unix.error_message error)

(* Bundle launches have no reachable stderr — mirror diagnostics into a
   per-process host log the same way logseq_native.filelog does. *)
let default_debug_log_path =
  let path = ref None in
  fun () ->
    match !path with
    | Some p -> Some p
    | None ->
        let created =
          try Some (Filename.temp_file "logseq_native_host-" ".log") with _ -> None
        in
        (match created with
         | Some _ -> path := created
         | None -> ());
        created

let debug_log_path () =
  match Sys.getenv_opt "LOGSEQ_NATIVE_DEBUG_LOG" with
  | Some p when p <> "" -> Some p
  | _ -> default_debug_log_path ()

let filelog fmt =
  let log_oc =
    match debug_log_path () with
    | Some path -> (
        try Some (open_out_gen [ Open_append; Open_creat ] 0o600 path)
        with _ -> None)
    | None -> None
  in
  match log_oc with
  | Some oc ->
    Printf.kfprintf (fun oc -> close_out oc) oc (fmt ^^ "\n")
  | None -> Printf.ifprintf stdout fmt

(* Host environment the dispatcher acts on — set once by main after
   Lui_host.create so handlers can reach the store, Ui state, rects and
   the repaint sink. *)
type env = {
  store : Lui_store.t;
  ui : Ui.t;
  rects : Rects.t;
  (* Live element rect (scroll-shifted, before ancestor clipping) — the rects
     table only refills after each repaint, so a measure of a node
     mounted this frame reads 0 through it *)
  rect_of : int -> Lui_scene.rect;
  scale : unit -> float;
  measure : int -> string -> float * float;
  image_size_of : int -> (int * int * string) option;
  text_layout : int -> string -> Lui_text.layout * float * float;
  text_flow : int -> Text_engine.flow_surface option;
  apply_batch : patch_batch -> unit;
  apply_actions : action list -> unit;
  set_ime_rect : Lui_scene.rect -> unit;
  focused_text_input : int -> unit;
  repaint : unit -> unit;
  open_graph_link : string -> unit;
  toggle_native_performance : unit -> unit;
}

let env : env option ref = ref None
external word_segment : string -> int -> int * int = "logseq_word_segment"

let test_download_dir = ref None
let install ?test_dir e =
  test_download_dir := test_dir;
  env := Some e;
  if Host_platform.is_macos then Edit_input.word_segmenter := Some word_segment

let inflate_zip_entry ~expected_size data =
  if expected_size < 0 then failwith "Invalid inflated ZIP entry size";
  if expected_size > 200 * 1024 * 1024 then
    failwith "Compressed ZIP entry exceeds the 200 MiB limit";
  let input = De.bigstring_create De.io_buffer_size
  and output = De.bigstring_create De.io_buffer_size in
  let window = De.make_window ~bits:15 in
  let result = Buffer.create (min expected_size De.io_buffer_size) in
  let output_bytes = Bytes.create De.io_buffer_size in
  let offset = ref 0 in
  let refill chunk =
    let len = min (String.length data - !offset) De.io_buffer_size in
    for i = 0 to len - 1 do
      chunk.{i} <- data.[!offset + i]
    done;
    offset := !offset + len;
    len
  in
  let flush chunk len =
    if len > expected_size - Buffer.length result then
      failwith "Unexpected inflated ZIP entry size";
    for i = 0 to len - 1 do
      Bytes.set output_bytes i chunk.{i}
    done;
    Buffer.add_subbytes result output_bytes 0 len
  in
  match De.Higher.uncompress ~w:window ~refill ~flush input output with
  | Ok () when Buffer.length result = expected_size -> Buffer.contents result
  | Ok () -> failwith "Unexpected inflated ZIP entry size"
  | Error (`Msg message) -> failwith ("Could not inflate ZIP entry: " ^ message)

(* Out-of-range scroll-top writes are geometry-dependent: content
   mounted in the same commit only receives its scroll range after the
   next layout. Queue those writes for the post-layout flush instead of
   clamping against the previous frame's range. *)
type pending_scroll_top = { scroll_node : int; scroll_top : float }
let pending_scroll_tops = ref []

let queue_scroll_top id top =
  pending_scroll_tops := { scroll_node = id; scroll_top = top } :: !pending_scroll_tops;
  match !env with
  | Some e -> e.repaint ()
  | None -> ()

let flush_pending_scroll_tops () =
  match !env with
  | Some e when !pending_scroll_tops <> [] ->
    let jobs = List.rev !pending_scroll_tops in
    pending_scroll_tops := [];
    List.iter
      (fun job ->
         if Lui_store.mem e.store job.scroll_node then
           e.apply_actions
             (Ui.scroll_to e.ui e.store job.scroll_node job.scroll_top))
      jobs
  | _ -> ()

(* ---------- json helpers ---------- *)

let jget (name : string) (j : J.t) : J.t option =
  match j with `Assoc a -> List.assoc_opt name a | _ -> None

let jstr_opt (name : string) (j : J.t) : string option =
  match jget name j with Some (`String s) -> Some s | _ -> None

let jfloat (name : string) (j : J.t) : float =
  match jget name j with
  | Some (`Int i) -> float i
  | Some (`Float f) -> f
  | _ -> 0.

let jint_opt (name : string) (j : J.t) : int option =
  match jget name j with
  | Some (`Int i) -> Some i
  | Some (`Float f) -> Some (int_of_float f)
  | _ -> None

let jbool_opt (name : string) (j : J.t) : bool option =
  match jget name j with Some (`Bool b) -> Some b | _ -> None

(* ---------- editor surface measurement (.ed-r runs) ----------

   The app's edit sink mounts a .ed-r element per run fragment; its
   "runs" prop lists each fragment's model-unit span "lo,hi,kind;…" in
   the same document order, so index i in the parsed runs pairs with
   the i-th .ed-r node under the sink's parent. Offsets are UTF-8
   bytes into the model text; rects are device px. *)

let cls_has e id tok =
  match Lui_store.string_prop e.store id "style-class" with
  | Some cls -> List.mem tok (String.split_on_char ' ' cls)
  | None -> false

type ed_group = { group_node : int; group_indices : int array }

type ed_ctx = {
  sink : int;
  ox : float;
  oy : float;
  runs : (int * int) array;
  kinds : string array;
  nodes : int array;
  groups : ed_group array;
}

let editor_groups e nodes =
  let groups=Hashtbl.create 4 and order=ref [] in
  let rec owner id =
    if cls_has e id "ed-line" then id
    else match Lui_store.parent e.store id with
      | Some parent -> owner parent
      | None -> invalid_arg "An editor run must belong to an edit line" in
  Array.iteri (fun index node ->
    let root=owner node in
    if not (Hashtbl.mem groups root) then order:=root::!order;
    Hashtbl.replace groups root (index::Option.value (Hashtbl.find_opt groups root) ~default:[])) nodes;
  Array.of_list (List.rev_map (fun root ->
    {group_node=root;group_indices=Array.of_list (List.rev (Hashtbl.find groups root))}) !order)

let ed_ctx_uncached (e : env) (bid : string) : ed_ctx option =
  let matches id = Lui_store.string_prop e.store id "block-id" = Some bid in
  let focused = Ui.focused e.ui in
  let sink =
    if focused <> 0 && Lui_store.kind e.store focused = "extension:logseq-editor" && matches focused
    then Some focused
    else Host_interaction.find_editor e.store matches in
  match sink with
  | None -> None
  | Some sink -> (
    match Lui_store.parent e.store sink with
    | None -> None
    | Some editor ->
      let ed_rect = e.rect_of editor in
      let runs =
        match Lui_store.prop e.store sink "runs" with
        | Some (StringValue s) ->
          List.filter_map
            (fun entry ->
              match String.split_on_char ',' entry with
              | [ lo; hi; kind ] -> (
                try Some (int_of_string lo, int_of_string hi,kind)
                with _ -> None)
              | _ -> None)
            (String.split_on_char ';' s)
        | _ -> []
      in
      let nodes =
        List.filter
          (fun id -> cls_has e id "ed-r")
          (Lui_store.preorder ~root:editor e.store)
        |> Array.of_list
      in
      Some
        { sink
        ; ox = ed_rect.Lui_scene.x
        ; oy = ed_rect.Lui_scene.y
        ; runs = Array.of_list (List.map (fun (lo,hi,_) -> lo,hi) runs)
        ; kinds = Array.of_list (List.map (fun (_,_,kind) -> kind) runs)
        ; nodes
        ; groups = editor_groups e nodes
        })

let context_store : Lui_store.t option ref = ref None
let context_revision = ref (-1)
let context_cache : (string, ed_ctx option) Hashtbl.t = Hashtbl.create 8

let ed_ctx (e : env) bid =
  let same_store = match !context_store with Some store -> store == e.store | None -> false in
  let revision = Lui_store.revision e.store in
  if not same_store || revision <> !context_revision then begin
    Hashtbl.clear context_cache;
    context_store := Some e.store;
    context_revision := revision
  end;
  let cached = match Hashtbl.find_opt context_cache bid with
    | Some ctx -> ctx
    | None ->
        let ctx = ed_ctx_uncached e bid in
        Hashtbl.add context_cache bid ctx;
        ctx in
  Option.map (fun ctx ->
    (* Scroll/resize can move geometry without changing the store. *)
    let editor = match Lui_store.parent e.store ctx.sink with
      | Some editor -> editor
      | None -> invalid_arg "Cached editor sink has no parent" in
    let rect = e.rect_of editor in
    {ctx with ox=rect.Lui_scene.x; oy=rect.y}) cached

(* Window-space rect of the n-th .ed-r node, as (x, y, h) relative to
   the block-editor origin. *)
let run_rect e ctx i =
  let r = e.rect_of ctx.nodes.(i) in
  (r.Lui_scene.x -. ctx.ox, r.Lui_scene.y -. ctx.oy, r.Lui_scene.h)

(* nodes/runs lengths can skew while a re-render is mid-flight —
   clamp the span index so measurement degrades instead of crashing. *)
let run_at ctx i =
  ctx.runs.(min i (Array.length ctx.runs - 1))

(* Boundaries prefer the next source run. A zero-length landing span
   has no source glyphs: use the preceding run's shaped end when it
   shares this offset. Empty logical lines retain their own landing span. *)
let run_of_off ctx off =
  let rec find i =
    if i >= Array.length ctx.runs then Array.length ctx.runs - 1
    else
      let lo, hi = ctx.runs.(i) in
      if off < hi then i
      else if off = lo && lo = hi then
        if i > 0 && snd ctx.runs.(i - 1) = off then i - 1 else i
      else find (i + 1)
  in
  find 0

let layout_caret_rect ~upstream (layout : Lui_text.layout) off =
  let rect = Lui_text.caret_rect layout off in
  if not upstream then rect
  else
    let lines = layout.lay_lines in
    match Array.find_index (fun (line : Lui_text.line_layout) ->
      line.ll_line.start = off) lines with
    | Some row when row > 0 ->
        let previous = lines.(row - 1) in
        let units = previous.ll_units in
        if previous.ll_line.stop <> off || Array.length units = 0 then rect
        else
          let tail = units.(Array.length units - 1) in
          { rect with rx = (if tail.crtl then tail.cx0 else tail.cx1)
          ; ry = previous.ll_top; rh = previous.ll_height }
    | _ -> rect

let fragment_caret_rect ~upstream e ctx off =
  if Array.length ctx.nodes = 0 || Array.length ctx.runs = 0
  then (0., 0., 0.)
  else begin
    let rect i =
      let lo, _ = run_at ctx i in
      let _, _, h = run_rect e ctx i in
      if h <= 0. then (0., 0., 0.)
      else
        let text =
          Option.value ~default:""
            (Lui_store.string_prop e.store ctx.nodes.(i) "text")
        in
        let local = max 0 (min (off - lo) (String.length text)) in
        let layout, x0, y0 = e.text_layout ctx.nodes.(i) text in
        let r = layout_caret_rect ~upstream layout local in
        let scale = e.scale () in
        (x0 +. r.rx *. scale -. ctx.ox,
         y0 +. r.ry *. scale -. ctx.oy, r.rh *. scale)
    in
    let i = run_of_off ctx off in
    let (_, y, h) as current = rect i in
    if upstream && i > 0 && fst (run_at ctx i) = off
       && snd (run_at ctx (i - 1)) = off then
      let (_, previous_y, previous_h) as previous = rect (i - 1) in
      if previous_h > 0. && (h <= 0. || previous_y +. 1. <= y) then previous else current
    else current
  end

let tag_boundary e id ~x lo hi =
  let r = e.rect_of id in
  if x < r.Lui_scene.x +. r.w /. 2. then lo else hi

(* Use the shaped fragment under the pointer, including the short final
   row of a wrapped reference. Its brackets always own the outer edges. *)
let flow_atomic_boundary (layout : Lui_text.layout)
    (range : Text_engine.flow_projection) ~x ~y offset lo hi =
  let a, b = range.content_lo, range.content_hi in
  let text = layout.lay_text in
  if offset <= a + 2 && b - a >= 4 && String.sub text a 2 = "[[" then Some lo
  else if offset >= b - 2 && b - a >= 4 && String.sub text (b - 2) 2 = "]]" then Some hi
  else
    match Text_engine.flow_span_rects layout a b with
    | [] | [_] -> None
    | rects ->
        List.find_map (fun (r : Lui_text.rect) ->
            if r.ry <= y && y < r.ry +. r.rh && r.rw > 0. then
              Some (if x < r.rx +. r.rw /. 2. then lo else hi)
            else None) rects

let fragment_offset_at e ctx x y =
  let wx, wy = ctx.ox +. float x, ctx.oy +. float y in
  let n = Array.length ctx.nodes in
  if n = 0 || Array.length ctx.runs = 0 then 0
  else begin
    (* closest run by y first, then x — points between lines snap to
       the line above; past a run's end snaps to its next run. *)
    let best = ref 0 and bd = ref Float.max_float in
    Array.iteri
      (fun i id ->
        let r = e.rect_of id in
        let dy =
          if wy < r.Lui_scene.y then r.Lui_scene.y -. wy
          else if wy > r.Lui_scene.y +. r.Lui_scene.h then
            wy -. (r.Lui_scene.y +. r.Lui_scene.h)
          else 0.
        in
        let dx =
          if wx < r.Lui_scene.x then r.Lui_scene.x -. wx
          else if wx > r.Lui_scene.x +. r.Lui_scene.w then
            wx -. (r.Lui_scene.x +. r.Lui_scene.w)
          else 0.
        in
        let d = (dy *. dy) +. (dx *. dx) in
        if d < !bd then begin bd := d; best := i end)
      ctx.nodes;
    let i = !best in
    let lo, hi = run_at ctx i in
    let id = ctx.nodes.(i) in
    if cls_has e id "ed-tag-ref" || cls_has e id "ed-block-ref" then tag_boundary e id ~x:wx lo hi
    else
      let text =
        Option.value ~default:"" (Lui_store.string_prop e.store id "text")
      in
      let layout, x0, y0 = e.text_layout id text in
      let scale = e.scale () in
      lo + min (hi - lo)
        (Text_engine.block_hit layout ((wx -. x0) /. scale, (wy -. y0) /. scale))
  end

let iter_fragment_line_ranges ~skip_hidden e ctx emit =
  let n = Array.length ctx.nodes in
  (* A logical line containing only its caret pad has no glyph range. *)
  if n = 1 && Array.length ctx.runs = 1 && ctx.kinds.(0) = "z" then
    let off, _ = ctx.runs.(0) in
    emit off off
  else if n > 0 && Array.length ctx.runs > 0 then begin
    (* group consecutive runs sharing a baseline y into visual
       lines; each line's range unions its run spans. *)
    let cur_y = ref Float.nan and lo = ref max_int and hi = ref 0 in
    let first = ref true in
    let flush () =
      if !lo < !hi then begin
        (* Concealed leading delimiters still belong to the first row. *)
        let start = if skip_hidden && !first then fst ctx.runs.(0) else !lo in
        first := false;
        emit start !hi
      end
    in
    for i = 0 to n - 1 do
      let id = ctx.nodes.(i) in
      if not skip_hidden || Lui_store.string_prop e.store id "display" <> Some "none" then begin
        let index = min i (Array.length ctx.runs - 1) in
        let base, stop = ctx.runs.(index) in
        let atomic = ctx.kinds.(index) = "a" in
        let text = Option.value ~default:"" (Lui_store.string_prop e.store id "text") in
        let layout, _, y0 = e.text_layout id text in
        Array.iteri (fun row (line : Lui_text.line_layout) ->
          let y = y0 +. line.ll_top *. e.scale () in
          let slo, shi =
            if atomic then
              (* A collapsed reference's label or image is a single source span. *)
              (base, if row = Array.length layout.lay_lines - 1 then stop else base)
            else
              (base + line.ll_line.start, min stop (base + line.ll_line.stop))
          in
          if Float.is_nan !cur_y || abs_float (y -. !cur_y) < 1. then begin
            cur_y := y;
            lo := min !lo slo;
            hi := max !hi shi
          end else begin
            flush ();
            cur_y := y;
            lo := slo;
            hi := shi
          end) layout.lay_lines
      end
    done;
    flush ()
  end

let fragment_scroll_height e ctx =
  let top = ref Float.max_float and bot = ref 0. in
  Array.iter
    (fun id ->
      let r = e.rect_of id in
      if r.Lui_scene.h > 0. then begin
        top := Float.min !top r.Lui_scene.y;
        bot := Float.max !bot (r.Lui_scene.y +. r.Lui_scene.h)
      end)
    ctx.nodes;
  Float.max 0. (!bot -. (if !top = Float.max_float then !bot else !top))

let paragraph_views e ctx =
  if Array.length ctx.groups=0 || Array.length ctx.nodes<>Array.length ctx.runs then None
  else
    Some (Array.map (fun group -> group,e.text_flow group.group_node) ctx.groups)

let group_context ctx group =
  let subset values=Array.map (fun index -> values.(index)) group.group_indices in
  {ctx with runs=subset ctx.runs;kinds=subset ctx.kinds;nodes=subset ctx.nodes;groups=[||]}

let paragraph_bounds e (group,surface) =
  match surface with
  | Some surface -> surface.Text_engine.surface_y,
    surface.surface_y+.surface.surface_layout.lay_height*.e.scale ()
  | None -> let r=e.rect_of group.group_node in r.y,r.y+.r.h

let display_offset ctx surface index off =
  let first,last=ctx.runs.(index) in
  let range=Hashtbl.find surface.Text_engine.surface_ranges ctx.nodes.(index) in
  let a,b=range.content_lo,range.content_hi in
  if off<=first then a else if off>=last then b
  else if ctx.kinds.(index)="a" then a else min b (a+off-first)

let source_offset ?tag_hit ?(before_opening = false) ctx group surface ~bias offset =
  let bias=if bias=`Hit && offset=String.length surface.Text_engine.surface_layout.lay_text
    then `After else bias in
  let result=ref None and opening=ref None in
  Array.iter (fun index ->
    let first,last=ctx.runs.(index) in
    let range=Hashtbl.find surface.Text_engine.surface_ranges ctx.nodes.(index) in
    let a,b=range.content_lo,range.content_hi in
    if range.flow_lo<=offset && offset<=range.flow_hi then begin
      let candidate =
        if offset <= a then first else if offset >= b then last
        else if ctx.kinds.(index) = "a" then
          Option.value ~default:(first + 1)
            (Option.bind tag_hit (fun hit -> hit ctx.nodes.(index) first last))
        else min last (first + offset - a)
      in
      let collapsed = range.flow_lo = range.flow_hi in
      (* At a wrap, a hidden opening delimiter belongs to the next row.
         Using its trailing source edge would let End edit inside it. *)
      if collapsed && before_opening && ctx.kinds.(index) = "o" then
        opening := Some (min first (Option.value !opening ~default:first));
      let candidate =
        if collapsed && bias = `After then last else candidate in
      match !result,bias with
      | None,_ -> result:=Some candidate
      | Some previous,`Before -> result:=Some (min previous candidate)
      | Some previous,`After -> result:=Some (max previous candidate)
      | Some _,`Hit when offset<range.flow_hi -> result:=Some candidate
      | Some _,`Hit -> ()
    end) group.group_indices;
  match !opening, !result with
  | Some source, _ | None, Some source -> source
  | None, None -> invalid_arg "A shaped editor offset must belong to a source span"

let caret_rect_with_views ?(upstream = false) e ctx views off =
  match views with
  | None -> fragment_caret_rect ~upstream e ctx off
  | Some views ->
    let index=run_of_off ctx off in
    let _,surface=Option.get (Array.find_opt (fun (group,_) ->
      Array.exists ((=) index) group.group_indices) views) in
    match surface with
    | None -> fragment_caret_rect ~upstream e ctx off
    | Some surface ->
    (* A folded run's source edges are outside its padding. Its label
       range is still used for selecting the visible text. *)
    let offset =
      if upstream && off = fst ctx.runs.(index) then
        (* The preceding row ends before the next run's leading padding. *)
        let range = Hashtbl.find surface.Text_engine.surface_ranges ctx.nodes.(index) in
        range.flow_lo
      else if ctx.kinds.(index) = "a" then
        let range = Hashtbl.find surface.Text_engine.surface_ranges ctx.nodes.(index) in
        if off >= snd ctx.runs.(index) then range.flow_hi else range.flow_lo
      else display_offset ctx surface index off in
    let caret=layout_caret_rect ~upstream surface.surface_layout offset in
    let scale=e.scale () in
    surface.surface_x+.caret.rx*.scale-.ctx.ox,
    surface.surface_y+.caret.ry*.scale-.ctx.oy,caret.rh*.scale

let caret_rect ?upstream e ctx off =
  caret_rect_with_views ?upstream e ctx (paragraph_views e ctx) off

let model_caret_rect e ctx off =
  let upstream = Lui_store.bool_prop e.store ctx.sink "caret-upstream" in
  caret_rect ~upstream e ctx off

let wraps_after (lines : Lui_text.line_layout array) index =
  index + 1 < Array.length lines
  && lines.(index).ll_line.stop = lines.(index + 1).ll_line.start

type editor_hit = { offset : int; upstream : bool }

let editor_hit_at e ctx x y =
  match paragraph_views e ctx with
  | None -> { offset = fragment_offset_at e ctx x y; upstream = false }
  | Some views ->
    let wx=ctx.ox+.float x and wy=ctx.oy+.float y and scale=e.scale () in
    let best=ref 0 and distance=ref infinity in
    Array.iteri (fun index view ->
      let top,bottom=paragraph_bounds e view in
      let dy=if wy<top then top-.wy
        else if wy>bottom then wy-.bottom else 0. in
      if dy< !distance then (distance:=dy;best:=index)) views;
    let group,surface=views.(!best) in
    match surface with
    | None -> { offset = fragment_offset_at e (group_context ctx group) x y
              ; upstream = false }
    | Some surface ->
    let x = (wx -. surface.surface_x) /. scale
    and y = (wy -. surface.surface_y) /. scale in
    let layout = surface.surface_layout in
    let offset = Text_engine.block_hit layout (x, y) in
    let lines = layout.lay_lines in
    (* The two rows at a soft wrap can share the same hit offset. *)
    let upstream =
      Sys.win32
      && (match Array.find_index (fun (line : Lui_text.line_layout) ->
           y < line.ll_top +. line.ll_height) lines with
         | Some index -> wraps_after lines index && offset = lines.(index).ll_line.stop
         | None -> false) in
    let tag_hit id first last =
      if cls_has e id "ed-tag-ref" || cls_has e id "ed-block-ref" then
        let projection = Hashtbl.find surface.surface_ranges id in
        (match flow_atomic_boundary layout projection ~x ~y offset first last with
         | Some _ as edge -> edge
         | None -> Some (tag_boundary e id ~x:wx first last))
      else None
    in
    { offset = source_offset ~tag_hit ~before_opening:upstream ctx group surface ~bias:`Hit offset
    ; upstream }

let offset_at e ctx x y = (editor_hit_at e ctx x y).offset

let iter_line_ranges ?(skip_hidden = false) ?(keyboard = false) e ctx emit =
  match paragraph_views e ctx with
  | None -> iter_fragment_line_ranges ~skip_hidden e ctx emit
  | Some views ->
    Array.iter (fun (group,surface) ->
      match surface with
      | None ->
        iter_fragment_line_ranges ~skip_hidden e (group_context ctx group) emit
      | Some surface ->
        let lines = surface.Text_engine.surface_layout.lay_lines in
        let before_opening = keyboard && Sys.win32 in
        Array.iteri (fun index (line : Lui_text.line_layout) ->
          let start = line.ll_line.start and stop = line.ll_line.stop in
          let soft_start = index > 0 && wraps_after lines (index - 1) in
          let first =
            source_offset ctx group surface ~bias:(if soft_start then `After else `Before)
              ~before_opening:(before_opening && soft_start)
              start in
          let last =
            source_offset ctx group surface ~bias:`After
              ~before_opening:(before_opening && wraps_after lines index) stop in
          emit first last) lines) views

let line_ranges e ctx =
  let buffer = Buffer.create 128 in
  iter_line_ranges ~keyboard:true e ctx (fun first last ->
    if Buffer.length buffer > 0 then Buffer.add_char buffer ';';
    Printf.bprintf buffer "%d,%d" first last);
  Buffer.contents buffer

let accessibility_editor ~sink ~block_id ~source =
  Option.bind !env (fun e ->
    if Lui_store.string_prop e.store sink "source" <> Some source then None
    else match ed_ctx e block_id with
      | Some ctx when ctx.sink = sink && Array.length ctx.nodes = Array.length ctx.runs ->
        Some (e, ctx)
      | _ -> None)

let accessibility_line_starts e ctx source =
  let starts = ref [0] in
  iter_line_ranges ~skip_hidden:true e ctx (fun first _ -> starts := first :: !starts);
  (* Keep hard line starts even if fragment measurements are incomplete. *)
  String.iteri (fun i c -> if c = '\n' then starts := (i + 1) :: !starts) source;
  List.sort_uniq Int.compare !starts

let scroll_height e ctx =
  match paragraph_views e ctx with
  | None -> fragment_scroll_height e ctx
  | Some views ->
    let first=ref infinity and last=ref neg_infinity in
    Array.iter (fun view ->
      let top,bottom=paragraph_bounds e view in
      first:=min !first top;last:=max !last bottom) views;
    !last-. !first

let selection_rects_with_views e ctx views (first,last) =
  if Array.length ctx.nodes<>Array.length ctx.runs then [] else
  let fragment index =
    let lo,hi=ctx.runs.(index) in
    let a,b=max first lo,min last hi in
    let node=ctx.nodes.(index) in
    if a>=b || Lui_store.string_prop e.store node "display"=Some "none" then []
    else if ctx.kinds.(index)="a" then
      let rect=e.rect_of node in
      [{rect with Lui_scene.x=rect.x-.ctx.ox;y=rect.y-.ctx.oy}]
    else
      let text=Option.get (Lui_store.string_prop e.store node "text") in
      let layout,x,y=e.text_layout node text in
      List.map (fun (rect:Lui_text.rect) ->
        {Lui_scene.x=x+.rect.rx*.e.scale ()-.ctx.ox;y=y+.rect.ry*.e.scale ()-.ctx.oy;
         w=rect.rw*.e.scale ();h=rect.rh*.e.scale ()})
        (Lui_text.selection_rects layout (a-lo,b-lo)) in
  let fragments indices=Array.to_list indices |> List.concat_map fragment in
  match views with
  | None -> fragments (Array.init (Array.length ctx.nodes) Fun.id)
  | Some views -> Array.to_list views |> List.concat_map (fun (group,surface) ->
    match surface with
    | None -> fragments group.group_indices
    | Some surface ->
      let lo=ref max_int and hi=ref min_int in
      Array.iter (fun index ->
        let a,b=ctx.runs.(index) in
        let a,b=max a first,min b last in
        if a<b then begin
          lo:=min !lo (display_offset ctx surface index a);
          hi:=max !hi (display_offset ctx surface index b)
        end) group.group_indices;
      if !lo>= !hi then [] else
      List.map (fun (rect:Lui_text.rect) ->
        {Lui_scene.x=surface.surface_x+.rect.rx*.e.scale ()-.ctx.ox;
         y=surface.surface_y+.rect.ry*.e.scale ()-.ctx.oy;
         w=rect.rw*.e.scale ();h=rect.rh*.e.scale ()})
        (Lui_text.selection_rects surface.surface_layout (!lo,!hi)))

let selection_rects e ctx range =
  selection_rects_with_views e ctx (paragraph_views e ctx) range

let accessibility_bounds ?(visual_order = false) e ctx ~clip ~caret =
  let bounds = ref [] in
  let scale = e.scale () in
  let add first last rect rtl =
    let rect = Lui_scene.rect_intersect clip rect in
    if not (Lui_scene.rect_empty rect) then begin
      let first, last = if visual_order && rtl then last, first else first, last in
      bounds := (first, last, rect) :: !bounds
    end in
  (* These are the same indivisible shaped units and line boxes used by
     selection_rects. Walk them once instead of selecting each character
     independently, which would repeatedly scan the entire layout. *)
  let units (layout : Lui_text.layout) x y emit =
    Array.iter (fun (line : Lui_text.line_layout) ->
      let top = y +. line.ll_top *. scale and h = line.ll_height *. scale in
      if top < clip.Lui_scene.y +. clip.h && top +. h > clip.y then
        Array.iter (fun (unit : Lui_text.cunit) ->
          let rect = Lui_scene.rect (x +. unit.cx0 *. scale) top
            ((unit.cx1 -. unit.cx0) *. scale) h in
          emit unit.cs unit.ce rect unit.crtl)
          line.ll_units)
      layout.lay_lines in
  let fragment index =
    let node = ctx.nodes.(index) in
    let first, last = ctx.runs.(index) in
    let rect = e.rect_of node in
    if first < last && not (Lui_scene.rect_empty (Lui_scene.rect_intersect clip rect))
       && Lui_store.string_prop e.store node "display" <> Some "none" then
      if ctx.kinds.(index) = "a" then add first last rect false
      else
        match Lui_store.string_prop e.store node "text" with
        | None -> ()
        | Some text ->
          let layout, x, y = e.text_layout node text in
          units layout x y (fun lo hi rect rtl ->
            let lo = first + lo and hi = min last (first + hi) in
            if lo < hi then add lo hi rect rtl) in
  (match paragraph_views e ctx with
   | None -> Array.iteri (fun index _ -> fragment index) ctx.nodes
   | Some views ->
     Array.iter (fun (group, surface) ->
       match surface with
       | None -> Array.iter fragment group.group_indices
       | Some surface ->
         (* Walk the source projections in display order. Ignore padding
            and collapsed markup, which lack a drawn source interval. *)
         let ranges = Array.to_list group.group_indices
           |> List.filter_map (fun index ->
             let first, last = ctx.runs.(index) in
             let range = Hashtbl.find surface.Text_engine.surface_ranges ctx.nodes.(index) in
             if range.content_lo >= range.content_hi || first >= last then None
             else Some (range.content_lo, range.content_hi, first, last, ctx.kinds.(index) = "a"))
           |> List.sort (fun (a, _, _, _, _) (b, _, _, _, _) -> Int.compare a b)
           |> ref in
         let rec emit lo hi rect rtl = function
           | (start, stop, first, last, atomic) :: rest when start < hi ->
             if lo < stop then begin
               let a, b = if atomic then first, last
                 else first + max 0 (lo - start), min last (first + hi - start) in
               if a < b then add a b rect rtl
             end;
             emit lo hi rect rtl rest
           | _ -> () in
         let rec discard_before lo = function
           | (_, stop, _, _, _) :: rest when stop <= lo -> discard_before lo rest
           | remaining -> remaining in
         units surface.surface_layout surface.surface_x surface.surface_y (fun lo hi rect rtl ->
           ranges := discard_before lo !ranges;
           emit lo hi rect rtl !ranges))
       views);
  let x, y, h = model_caret_rect e ctx caret in
  add caret caret (Lui_scene.rect (ctx.ox +. x) (ctx.oy +. y) scale h) false;
  !bounds

(* ---------- ref resolution (domops.rs twin) ----------

   {"node-id": n} -> n; {"#ref"/"ref-id": ident} -> the node whose
   accessibility-identifier prop matches; {"#ref": <=0} is the
   documentElement/body placeholder -> store root. *)

let resolve_ref (e : env) (j : J.t) : int option =
  match jint_opt "node-id" j with
  | Some id -> Some id
  | None -> (
      match jget "#ref" j with
      | Some (`Int n) when n <= 0 -> (
          match Lui_store.root_ids e.store with
          | r :: _ -> Some r
          | [] -> None)
      | _ -> (
          let ident =
            match jstr_opt "#ref" j with
            | Some _ as s -> s
            | None -> jstr_opt "ref-id" j
          in
          match ident with
          | None -> None
          | Some ident ->
            Lui_store.all_nodes e.store
            |> List.find_opt (fun n ->
                   Lui_store.string_prop e.store
                     (Lui_store.node_id n) "accessibility-identifier"
                   = Some ident)
            |> Option.map Lui_store.node_id))

(* ---------- local store mutation ----------

   Imperative ops mutate the rendered tree the same way apply_local
   does in the Rust domops: a single-op batch applied to the host
   store, then a repaint. Extension nodes take set-extension-prop (raw
   names); standard nodes take set-prop with the schema enum. *)

let is_extension (e : env) (id : int) : bool =
  Option.is_some (Lui_store.ext_id e.store id)

let prop_of_name (name : string) : property option =
  List.find_opt
    (fun p -> Lui_wire_schema.property_name p = name)
    Lui_wire_schema.all_properties

let set_named (e : env) (id : int) (name : string) (v : wire_value) =
  let op =
    if is_extension e id then SetExtensionProp (id, name, v)
    else
      match prop_of_name name with
      | Some p -> SetProp (id, p, v)
      | None -> SetExtensionProp (id, name, v)
  in
  e.apply_batch { generation = 0; ops = [ op ] }

let attrs_of (e : env) (id : int) : (string * string) list =
  match Lui_store.string_prop e.store id "attrs" with
  | Some raw ->
    (* put_attrs writes attrs as a JSON assoc; guard the parse anyway *)
    (match (try J.from_string raw with Yojson.Json_error _ -> `Null) with
     | `Assoc kvs ->
       List.filter_map
         (fun (k, v) -> match v with `String s -> Some (k, s) | _ -> None)
         kvs
     | _ -> [])
  | None ->
    (* data-attrs uses the \x1e/\x1f wire encoding, not JSON *)
    (match Lui_store.string_prop e.store id "data-attrs" with
     | Some raw -> data_attrs_decode raw
     | None -> [])

let put_attrs (e : env) (id : int) (attrs : (string * string) list) =
  let json =
    `Assoc (List.map (fun (k, v) -> (k, `String v)) attrs)
    |> J.to_string
  in
  set_named e id "attrs" (StringValue json)

let set_attr_pair attrs name value =
  (name, value) :: List.remove_assoc name attrs

let style_set_decl (style : string) (name : string) (value : string) =
  let decls =
    String.split_on_char ';' style
    |> List.map String.trim
    |> List.filter (fun d ->
           d <> ""
           && match String.index_opt d ':' with
              | Some i -> String.trim (String.sub d 0 i) <> name
              | None -> true)
  in
  String.concat ";" (decls @ [ name ^ ":" ^ value ])

(* ---------- rect replies ---------- *)

(* Rects/engine rects are device px; the app's element rects are
   logical — divide by scale like the native host's logical bounds. *)
let rect_json ~scale (r : Lui_scene.rect) : J.t =
  let f v = `Float (v /. scale) in
  `Assoc
    [ ("left", f r.Lui_scene.x)
    ; ("top", f r.Lui_scene.y)
    ; ("right", f (r.Lui_scene.x +. r.Lui_scene.w))
    ; ("bottom", f (r.Lui_scene.y +. r.Lui_scene.h))
    ; ("width", f r.Lui_scene.w)
    ; ("height", f r.Lui_scene.h) ]

let reply (name : string) (j : J.t) =
  Native_embed.platform_event (name ^ "\n" ^ J.to_string j)

(* ---------- native menu popup ---------- *)

(* Keep constructor order in sync with menu_value in ocaml_host_stubs.c.
   Only display text needs UTF-16; keep protocol tokens and base64 compact. *)
type menu_value =
  | Menu_object of (string * menu_value) list
  | Menu_array of menu_value list
  | Menu_string of string
  | Menu_text of int array
  | Menu_number of float
  | Menu_bool of bool
  | Menu_null

external native_menu_popup : menu_value -> int = "logseq_native_menu_popup"
external native_menu_selected_modifiers : unit -> int = "logseq_native_menu_selected_modifiers"

let b64_alphabet =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

let b64_of_string (s : string) : string =
  let n = String.length s in
  let out = Buffer.create (((n + 2) / 3) * 4) in
  let put = Buffer.add_char out in
  let i = ref 0 in
  while !i < n do
    let c0 = Char.code s.[!i] in
    let c1 = if !i + 1 < n then Char.code s.[!i + 1] else 0 in
    let c2 = if !i + 2 < n then Char.code s.[!i + 2] else 0 in
    put b64_alphabet.[c0 lsr 2];
    put b64_alphabet.[((c0 land 0x03) lsl 4) lor (c1 lsr 4)];
    put
      (if !i + 1 < n then
         b64_alphabet.[((c1 land 0x0f) lsl 2) lor (c2 lsr 6)]
       else '=');
    put (if !i + 2 < n then b64_alphabet.[c2 land 0x3f] else '=');
    i := !i + 3
  done;
  Buffer.contents out

(* spec "icon" names → rasterized premultiplied RGBA for the C side's
   NSImage build: same svg source + foreground tint + Lui_svg raster
   the paint path uses, at 2x the 18pt menu slot *)
let menu_icon_rgba name =
  match Host_icons.svg_of name with
  | None -> None
  | Some src0 -> (
      let src =
        match Theme_vars.color_of "foreground" with
        | Some { Lui_scene.r; g; b; _ } ->
            Host_icons.with_color src0
              (Printf.sprintf "rgb(%d,%d,%d)" r g b)
        | None -> src0
      in
      match Lui_svg.render src ~w:36 ~h:36 with
      | Ok img ->
          Some
            ( b64_of_string (Bytes.unsafe_to_string img.Lui_scene.ipix)
            , img.Lui_scene.iw
            , img.Lui_scene.ih )
      | Error _ -> None)

let rec menu_value ?(display = false) (j : J.t) =
  match j with
  | `Assoc kvs ->
      let kvs = match List.assoc_opt "icon" kvs with
       | Some (`String name) -> (
           match menu_icon_rgba name with
           | Some (rgba, w, h) ->
               kvs @ [ "icon_rgba", `String rgba
                     ; "icon_w", `Int w
                     ; "icon_h", `Int h ]
           | None -> kvs)
       | _ -> kvs
      in
      Menu_object (List.map (fun (key, value) ->
        key, menu_value ~display:(key = "label" || key = "kbd") value) kvs)
  | `List xs -> Menu_array (List.map (menu_value ~display) xs)
  | `String s when display ->
      Menu_text (Moji.Utf16.to_units (Moji.Utf8.of_string_lossy s))
  | `String s -> Menu_string s
  | `Float n -> Menu_number n
  | `Int n -> Menu_number (float_of_int n)
  | `Intlit n -> Menu_number (float_of_string n)
  | `Bool b -> Menu_bool b
  | `Null -> Menu_null

let popup_native_menu spec = native_menu_popup (menu_value spec)

(* ---------- editor input focus ---------- *)

(* set-input-focus requests that arrived before their sink mounted —
   replayed after every applied patch batch (see flush_pending_focus).
   A newer request for the same block supersedes the queued one. *)
let pending_focus : (string * bool) list ref = ref []

(* the block whose editor sink currently owns focus, per the app's
   handshake — Some while the app's editing surface is focused, cleared
   on an explicit blur request. A sink remount clears Ui.focused
   silently (the node id died); the app still owns the same editing
   block and re-arms nothing, so flush_pending_focus re-focuses the
   fresh sink for this block. *)
let editor_focus_bid : string option ref = ref None

(* The sink can focus before its parent has a measured rectangle. Reveal
   that editor once after layout, then leave manual scrolling alone. *)
let pending_focus_reveal : string option ref = ref None

let try_set_input_focus (e : env) (bid : string) (focused : bool) : bool =
  match ed_ctx e bid with
  | None -> false
  | Some ctx ->
    editor_focus_bid := (if focused then Some bid else None);
    pending_focus_reveal := (if focused then Some bid else None);
    Dom_ext.note_active_node (if focused then ctx.sink else 0);
    (if focused then begin
       (* moving the text input onto the sink includes window focus —
          Ui.focused is what routes keydown dom-events to the editor *)
       Ui.set_focused e.ui e.store ctx.sink;
       e.focused_text_input ctx.sink;
       List.iter e.apply_batch
         (Native_embed.extension_event ctx.sink "logseq-editor"
            "focus" "{}")
     end
     else begin
       Ui.set_focused e.ui e.store 0;
       e.focused_text_input 0;
       List.iter e.apply_batch
         (Native_embed.extension_event ctx.sink "logseq-editor"
            "blur" "{}")
     end);
    true

let queue_input_focus bid focused =
  pending_focus :=
    (bid, focused)
    :: List.filter (fun (b, _) -> b <> bid) !pending_focus

(* Restore the editor after a remount dropped the focused sink
   (Ui.focused goes to 0 or dead, with no new set-input-focus). Prefer
   the block the app last focused; pointer-driven mounts never emit
   set-input-focus, so fall back to a live editor sink. Never pick a
   plain block-id node: that steals focus onto a non-editable block,
   arms SDL text input, and the next poll_event blocks inside
   XFilterEvent for an ibus/XIM timeout. A focused popup, menu, or
   other input is left alone. *)
let editor_cache = Host_interaction.editor_cache ()
let editor_sink_bid store = Host_interaction.editor_candidate editor_cache store

let ensure_ed_focus_ (e : env) =
  if Ui.focused e.ui = 0 || not (Lui_store.mem e.store (Ui.focused e.ui)) then
    match (match !editor_focus_bid with
           | Some bid -> Some bid
           | None -> editor_sink_bid e.store) with
    | Some bid -> ignore (try_set_input_focus e bid true)
    | None -> ()

(* The (block-id, offset) identifying the currently painted caret —
   blink resets to visible whenever it changes or appears. *)
let editor_caret_key () =
  match !env with
  | None -> None
  | Some e ->
    let sink = Ui.focused e.ui in
    (match Lui_store.string_prop e.store sink "block-id",
           Lui_store.int_prop e.store sink "caret" with
     | Some bid, Some off when off >= 0 && not (Editor_actions.initial_click_pending bid) -> Some (bid, off)
     | _ -> None)

let editor_ime_preview e sink ime =
  let marked = ime.Lui_ime.marked_text in
  if not Host_platform.is_macos || marked = "" then None
  else
    match Lui_store.string_prop e.store sink "source",
          Lui_store.string_prop e.store sink "composition" with
    | Some preview, Some range ->
      (match String.split_on_char ',' range with
       | [ raw_first; raw_last ] ->
         (match int_of_string_opt raw_first, int_of_string_opt raw_last with
          | Some first, Some last
            when first >= 0 && last >= first && last <= String.length preview
                 && last - first = String.length marked
                 && String.sub preview first (last - first) = marked ->
            Some (first, marked)
          | _ -> None)
       | _ -> None)
    | _ -> None

(* Window-space device-pixel rect for SDL's IME anchor. The editor
   sink itself is zero-height; the shaped text runs carry the geometry. *)
let laid_out_editor_caret ?(ime = Lui_ime.initial) (e : env) =
  let sink = Ui.focused e.ui in
  match Lui_store.parent e.store sink,
        Lui_store.string_prop e.store sink "block-id",
        Lui_store.int_prop e.store sink "caret" with
  | Some editor, Some bid, Some off
    when off >= 0 && not (Editor_actions.initial_click_pending bid)
         && not (Lui_scene.rect_empty (e.rect_of editor)) ->
    (match ed_ctx e bid with
     | Some ctx when ctx.sink = sink && Array.length ctx.nodes = Array.length ctx.runs ->
       let anchor =
         match editor_ime_preview e sink ime with
         | Some (first, marked) ->
           (* SDL Cocoa reports the AppKit selection as code points. *)
           first + Text_engine.utf8_cursor marked ime.cursor
         | None -> off in
       let x, y, h = model_caret_rect e ctx anchor in
       if h <= 0. then None
       else Some (Lui_scene.rect (ctx.ox +. x) (ctx.oy +. y) (e.scale ()) h)
     | _ -> None)
  | _ -> None

let editor_caret_window_rect ime = Option.bind !env (laid_out_editor_caret ~ime)

let editor_ime_rects ime =
  match !env with
  | None -> "", [||]
  | Some e ->
    let sink = Ui.focused e.ui in
    match Lui_store.string_prop e.store sink "block-id", editor_ime_preview e sink ime with
    | Some bid, Some (first, marked) ->
      (match ed_ctx e bid with
       | Some ctx when ctx.sink = sink && Array.length ctx.nodes = Array.length ctx.runs ->
         let scale = e.scale () in
         let rects = Array.make (4 * (Lui_ax.utf16_length marked + 1)) 0. in
         let views = paragraph_views e ctx in
         let caret byte = caret_rect_with_views e ctx views (first + byte) in
         let rec fill byte slot (x, y, h) =
           let is_end = byte = String.length marked in
           let next = if is_end then byte else Lui_query.utf8_next marked byte in
           let (_, next_y, _ as next_caret) = if is_end then x, y, h else caret next in
           let wrap_edge =
             if y = next_y then x
             else
               (* The next caret belongs to the new line. Use the drawn
                  character's trailing edge on this line for range bounds. *)
               selection_rects_with_views e ctx views (first + byte, first + next)
               |> List.fold_left (fun edge (r : Lui_scene.rect) ->
                    if r.y <> y then edge
                    else
                      let right = r.x +. r.w in
                      let far = if abs_float (r.x -. x) > abs_float (right -. x)
                        then r.x else right in
                      if abs_float (far -. x) > abs_float (edge -. x) then far else edge)
                    x in
           let set index =
             rects.(index) <- (ctx.ox +. x) /. scale;
             rects.(index + 1) <- (ctx.oy +. y) /. scale;
             rects.(index + 2) <- h /. scale;
             rects.(index + 3) <- (ctx.ox +. wrap_edge) /. scale in
           set slot;
           if not is_end then begin
             (* AppKit can address either UTF-16 unit of a surrogate pair.
                Both positions use the same UTF-8 glyph boundary. *)
             if next - byte = 4 then begin
               set (slot + 4);
               fill next (slot + 8) next_caret
             end else fill next (slot + 4) next_caret
           end in
         fill 0 0 (caret 0);
         marked, rects
       | _ -> "", [||])
    | _ -> "", [||]

(* Draw the model caret using the same current glyph geometry used by
   caret-rect replies. The overlay is appended after the scene's clip
   stack has unwound, so apply the editor's scroll clips here. *)
let editor_overlay_ops ~ime ~color =
  match !env with
  | None -> []
  | Some e ->
    let sink = Ui.focused e.ui in
    match Lui_store.string_prop e.store sink "block-id",
          Lui_store.int_prop e.store sink "caret" with
    | Some bid, Some off when off >= 0 && not (Editor_actions.initial_click_pending bid) ->
      (match ed_ctx e bid with
       | None -> []
       | Some ctx ->
         let clip = Host_interaction.clip_to_scroll_ancestors
           ~store:e.store ~rect_of:e.rect_of ctx.sink in
         let scale = e.scale () in
         let offset, underline =
           match editor_ime_preview e sink ime with
           | None -> off, []
           | Some (first, marked) ->
             let regions = selection_rects e ctx (first, first + String.length marked) in
             let line (r : Lui_scene.rect) =
               Host_interaction.editor_fill ~clip ~color
                 (Lui_scene.rect (ctx.ox +. r.x) (ctx.oy +. r.y +. r.h -. scale) r.w scale)
             in
             first + Text_engine.utf8_cursor marked ime.cursor, List.concat_map line regions
         in
         let x, y, h = model_caret_rect e ctx offset in
         Host_interaction.caret_ops ~clip ~scale ~color
           (Lui_scene.rect (ctx.ox +. x) (ctx.oy +. y) 0. h) @ underline)
    | _ -> []

let ensure_ed_focus () =
  match !env with Some e -> ensure_ed_focus_ e | None -> ()

type editor_pointer = { mutable drag : (string * editor_hit) option }

type pending_multi_click = {
  multi_bid : string;
  multi_clicks : int;
  multi_point : float * float;
  multi_at : float;
}

(* Multi-clicks that arrive while the readonly block is being replaced by
   its editor surface. The sink does not exist yet, so keep the final click
   count until the initial caret resolution has completed. Replay from that
   resolved caret: markup delimiters can appear in edit mode and move the
   original click coordinates away from the visible word. *)
let pending_multi_click : pending_multi_click option ref = ref None

(* A double click targets a glyph, whereas a single click targets
   its nearest insertion boundary. Check the preceding cluster's ink. *)
let word_hit e ctx (x, y) offset =
  match Lui_store.string_prop e.store ctx.sink "source" with
  | Some text when offset > 0 && offset <= String.length text ->
      let previous = Edit_model.prev_off Bytes text offset in
      let px = x *. e.scale () -. ctx.ox and py = y *. e.scale () -. ctx.oy in
      if List.exists (fun (r : Lui_scene.rect) ->
          r.x <= px && px < r.x +. r.w && r.y <= py && py < r.y +. r.h)
          (selection_rects e ctx (previous, offset))
      then previous else offset
  | _ -> offset

let content_block_bid e path =
  List.find_map
    (fun id ->
       if cls_has e id "block-content" then
         List.assoc_opt "data-blockid" (attrs_of e id)
       else None)
    path

let editor_pointer () = {drag=None}
let reset_editor_pointer state = state.drag <- None

let handle_editor_pointer e state ~path input =
  let context bid=Option.map (fun ctx -> bid,ctx) (ed_ctx e bid) in
  let hit_at ctx x y =
    editor_hit_at e ctx (int_of_float (Float.round (x*.e.scale ()-.ctx.ox)))
      (int_of_float (Float.round (y*.e.scale ()-.ctx.oy))) in
  let event ctx name fields=Dispatch (ExtensionEvent
    (ctx.sink,"logseq-editor",name,fields)) in
  let pointer ctx hit extend=event ctx "pointer" (String_map.empty
    |> String_map.add "offset" (IntValue hit.offset)
    |> String_map.add "upstream" (BoolValue hit.upstream)
    |> String_map.add "extend" (BoolValue extend)) in
  match input with
  | Input.Button_down (x,y,Left,clicks,mods) ->
    reset_editor_pointer state;
    let handled =
      Option.bind (Option.bind (editor_sink_bid e.store) context) (fun (bid,ctx) ->
        let editor=Option.get (Lui_store.parent e.store ctx.sink) in
        (* Use the clipped hit ancestry, so a menu above the editor owns its
           own click even when its rectangle overlaps the text surface. *)
        if not (List.mem editor path) then None else
        let hit=hit_at ctx x y in
        state.drag <- Some (bid,hit);
        let focused=Ui.focused e.ui=ctx.sink in
        Ui.set_focused e.ui e.store ctx.sink;
        editor_focus_bid := Some bid;
        let action=if clicks>=2 then
          (* Word selection needs an interior hit even on the trailing half. *)
          let offset =
            match Array.find_index (fun id -> List.mem id path && cls_has e id "ed-block-ref") ctx.nodes with
            | Some i when i < Array.length ctx.runs -> fst ctx.runs.(i) + 2
            | _ -> if clicks = 2 then word_hit e ctx (x, y) hit.offset else hit.offset in
          event ctx "dblclick" (String_map.empty
            |> String_map.add "offset" (IntValue offset)
            |> String_map.add "clicks" (IntValue clicks))
          else pointer ctx hit mods.shift in
        Some ((if focused then [] else [Focus_changed ctx.sink]) @ [action]))
    in
    if clicks = 1 then pending_multi_click := None
    else if clicks >= 2 then
      pending_multi_click :=
        (match handled with
         | Some _ -> None
         | None ->
           Option.map
             (fun bid ->
                { multi_bid = bid; multi_clicks = clicks; multi_point = (x, y)
                ; multi_at = Unix.gettimeofday () })
             (content_block_bid e path));
    handled
  | Input.Move (x,y) ->
    Option.bind state.drag (fun (bid,previous) ->
      match context bid with
      | None -> reset_editor_pointer state;None
      | Some (_,ctx) ->
        let hit=hit_at ctx x y in
        state.drag <- Some (bid,hit);
        Some (if hit=previous then [] else [pointer ctx hit true]))
  | Input.Button_up (_,_,Left,_) ->
    let captured=Option.is_some state.drag in
    reset_editor_pointer state;
    if captured then Some [] else None
  | Input.Button_down _ -> reset_editor_pointer state;None
  | _ -> None

(* LUI handles control autofocus on mount. Keep the host's fallback for
   text entry so later structural patches cannot refocus mounted buttons. *)
let autofocus_claimed : (int, unit) Hashtbl.t = Hashtbl.create 16

let mark_autofocus_claimed id = Hashtbl.replace autofocus_claimed id ()

let claim_autofocus candidates (b : Lui_protocol.patch_batch) =
  match !env with
  | None -> ()
  | Some _ when not (Host_interaction.Node_ids.exists
      (fun id -> not (Hashtbl.mem autofocus_claimed id)) candidates) -> ()
  | Some e ->
    let structural =
      List.exists
        (function
         | Lui_protocol.CreateNode _ | Lui_protocol.CreateExtension _
         | Lui_protocol.InsertChild _ | Lui_protocol.MoveChild _ -> true
         | _ -> false)
        b.Lui_protocol.ops
    in
    if structural then
      Lui_store.iter_preorder e.store
        (fun id ->
          if
            not (Hashtbl.mem autofocus_claimed id)
            && Host_interaction.Node_ids.mem id candidates
            && Lui_text_input.editable e.store id
            && not (Lui_scene.rect_empty (Rects.get e.rects id))
          then begin
            Hashtbl.replace autofocus_claimed id ();
            Ui.set_focused e.ui e.store id;
            e.focused_text_input id
          end)

let flush_pending_multi_click e =
  match !pending_multi_click with
  | None -> ()
  | Some multi ->
    if Unix.gettimeofday () -. multi.multi_at > 1.5 then
      pending_multi_click := None
    else
      match ed_ctx e multi.multi_bid with
      | Some ctx
        when not (Editor_actions.initial_click_pending multi.multi_bid) ->
        let editor = Option.get (Lui_store.parent e.store ctx.sink) in
        if not (Lui_scene.rect_empty (e.rect_of editor)) then
          begin match Lui_store.int_prop e.store ctx.sink "caret" with
          | Some off when off >= 0 ->
            pending_multi_click := None;
            if Ui.focused e.ui <> ctx.sink then
              ignore (try_set_input_focus e multi.multi_bid true);
            let off = if multi.multi_clicks = 2 then word_hit e ctx multi.multi_point off else off in
            let fields =
              J.to_string
                (`Assoc [ "offset", `Int off; "clicks", `Int multi.multi_clicks ])
            in
            List.iter e.apply_batch
              (Native_embed.extension_event ctx.sink "logseq-editor" "dblclick" fields)
          | _ -> ()
          end
      | _ -> ()

let rec scroll_parent store node =
  match Lui_store.parent store node with
  | Some parent when Ui.scrollable store parent -> Some parent
  | Some parent -> scroll_parent store parent
  | None -> None

let reveal_focused_editor (e : env) editor =
  match scroll_parent e.store editor with
  | Some port when (e.rect_of editor).h > (e.rect_of port).h ->
      (* Aligning an oversized editor to its bottom can hide the insertion point. *)
      let view = Host_interaction.clip_to_scroll_ancestors
          ~store:e.store ~rect_of:e.rect_of editor (e.rect_of port) in
      if Lui_scene.rect_empty view then [] else
      (match laid_out_editor_caret e with
       | Some caret when caret.y < view.y ->
           Ui.scroll_by e.ui e.store port (caret.y -. view.y)
       | Some caret when caret.y +. caret.h > view.y +. view.h ->
           Ui.scroll_by e.ui e.store port (caret.y +. caret.h -. view.y -. view.h)
       | _ -> [])
  | _ -> Ui.scroll_show e.ui e.store editor

let flush_pending_focus ~restore_editor =
  match !env with
  | None -> ()
  | Some e ->
    let queued = !pending_focus in
    if queued <> [] then begin
      pending_focus := [];
      List.iter
        (fun (bid, focused) ->
           if not (try_set_input_focus e bid focused) then
             pending_focus := (bid, focused) :: !pending_focus)
        (List.rev queued)
    end;
    if restore_editor then ensure_ed_focus_ e;
    (match !pending_focus_reveal with
     | Some bid ->
       (match ed_ctx e bid with
        | Some ctx when Ui.focused e.ui = ctx.sink ->
          let editor = Option.get (Lui_store.parent e.store ctx.sink) in
          if not (Lui_scene.rect_empty (Rects.get e.rects editor))
             && not (Editor_actions.initial_click_pending bid) then begin
            pending_focus_reveal := None;
            let epoch = Ui.scroll_epoch e.ui in
            e.apply_actions (reveal_focused_editor e editor);
            if Ui.scroll_epoch e.ui <> epoch then e.repaint ()
          end
        | _ -> ())
     | None -> ());
    flush_pending_multi_click e

(* ---------- dom-op dispatch ---------- *)

let file_json ?relative ?(sqlite_snapshot = false) path =
  let stat = Unix.stat path in
  [ ("path", `String path)
  ; ("name", `String (Filename.basename path))
  ; ("size", `Float (float_of_int stat.Unix.st_size))
  ; ("last-modified", `Float (stat.Unix.st_mtime *. 1000.)) ]
  @ (if sqlite_snapshot then [ ("sqlite-snapshot", `Bool true) ] else [])
  @ (match relative with
     | Some relative -> [ ("relative-path", `String relative) ]
     | None -> [])

let root_relative root path fallback =
  if String.length path >= String.length root
     && String.sub path 0 (String.length root) = root
  then
    let rest =
      String.sub path (String.length root)
        (String.length path - String.length root)
    in
    let rest =
      if Sys.win32 then String.map (function '\\' -> '/' | c -> c) rest
      else rest
    in
    if String.length rest > 0 && rest.[0] = '/' then
      String.sub rest 1 (String.length rest - 1)
    else rest
  else fallback

(* Keep host enumeration aligned with Importer.ignored_import_path so an
   unreadable .git/node_modules or an unreadable file that the importer
   would discard cannot reject an otherwise valid graph selection. *)
let ignored_import_file path =
  if String.starts_with ~prefix:"assets/" path then false
  else
    let rec ignored_parts = function
      | [] -> false
      | part :: rest ->
          String.starts_with ~prefix:"." part || part = "node_modules"
          || (part = "logseq"
              && match rest with
                 | ("bak" | "version-files" | "graphs-txid.edn") :: _ -> true
                 | _ -> false)
          || ignored_parts rest
    in
    ignored_parts (String.split_on_char '/' path)
    || let extension = String.lowercase_ascii (Filename.extension path) in
       extension <> ""
       && not (List.mem extension [ ".md"; ".markdown"; ".org"; ".js"; ".edn"; ".css" ])

let ignored_import_dir path =
  if String.starts_with ~prefix:"assets/" path then false
  else
  let rec ignored_parts = function
    | [] -> false
    | part :: rest ->
        String.starts_with ~prefix:"." part || part = "node_modules"
        || (part = "logseq"
            && match rest with
               | ("bak" | "version-files" | "graphs-txid.edn") :: _ -> true
               | _ -> false)
        || ignored_parts rest
  in
  ignored_parts (String.split_on_char '/' path)

let rec files_below ?(db_graph = false) root dir errors acc =
  let entries =
    try Sys.readdir dir
    with Sys_error _ ->
      errors := dir :: !errors;
      [||]
  in
  Array.sort String.compare entries;
  Array.fold_left
    (fun acc name ->
      if name = "." || name = ".." then acc
      else
        let path = Filename.concat dir name in
        let relative = root_relative root path name in
        if ignored_import_dir relative then acc
        else
        try
          match (Unix.lstat path).Unix.st_kind with
          | Unix.S_DIR when not db_graph || relative = "assets" ->
            files_below ~db_graph root path errors acc
          | Unix.S_REG ->
            if (if db_graph then relative <> "db.sqlite"
                  && not (String.starts_with ~prefix:"assets/" relative)
                else ignored_import_file relative) then acc
            else
              let sqlite_snapshot = db_graph && relative = "db.sqlite" in
              `Assoc (file_json ~relative ~sqlite_snapshot path) :: acc
          | _ -> acc
        with Unix.Unix_error _ ->
          errors := path :: !errors;
          acc)
    acc entries

let accept_filters accept =
  accept
  |> String.split_on_char ','
  |> List.filter_map (fun part ->
       let part = String.trim part in
       if part = "" || String.contains part '/' then None
       else if part.[0] = '.' then
         Some (String.sub part 1 (String.length part - 1))
       else Some part)

let download_destination name =
  match !test_download_dir with
  | Some dir -> Some (Filename.concat dir (Filename.basename name))
  | None -> Lui_shell.save_dialog ~default_name:name ()

let save_download ~binary parsed =
  let name = Option.value (jstr_opt "name" parsed) ~default:"download" in
  match download_destination name with
  | None -> ()
  | Some path -> (
      Random.self_init ();
      let rec create_temporary attempt =
        let temporary =
          Filename.concat (Filename.dirname path)
            (Printf.sprintf ".logseq-download-%d-%x.tmp" (Unix.getpid ())
               (Random.bits ()))
        in
        try (temporary, Unix.openfile temporary
               [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL ] 0o600)
        with Unix.Unix_error (Unix.EEXIST, _, _) ->
          if attempt >= 20 then
            invalid_arg "unable to allocate export staging file"
          else create_temporary (attempt + 1)
      in
      try
        let temporary, descriptor = create_temporary 0 in
        let data =
          if binary then
            Transit.base64_decode
              (Option.value (jstr_opt "data-b64" parsed) ~default:"")
          else Option.value (jstr_opt "text" parsed) ~default:""
        in
        let channel = Unix.out_channel_of_descr descriptor in
        (try
           output_string channel data;
           close_out channel;
           Unix.rename temporary path
         with error ->
           close_out_noerr channel;
           (try Unix.unlink temporary with Unix.Unix_error _ -> ());
           raise error)
      with error ->
        log "download save failed: %s" (Printexc.to_string error))

let scroll_into_view ~(rect_of : int -> Lui_scene.rect) ui store (id, edge) =
  let nearest () = Ui.scroll_show ui store id in
  match edge with
  | None -> nearest ()
  | Some edge ->
      match scroll_parent store id with
      | None -> []
      | Some port ->
          let viewport = rect_of port and target = rect_of id in
          let offset = match edge with `Start -> 0. | `End -> Ui.scroll_cap ui port in
          (* Keep the target visible even when a header or footer fills the viewport. *)
          let y = target.y -. viewport.y +. Ui.scroll_offset ui port -. offset in
          if y >= 0. && y +. target.h <= viewport.h then Ui.scroll_to ui store port offset
          else nearest ()

let dom_op ?(keyboard_focus = false) (e : env) (op : string) (body : string) =
  let parsed =
    match J.from_string body with
    | exception _ -> `Assoc []
    | j -> j
  in
  let ref_ =
    match jget "ref" parsed with Some r -> r | None -> `Null
  in
  let target = resolve_ref e ref_ in
  match op with
  | "measure-node" ->
    (match target with
     | Some id ->
       (* Painted rects are the truth for out-of-flow nodes: a popup's
          flex absolute_layout keeps its in-flow placeholder (stretched
          inside the overlay container), while the scene cache records
          the rect actually painted. Fall back to the on-demand rect
          only while the node has not painted yet. *)
       let r =
         let p = Rects.get e.rects id in
         if Lui_scene.rect_empty p then e.rect_of id else p
       in
       reply "node-rect"
         (`Assoc
            [ ("nodeId", `Int id)
            ; ("rect", rect_json ~scale:(e.scale ()) r)
            ; ("ref", ref_) ])
     | None -> reply "node-rect" (`Assoc [("rect", `Null); ("ref", ref_)]))
  | "natural-size" ->
    (match target with
     | Some id ->
       (match e.image_size_of id with
        | Some (width, height, url) ->
          reply "node-natural-size"
            (`Assoc
               [ ("nodeId", `Int id); ("width", `Int width); ("height", `Int height)
               ; ("url", `String url) ])
        | None -> ())
     | None -> ())
  | "scroll-into-view" | "scroll-to-node" ->
    (match target with
     | Some id ->
         let edge = Option.map (function
           | "start" -> `Start
           | "end" -> `End
           | _ -> invalid_arg "Unknown scroll edge") (jstr_opt "edge" parsed) in
         e.apply_actions (scroll_into_view ~rect_of:e.rect_of e.ui e.store (id, edge))
     | None -> ())
  | "scroll-row-into-view" ->
    (match
       Option.bind (jget "row" parsed) (resolve_ref e)
     with
     | Some row -> e.apply_actions (Ui.scroll_show e.ui e.store row)
     | None -> ())
  | "scroll-table-cell-into-view" ->
    let rec ancestor cls id =
      if cls_has e id cls then Some id
      else Option.bind (Lui_store.parent e.store id) (ancestor cls)
    in
    Option.iter (fun cell ->
      match ancestor "ls-table-rows" cell, ancestor "ls-table-row" cell with
      | Some scroller, Some row ->
          let target = e.rect_of cell and viewport = e.rect_of scroller in
          let left = viewport.x and right = viewport.x +. viewport.w in
          let free_left =
            (* Like Web, a clipped row is the scrollport for its sticky
               columns, which move with the row. *)
            if Lui_store.string_prop e.store row "overflow" = Some "hidden" then left
            else
              let pinned =
                List.find_map (fun node ->
                  let id = Lui_store.node_id node in
                  if cls_has e id "sticky-columns" then Some (e.rect_of id) else None)
                  (Lui_store.children e.store row)
              in
              match pinned with
              | Some r -> max left (r.x +. r.w)
              | None -> left
          in
          if free_left < right && not (Lui_scene.rect_empty target) then begin
            (* Keep the same centering and pinned-strip boundary as Web. *)
            let dx =
              if target.x < left then
                min (target.x -. free_left)
                  (target.x -. left +. (target.w -. viewport.w) /. 2.)
              else if target.x < free_left then target.x -. free_left
              else min (target.x -. free_left) (max 0. (target.x +. target.w -. right))
            in
            if dx <> 0. then
              e.apply_actions (Ui.scroll_by ~axis:Ui.X e.ui e.store scroller dx)
          end
      | _ -> ()) target
  | "scroll-by" ->
    (match target with
     | Some id ->
       (* Element coordinates cross the host boundary in logical pixels;
          LUI scroll offsets are device pixels. *)
       let scale = e.scale () in
       let dx = jfloat "dx" parsed *. scale
       and dy = jfloat "dy" parsed *. scale in
       if dx <> 0. then
         e.apply_actions (Ui.scroll_by ~axis:Ui.X e.ui e.store id dx);
       if dy <> 0. then
         e.apply_actions (Ui.scroll_by e.ui e.store id dy)
     | None -> ())
  | "set-scroll-top" ->
    (match target with
     | Some id ->
       (* Element coordinates cross the host boundary in logical pixels;
          LUI scroll offsets are device pixels. *)
       let top = jfloat "top" parsed *. e.scale () in
       let already_queued =
         List.exists (fun job -> job.scroll_node = id) !pending_scroll_tops
       in
       let reachable = top <= Ui.scroll_cap e.ui id +. 0.001 in
       if not already_queued && reachable then
         e.apply_actions (Ui.scroll_to e.ui e.store id top)
       else if jbool_opt "clamp" parsed <> Some false then queue_scroll_top id top
     | None -> ())
  | "focus" ->
    (match target with
     | Some id when List.mem id (Lui_store.root_ids e.store) ->
       (* The document/body placeholder resolves to the store root for
          measurement. Focusing it has browser body semantics instead:
          no native control remains focused. *)
       Ui.set_focused ~kbd:false e.ui e.store 0;
       Dom_ext.note_active_node 0;
       e.focused_text_input 0
     | Some id when id <> 0 ->
       let pill_control = Lui_query.data_attr e.store id "data-bottom-row-nav" = Some "true" in
       let table_cell = Lui_query.data_attr e.store id "data-table-keyboard-nav" = Some "true" in
       let kbd = keyboard_focus || ((pill_control || table_cell) && Ui.keyboard_input e.ui) in
       let focus id =
         Ui.set_focused ~kbd e.ui e.store id;
         if Ui.focused e.ui = id then begin
           Dom_ext.note_active_node id;
           e.focused_text_input id;
           true
         end else false
       in
       if not (focus id) && pill_control then begin
         (* All pills may fit after a resize, leaving no visible Expand
            button. Keep the handoff inside the same rendered row. *)
         let rec find_row id =
           if Option.is_some (Lui_query.data_attr e.store id "data-bottom-properties-row")
           then Some id
           else Option.bind (Lui_store.parent e.store id) find_row
         in
         Option.iter (fun row ->
           Lui_focus.focusables e.store ~scope:(Some row)
           |> List.exists (fun candidate ->
             not (Lui_scene.rect_empty (e.rect_of candidate)) && focus candidate)
           |> ignore) (find_row id)
       end
     | _ -> ())
  | "set-value" | "set-text" | "set-text-content" ->
    (match target with
     | Some id ->
       let text =
         match jstr_opt "value" parsed with
         | Some _ as v -> v
         | None -> jstr_opt "text" parsed
       in
       (match text with
        | Some text -> set_named e id "text" (StringValue text)
        | None -> ())
     | None -> ())
  | "set-checked" ->
    (match target with
     | Some id ->
       let checked =
         match jget "checked" parsed with
         | Some (`Bool b) -> b
         | _ -> false
       in
       set_named e id "checked" (BoolValue checked)
     | None -> ())
  | "set-attr" ->
    (match target with
     | Some id -> (
         match jstr_opt "name" parsed, jstr_opt "value" parsed with
         | Some name, Some value ->
           put_attrs e id (set_attr_pair (attrs_of e id) name value)
         | _ -> ())
     | None -> ())
  | "remove-attr" ->
    (match target with
     | Some id -> (
         match jstr_opt "name" parsed with
         | Some name ->
           put_attrs e id (List.remove_assoc name (attrs_of e id))
         | None -> ())
     | None -> ())
  | "set-class" ->
    (match target with
     | Some id -> (
         match jstr_opt "class" parsed with
         | Some cls -> set_named e id "style-class" (StringValue cls)
         | None -> ())
     | None -> ())
  | "class-add" | "class-remove" ->
    (match target with
     | Some id -> (
         match jstr_opt "class" parsed with
         | Some token ->
           let current =
             Option.value
               (Lui_store.string_prop e.store id "style-class")
               ~default:""
           in
           let classes = String.split_on_char ' ' current
                         |> List.filter (fun c -> c <> "") in
           let next =
             if op = "class-add" then
               if List.mem token classes then classes
               else classes @ [ token ]
             else List.filter (fun c -> c <> token) classes
           in
           set_named e id "style-class"
             (StringValue (String.concat " " next))
         | None -> ())
     | None -> ())
  | "style-set-property" ->
    (match jstr_opt "property" parsed, jstr_opt "value" parsed with
     | Some name, Some value ->
       if
         String.length name > 2
         && String.sub name 0 2 = "--"
       then begin
         (* CSS custom property — app-level var write; lands in the
            active mode's table so color_of sees it next repaint. *)
         Theme_vars.set_var name value;
         e.repaint ()
       end
       else
         (match target with
          | Some id ->
            let attrs = attrs_of e id in
            let style =
              Option.value (List.assoc_opt "style" attrs) ~default:""
            in
            put_attrs e id
              (set_attr_pair attrs "style"
                 (style_set_decl style name value))
          | None -> ())
     | _ -> ())
  | "remove" ->
    (match target with
     | Some id -> (
         match Lui_store.parent e.store id with
         | Some parent ->
           e.apply_batch
             { generation = 0
             ; ops =
                 [ RemoveChild (parent, id); DropNode id ] }
         | None -> ())
     | None -> ())
  | "dump-frames" ->
    List.iter
      (fun id ->
         let kind = Lui_store.kind e.store id in
         log "dom node %d kind=%s" id kind)
      (Lui_store.preorder e.store)
  | "select" ->
    (match target with
     | Some id when id <> 0 ->
       e.apply_actions (Ui.store_changed e.ui e.store);
       Ui.set_focused e.ui e.store id;
       if Ui.focused e.ui = id then
         e.apply_actions
           (Ui.set_selection e.ui e.store id ~anchor:0
              ~caret:(String.length (Ui.shadow e.ui)))
     | _ -> ())
  | "set-selection-range" ->
    (* Shared callers compute offsets with native string semantics,
       so start/end arrive as byte positions — the same units the
       text session uses. Ui.set_selection clamps and rounds them to
       UTF-8 boundaries like the browser clamps to the field length. *)
    (match target with
     | Some id when id <> 0 ->
       let s = int_of_float (jfloat "start" parsed)
       and en = int_of_float (jfloat "end" parsed) in
       e.apply_actions (Ui.store_changed e.ui e.store);
       e.apply_actions (Ui.set_selection e.ui e.store id ~anchor:s ~caret:en)
     | _ -> ())
  | "set-document-title" ->
    Option.iter
      (fun title -> ignore (Lui_shell.set_window_title title))
      (jstr_opt "title" parsed)
  | "download-text" -> save_download ~binary:false parsed
  | "download-binary" -> save_download ~binary:true parsed
  | "open-file-picker" -> (
      let request = jint_opt "request" parsed in
      let directory =
        match jbool_opt "directory" parsed with
        | Some value -> value
        | None -> false
      in
      let multiple =
        match jbool_opt "multiple" parsed with
        | Some value -> value
        | None -> false
      in
      let filters =
        match jstr_opt "accept" parsed with
        | Some accept -> accept_filters accept
        | None -> []
      in
      (* A SQLite-only directory picker is the DB graph recovery picker.
         Legacy file-graph import keeps its own directory filtering. *)
      let db_graph = directory && filters = ["sqlite"] in
      let db_backup = not directory && filters = ["sqlite"; "zip"] in
      let complete paths =
        match request with
      | None -> ()
      | Some request ->
        let errors = ref [] in
        let files =
          match paths with
          | None -> `List []
          | Some paths ->
            `List
              (List.concat_map
                 (fun path ->
                   if directory then List.rev (files_below ~db_graph path path errors [])
                   else
                     try
                       let sqlite_snapshot =
                         db_backup && String.lowercase_ascii (Filename.extension path) = ".sqlite"
                       in
                       let primary = `Assoc (file_json ~sqlite_snapshot path) in
                       let parent = Filename.dirname path in
                       let assets = Filename.concat parent "assets" in
                       if sqlite_snapshot then
                         (match (Unix.lstat assets).Unix.st_kind with
                          | Unix.S_DIR ->
                              primary :: List.rev (files_below ~db_graph:true parent assets errors [])
                          | _ -> [primary]
                          | exception Unix.Unix_error (Unix.ENOENT, _, _) -> [primary])
                       else [primary]
                     with Unix.Unix_error _ ->
                       errors := path :: !errors;
                       [])
                 paths)
        in
        (match !errors with
         | unreadable :: _ ->
           reply "files-picked"
             (`Assoc
                [ ("request", `Int request)
                ; ("error", `String ("Unreadable import path: " ^ unreadable)) ])
         | [] when db_graph && paths = None ->
           reply "files-picked" (`Assoc [ ("request", `Int request); ("cancelled", `Bool true) ])
         | [] ->
           reply "files-picked"
             (`Assoc [ ("request", `Int request); ("files", files) ]))
      in
      let started =
        Lui_shell.open_dialog_async ~dirs:directory ~files:(not directory)
          ~multi:multiple ~filters complete
      in
      if not started then
        complete
          (Lui_shell.open_dialog ~dirs:directory ~files:(not directory)
             ~multi:multiple ~filters ()))
  | "click" | "katex-pending" | "hljs-pending"
  | "imperative-attach" | "imperative-detach" -> ()
  | "caret-rect" | "selection-rects" | "offset-at" | "line-ranges" | "scroll-height" ->
    (* Editor conduit over the rendered .ed-r text runs — the host's
       twin of getClientRects over DOM text nodes. The sink node
       (ed-sink-<block-id>) carries the "runs" prop listing each run's
       model-unit span in document order; it zips against the .ed-r
       elements under the sink's parent. Convert host device pixels to
       logical coordinates at this conduit boundary. Rects are relative
       to the block editor; ox/oy is its window-space origin. A miss replies with the contract's
       no-data values so the app's measure loop keeps cycling. *)
    (match jstr_opt "block-id" parsed with
     | None -> ()
     | Some bid -> (
       match ed_ctx e bid with
       | None -> ()
       | Some ctx -> (
         match op with
         | "caret-rect" ->
           (match jint_opt "offset" parsed with
            | Some off ->
              let upstream = jbool_opt "upstream" parsed = Some true in
              let x, y, h = caret_rect ~upstream e ctx off in
              reply "caret-rect"
                (`Assoc
                   [ ("block-id", `String bid)
                   ; ("offset", `Int off)
                   ; ("upstream", `Bool upstream)
                   ; ("x", `Float (x/.e.scale ())); ("y", `Float (y/.e.scale ()))
                   ; ("h", `Float (h/.e.scale ()))
                   ; ("ox", `Float (ctx.ox/.e.scale ())); ("oy", `Float (ctx.oy/.e.scale ())) ])
            | None -> ())
         | "selection-rects" ->
           (match jint_opt "first" parsed,jint_opt "last" parsed with
            | Some first,Some last ->
              let rects=selection_rects e ctx (first,last) |> List.map (fun (rect:Lui_scene.rect) ->
                `Assoc ["x",`Float (rect.x/.e.scale ());"y",`Float (rect.y/.e.scale ());
                  "w",`Float (rect.w/.e.scale ());"h",`Float (rect.h/.e.scale ())]) in
              reply "selection-rects" (`Assoc ["block-id",`String bid;"first",`Int first;
                "last",`Int last;"rects",`List rects])
            | _ -> ())
         | "offset-at" ->
           (match (jint_opt "x" parsed, jint_opt "y" parsed) with
            | Some x, Some y ->
              let off = offset_at e ctx (int_of_float (Float.round (float x*.e.scale ())))
                (int_of_float (Float.round (float y*.e.scale ()))) in
              reply "offset-at"
                (`Assoc
                   [ ("block-id", `String bid)
                   ; ("x", `Int x)
                   ; ("y", `Int y)
                   ; ("offset", `Int off) ])
            | _ -> ())
         | "line-ranges" ->
           reply "line-ranges"
             (`Assoc
                [ ("block-id", `String bid)
                ; ("ranges", `String (line_ranges e ctx)) ])
         | "scroll-height" ->
           reply "scroll-height"
             (`Assoc
                [ ("block-id", `String bid)
                ; ("height", `Float (scroll_height e ctx/.e.scale ())) ])
         | _ -> ())))
  | "set-input-focus" ->
    (* the conduit contract is a handshake: after the host moves its
       text input onto the sink it pushes the "focus"/"blur" extension
       event back — Edit_input.Focus folds into
       Editor_state.focused_block, which is_focused reads to consume the
       pending_focus arm. Without the event the app's focus-retry loops
       forever. The request may beat the sink's mount patch (the app
       emits focus_input as soon as can_focus answers) — queue it for
       the late mount instead of dropping it; the next applied batch
       replays it. *)
    (match (jstr_opt "block-id" parsed, jbool_opt "focused" parsed) with
     | Some bid, Some focused ->
       if not (try_set_input_focus e bid focused) then
         queue_input_focus bid focused
     | _ -> ())
  | other -> log "dom-op %s unsupported: %s" other body

(* ---------- top-level envelope dispatch ---------- *)

let clipboard_write_id = ref 0

let clipboard_file_paths ?(gnome = false) payload =
  let lines = List.map String.trim (String.split_on_char '\n' payload) in
  let lines =
    if gnome then
      match lines with ("copy" | "cut") :: rest -> rest | _ -> []
    else lines
  in
  List.filter_map (fun line ->
    if line = "" || String.starts_with ~prefix:"#" line then None
    else
      let uri = Uri.of_string line in
      match Uri.scheme uri, Uri.host uri, Uri.userinfo uri, Uri.port uri with
      | Some "file", (None | Some "" | Some "localhost"), None, None
        when Uri.verbatim_query uri = None && Uri.fragment uri = None
             && String.starts_with ~prefix:"/" (Uri.path uri) ->
          let path = Platform_native.file_uri_path uri in
          if String.contains path '\x00' then None else Some path
      | _ -> None) lines

external clipboard_read_sdl : string -> string option
  = "logseq_native_clipboard_read_sdl"

external clipboard_read_windows_bitmap : unit -> string option
  = "logseq_native_clipboard_read_windows_bitmap"

external clipboard_read_windows_files : unit -> string array
  = "logseq_native_clipboard_read_windows_files"

let windows_clipboard_paths () =
  Array.to_list (clipboard_read_windows_files ())

let linux_clipboard_paths () =
  match Option.fold ~none:[] ~some:clipboard_file_paths (clipboard_read_sdl "text/uri-list") with
  | [] ->
      Option.fold ~none:[] ~some:(clipboard_file_paths ~gnome:true)
        (clipboard_read_sdl "x-special/gnome-copied-files")
  | paths -> paths

let clipboard_image () =
  if Sys.win32 then
    let png = match clipboard_read_sdl "image/png" with
      | Some _ as png -> png
      | None -> clipboard_read_windows_bitmap ()
    in
    Option.map (Ui_dom_native.clipboard_memory_file ~name:"image.png" ~mime:"image/png") png
  else
    List.find_map (fun (mime, name) ->
      Option.map (Ui_dom_native.clipboard_memory_file ~name ~mime)
        (clipboard_read_sdl mime))
      [ "image/png", "image.png"; "image/jpeg", "image.jpg"
      ; "image/webp", "image.webp" ]

external open_confirmed_clipboard_file : string -> Unix.file_descr option
  = "logseq_native_open_confirmed_clipboard_file"

let open_confirmed_path path =
  let open_file = if Sys.win32 then Asset_dom.open_regular_file else open_confirmed_clipboard_file in
  Option.map Unix.in_channel_of_descr (open_file path)

let prepare_confirmed_clipboard_file ~repo path =
  Asset_dom.prepare_path_asset ~repo (fun () -> open_confirmed_path path)

let open_linux_picked_file path =
  match Unix.realpath path with
  | resolved -> open_confirmed_clipboard_file resolved
  | exception Unix.Unix_error _ -> None

external clipboard_write_png_call : string -> bool
  = "logseq_native_clipboard_write_png"

external clipboard_write_blocks_sdl : string -> string -> string -> bool -> bool -> bool
  = "logseq_native_clipboard_write_blocks_sdl"

let clipboard_write payload =
  let invalid () = invalid_arg "Invalid native clipboard write request" in
  if not (String.is_valid_utf_8 payload) then invalid ();
  let parsed = try J.from_string payload with Yojson.Json_error _ -> invalid () in
  let id,content = match parsed with
    | `Assoc fields ->
        let keys = List.sort String.compare (List.map fst fields) in
        let string_field name = match List.assoc_opt name fields with
          | Some (`String value) -> value
          | _ -> invalid () in
        let id = string_field "request-id" in
        (match keys with
         | ["request-id";"text"] -> id,`Text (string_field "text")
         | ["html";"request-id";"text"] ->
             id,`Rich_text (string_field "text", string_field "html")
         | ["html";"logseq";"request-id";"text"]
         | ["html";"logseq";"request-id";"require-rich";"text"] ->
             let require_rich = match List.assoc_opt "require-rich" fields with
               | None -> false
               | Some (`Bool required) -> required
               | _ -> invalid () in
             id,`Blocks (string_field "text", string_field "html",
                         string_field "logseq", require_rich)
         | ["image-png";"request-id"] ->
             let encoded = string_field "image-png" in
             let data =
               try Transit.base64_decode encoded
               with _ -> invalid ()
             in
             id,`Png data
         | _ -> invalid ())
    | _ -> invalid () in
  let sequence = match int_of_string_opt id with
    | Some n when n > 0 && string_of_int n = id -> n
    | _ -> invalid () in
  if Option.is_none !env then invalid_arg "Native host is disconnected";
  let wayland = Native_window.is_wayland () in
  let write () =
    match content with
    | `Png data -> clipboard_write_png_call data
    | `Text text -> Lui_shell.clipboard_write text
    | `Rich_text (text, html) ->
        if wayland then
          String.is_valid_utf_8 text && not (String.contains text '\000')
          && String.is_valid_utf_8 html
          && clipboard_write_blocks_sdl text html "" false false
        else
          Lui_shell.clipboard_write_formats
            ["text/plain", text; "text/html", html]
    | `Blocks (text, html, logseq, require_rich) ->
        if wayland then
          String.is_valid_utf_8 text && not (String.contains text '\000')
          && String.is_valid_utf_8 html && String.is_valid_utf_8 logseq
          && clipboard_write_blocks_sdl text html logseq require_rich true
        else
          Lui_shell.clipboard_write_formats
            ["text/plain", text; "text/html", html; "application/logseq", logseq] in
  let respond ok =
    let fields = ["request-id",`String id;"ok",`Bool ok] in
    let fields = if ok then fields else
      fields @ ["error",`String "Native clipboard ownership was refused"] in
    reply "clipboard-write-result" (`Assoc fields) in
  let sync_wayland = match content with
    | `Blocks (_, _, _, require_rich) -> wayland && require_rich
    | _ -> false in
  let write_after_unlock =
    Native_embed.with_entry_lock (fun () ->
      if sequence <= !clipboard_write_id || sequence > !(Platform.clipboard_write_id)
      then invalid ();
      clipboard_write_id := sequence;
      if not (Hashtbl.mem Platform.clipboard_writes id) then false
      else if sync_wayland then true
      else (respond (write ()); false)) in
  (* Wayland synchronization can dispatch SDL window events, whose callbacks
     may enter the application. Keep the entry lock free during the write. *)
  if write_after_unlock then begin
    let ok = write () in
    Native_embed.with_entry_lock (fun () -> respond ok)
  end

type credential_operation = Get | Set of string | Delete | Add of string

external credential_call : int -> string -> string -> string -> bool -> int * string option
  = "logseq_native_credential"

let basic_credentials_file () =
  Filename.concat (Platform_native.app_support_dir ()) "credentials-basic-text.json"

let basic_credentials_lock_file () = basic_credentials_file () ^ ".lock"

let basic_credential_key service account =
  string_of_int (String.length service) ^ "\n" ^ service ^ "\n" ^ account

let read_basic_credentials_unlocked () =
  let items = Hashtbl.create 8 in
  let path = basic_credentials_file () in
  (match Unix.openfile path [ Unix.O_RDONLY ] 0 with
   | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
   | descriptor ->
       let channel = Unix.in_channel_of_descr descriptor in
       let json = Fun.protect ~finally:(fun () -> close_in_noerr channel)
         (fun () -> J.from_channel channel) in
       (match json with
        | `Assoc fields ->
            (match List.assoc_opt "items" fields with
             | Some (`Assoc entries) ->
                 List.iter
                   (fun (key, value) ->
                      match value with
                      | `String encoded ->
                          Hashtbl.replace items key (Transit.base64_decode encoded)
                      | _ -> invalid_arg "Invalid basic credential item encoding")
                   entries
             | _ -> invalid_arg "Invalid basic credential store encoding")
        | _ -> invalid_arg "Invalid basic credential store encoding"));
  items

let write_basic_credentials_unlocked items =
  let entries = Hashtbl.fold
    (fun key value acc -> (key, `String (b64_of_string value)) :: acc)
    items [] in
  let json = `Assoc [ "version", `Int 1; "items", `Assoc entries ] in
  Platform_native.write_atomic_file
    (basic_credentials_file ()) "credentials-basic-text-" (J.to_string json)

let basic_credential_call code service account input =
  Platform_native.with_file_lock (basic_credentials_lock_file ()) (fun () ->
    let items = read_basic_credentials_unlocked () in
    let key = basic_credential_key service account in
    match code with
    | 0 ->
        (match Hashtbl.find_opt items key with
         | Some value -> 0, Some value
         | None -> 1, None)
    | 1 ->
        Hashtbl.replace items key input;
        write_basic_credentials_unlocked items;
        0, None
    | 2 ->
        if Hashtbl.mem items key then begin
          Hashtbl.remove items key;
          write_basic_credentials_unlocked items;
          0, None
        end else 1, None
    | 3 ->
        if Hashtbl.mem items key then 3, None
        else begin
          Hashtbl.replace items key input;
          write_basic_credentials_unlocked items;
          0, None
        end
    | _ -> invalid_arg "Unknown native credential operation")

let basic_credential_call_safe code service account input =
  try basic_credential_call code service account input
  with _ ->
    filelog "basic-text credential fallback failed";
    3, None

let delete_credential_status native_status fallback_status =
  let operation_error status = status <> 0 && status <> 1 && status <> 4 in
  if operation_error native_status || operation_error fallback_status then 3
  else if native_status = 0 || fallback_status = 0 then 0
  else if native_status = 4 && fallback_status = 4 then 4
  else 1

let credential_call_with_basic_fallback code service account input interactive =
  let status, value = credential_call code service account input interactive in
  if Platform_native.native_system <> "Linux" then status, value
  else if code = 2 then
    let fallback_status, _ = basic_credential_call_safe code service account input in
    delete_credential_status status fallback_status, None
  else if status = 4 then basic_credential_call_safe code service account input
  else status, value

let keychain payload =
  let json = J.from_string payload in
  let required key = match J.Util.member key json with
    | `String value when value <> "" -> value
    | _ -> invalid_arg "Incomplete native keychain request" in
  let id = required "request-id" and service = required "service"
  and account = required "account" in
  let operation = match required "operation" with
    | "get" -> Get
    | "set" -> Set (J.Util.member "value" json |> J.Util.to_string)
    | "delete" -> Delete
    | "add" -> Add (J.Util.member "value" json |> J.Util.to_string)
    | _ -> invalid_arg "Unknown native keychain operation" in
  let code, input = match operation with
    | Get -> 0,"" | Set value -> 1,value | Delete -> 2,"" | Add value -> 3,value in
  let interactive = J.Util.member "interactive" json |> J.Util.to_bool in
  let status, value = credential_call_with_basic_fallback code service account input interactive in
  let status = match status with
    | 0 -> "ok" | 1 -> "not-found" | 2 -> "invalid-data"
    | 3 -> "error" | 4 -> "unsupported"
    | 5 -> "access-required" | 6 -> "access-cancelled"
    | _ -> invalid_arg "Unknown native credential status" in
  reply "keychain-result" (`Assoc (["request-id",`String id; "status",`String status]
    @ match value with Some value -> ["value",`String value] | None -> []))

let handle ?(keyboard_focus = false) (envelope : string) =
  match String.index_opt envelope '\n' with
  | None when envelope = "clipboard-write" ->
      invalid_arg "Invalid native clipboard write request"
  | None -> ()
  | Some i -> (
      let name = String.sub envelope 0 i in
      let payload =
        String.sub envelope (i + 1) (String.length envelope - i - 1)
      in
      match name with
      | "clipboard-write" -> clipboard_write payload
      | "keychain" -> keychain payload
      | _ -> match !env with
      | None -> ()
      | Some e -> (
          match name with
          | "native-performance-toggle" -> e.toggle_native_performance ()
          | "clipboard" ->
            ignore (Lui_shell.clipboard_write payload)
          | "clipboard-read" ->
            let text =
              Option.value (Lui_shell.clipboard_read ()) ~default:""
            in
            let fields = ["text", `String text] in
            let fields = match Lui_shell.clipboard_read_format "application/logseq" with
              | Some logseq -> fields @ ["logseq", `String logseq]
              | None -> fields in
            reply "clipboard-read" (`Assoc fields)
          | "open-url" ->
            let url =
              (* Host.open_url sends the URL itself; SDK/plugin bridges may
                 already have encoded it as JSON. *)
              match (try Some (J.from_string payload) with Yojson.Json_error _ -> None) with
              | Some (`Assoc _ as j) -> (
                  match jstr_opt "url" j with
                  | Some u -> u
                  | None -> payload)
              | Some (`String u) -> u
              | _ -> payload
            in
            if String.starts_with ~prefix:"#/" url then begin
              (* The browser/Electron host opens graph deep links in a new
                 window or tab. Native keeps windows process-isolated and
                 lets the shared per-graph db-worker daemon arbitrate data
                 access, so spawn another host process with the deep-link
                 hash instead of handing the fragment to the system
                 browser. *)
              open_native_window Sys.executable_name ["--initial-hash"; url]
            end
            else if String.starts_with ~prefix:"logseq://graph/" url then
              e.open_graph_link url
            else ignore (Lui_shell.open_url url)
          | "ui-state" ->
            let state = J.from_string payload in
            let data = J.Util.member "data" state in
            (match jstr_opt "theme" data with
             | None -> ()
             | Some name ->
               Theme_vars.set_dark (Ui_theme.mode_of_string name = Ui_theme.Dark));
            Option.iter Theme_vars.set_accent (jstr_opt "color" data);
            Option.iter (fun uses_radix -> Theme_vars.code_uses_radix := uses_radix)
              (jbool_opt "code-uses-radix" state);
            e.repaint ()
          | "theme-snapshot" ->
            Theme_vars.install_snapshot payload;
            filelog "theme-snapshot installed: light=%d dark=%d"
              (Theme_vars.count_of_mode Lui_theme.Light)
              (Theme_vars.count_of_mode Lui_theme.Dark);
            e.repaint ()
          | "app-icons" -> Host_icons.install payload
          | "dom-op" -> (
              match String.index_opt payload '\n' with
              | Some j ->
                let op = String.sub payload 0 j in
                let body =
                  String.sub payload (j + 1)
                    (String.length payload - j - 1)
                in
                dom_op ~keyboard_focus e op body
              | None -> ())
          | "native-menu-popup" ->
            (match J.from_string payload with
             | `Assoc _ as spec ->
               let tag = popup_native_menu spec in
               reply "native-menu-select"
                 (`Assoc [ "detail", `Assoc [ "tag", `Int tag ] ])
             | _ -> ())
          | "pdf-popout" ->
            (match J.from_string payload with
             | `Assoc _ as j ->
               (match jstr_opt "uuid" j, jstr_opt "hash" j with
                | Some uuid, Some hash when String.starts_with ~prefix:"#/" hash ->
                  let executable = Sys.executable_name in
                  let optional name value =
                    match value with
                    | Some value when value <> "" -> [name; value]
                    | _ -> []
                  in
                  let args =
                    ["--initial-hash"; hash; "--pdf-open"; uuid]
                    @ optional "--pdf-dbid" (jstr_opt "dbid" j)
                    @ optional "--pdf-page" (jstr_opt "page" j)
                    @ optional "--pdf-highlight" (jstr_opt "highlight" j)
                    @ optional "--pdf-external-url" (jstr_opt "external_url" j)
                    @ optional "--pdf-path" (jstr_opt "path" j)
                  in
                  open_native_window executable args
                | _ -> ())
             | _ -> ())
          | "window-close" ->
              let open Sdl3.Sdl in
              (match Event.push (Event.create ~typ:event_window_close_requested ()) with
               | Ok () -> ()
               | Error (`Msg message) -> failwith ("SDL: " ^ message))
          | "save-file" ->
            ignore (Lui_shell.save_dialog ())
          | "open-file-picker" ->
            ignore (Lui_shell.open_dialog ())
          | "notify" ->
            (match J.from_string payload with
             | `Assoc _ as j ->
               ignore
                 (Lui_shell.notify ~id:"logseq"
                    ~title:
                      (Option.value (jstr_opt "title" j)
                         ~default:"logseq")
                    ?subtitle:(jstr_opt "subtitle" j)
                    ~body:
                      (Option.value (jstr_opt "body" j) ~default:"")
                    ())
             | _ -> ())
          | other -> log "platform request %s unsupported" other))

let name_of req =
  try String.sub req 0 (String.index req '\n') with _ -> "?"

(* Only the noninteractive credential read can run before the window exists. *)
let restore_session () =
  let prefix = "keychain\n" in
  let startup_read request =
    String.starts_with ~prefix request &&
    let offset = String.length prefix in
    let json = J.from_string (String.sub request offset (String.length request - offset)) in
    J.Util.member "operation" json = `String "get" &&
    J.Util.member "interactive" json = `Bool false
  in
  List.iter (fun request -> handle request) (Bridge.take_matching_requests startup_read)

let start_accessory initialize =
  (* The database event stream outlives startup. Hand the ordered
     batches to the SDL thread without joining the stream's domain. *)
  let result = Event.new_channel () in
  let handoff = ref false in
  let run () =
    let initial = initialize () in
    restore_session ();
    let batches = ref [initial] in
    while not !handoff do
      Host.await_task ();
      batches := Native_embed.pump () :: !batches
    done;
    List.concat (List.rev !batches)
  in
  ignore (Domain.spawn (fun () ->
    let outcome = try Ok (run ()) with exn -> Error (exn, Printexc.get_raw_backtrace ()) in
    Event.sync (Event.send result outcome)));
  fun () ->
    Host.enqueue (fun () -> handoff := true);
    match Event.sync (Event.receive result) with
    | Ok patches -> patches
    | Error (exn, bt) -> Printexc.raise_with_backtrace exn bt

let drain window =
  let module Window = Sdl3.Categories.Video.Window in
  let apply action = match action window with
    | Ok () -> ()
    | Error (`Msg message) -> log "Window action failed: %s" message in
  List.iter
    (fun req ->
       let t0 = Unix.gettimeofday () in
       (match req with
        | "window-minimize\n" -> apply Window.minimize
        | "window-maximize\n" -> apply Window.maximize
        | "window-restore\n" -> apply Window.restore
        | _ -> handle req);
       let dt = Unix.gettimeofday () -. t0 in
       if dt > 0.005 then
         Daemon_client.boot_mark
           (Printf.sprintf "hostreq %.0fms %s" (dt *. 1000.)
              (name_of req)))
    (Bridge.take_requests ());
  Graph_download.drain ~choose:download_destination

let drain_dom_focus ?(keyboard_focus = false) () =
  let focus_request req =
    String.starts_with ~prefix:"dom-op\nfocus\n" req
    || String.starts_with ~prefix:"dom-op\nset-input-focus\n" req
  in
  List.iter (handle ~keyboard_focus) (Bridge.take_matching_requests focus_request)
