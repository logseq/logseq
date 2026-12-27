(* Web-entry scenarios for the shared editor view + input layer.

   Owns everything that cannot compile or does not mean the same thing
   under native compilation:
   - Stub_dom browser globals (Melange-only externals)
   - UTF-16 code-unit model semantics (Edit_model.U16 over real JS
     strings — see Edit_view_test.run_web)
   - the web Asset_dom view (the native Asset_dom module is a
     different surface with no ready_for/asset_container API)

   The runtime-portable scenarios live in Edit_view_test.run — this
   entry supplies the web [env] and also drives run_web so the
   U16-only suites keep executing here. *)

open Test_check
module DM = Drive.Model
module S = Drive.Session

let env : Edit_view_test.env =
  { install = Stub_dom.install
  ; utf16 = true
  ; register_extensions =
      (fun registry ->
        Logseq_emoji.register registry;
        Logseq_katex.register registry;
        Logseq_el.register registry;
        Logseq_editor.register registry;
        Logseq_codemirror.register registry;
        Logseq_virt.register registry)
  }

let sel str =
  match DM.selector_of_string str with
  | Some x -> x
  | None -> failwith ("bad selector " ^ str)

let asset_view ?(render = Asset_dom.asset_container) uuid =
  let original = Test_check.block uuid "Image" in
  let b = { original with Model.block_asset_type = Some "png" } in
  fun _context _model _send -> Lui_elements.scoped (fun context ->
    let ready = Asset_dom.ready_for uuid "png" context in
    Signal.set ready true;
    render uuid b)

let test_loaded_asset () =
  env.install ();
  let uuid = "loaded-image-regression" in
  let cache_key = Asset_store.cache_key (Runtime.repo ()) (uuid ^ ".png") in
  Hashtbl.replace Asset_store.url_cache cache_key "blob:loaded-image-regression";
  (try
     let s = S.mount ~profile:Logseq_editor.web_profile ~initial:()
       ~reducer:(fun () () -> ()) ~view:(asset_view uuid) () in
     check "loaded asset mounts without interrupting the page flush"
       (Option.is_some (DM.first s.S.tree (sel "prop:accessibility-identifier=\"asset-img-loaded-image-regression\"")))
   with Invalid_argument message ->
     check ("loaded asset mounts without interrupting the page flush: " ^ message) false);
  Hashtbl.remove Asset_store.url_cache cache_key;
  Hashtbl.remove Asset_dom.ready_sigs uuid

let test_repeated_image_controls () =
  env.install ();
  Asset_dom.install ();
  let uuid = "repeated-image" in
  let cache_key = Asset_store.cache_key (Runtime.repo ()) (uuid ^ ".png") in
  Hashtbl.replace Asset_store.url_cache cache_key "blob:repeated-image";
  let render uuid b =
    let reference = Option.get !Render_inline.inline_asset_renderer in
    Lui_elements.column
      [ Asset_dom.asset_container uuid b
      ; reference Render_inline.Standalone_reference uuid b
      ; reference Render_inline.Standalone_reference uuid b ] in
  let s = S.mount ~profile:Logseq_editor.web_profile ~initial:()
    ~reducer:(fun () () -> ()) ~view:(asset_view ~render uuid) () in
  let ids = DM.all_nodes s.S.tree
    |> List.filter_map (fun n -> DM.string_prop n "accessibility-identifier") in
  List.iter (fun prefix ->
    let targets = List.filter (String.starts_with ~prefix) ids in
    check ("Each reference has its own target for " ^ prefix)
      (List.length targets = 3 && List.length (List.sort_uniq String.compare targets) = 3))
    ["asset-menu-btn-"; "asset-resize-"; "asset-row-"; "asset-col-"; "asset-img-"];
  Hashtbl.remove Asset_store.url_cache cache_key;
  Hashtbl.remove Asset_dom.ready_sigs uuid

let test_uncached_asset_does_not_mount_empty_url () =
  env.install ();
  let uuid = "uncached-image-regression" in
  let s = S.mount ~profile:Logseq_editor.web_profile ~initial:()
    ~reducer:(fun () () -> ()) ~view:(asset_view uuid) () in
  check "uncached asset waits for object-url resolution"
    (DM.first s.S.tree (sel "prop:accessibility-identifier=\"asset-img-uncached-image-regression\"") = None);
  Hashtbl.remove Asset_dom.ready_sigs uuid

let run () =
  Edit_view_test.run ~env;
  Edit_view_test.run_web ~env;
  test_loaded_asset ();
  test_repeated_image_controls ();
  test_uncached_asset_does_not_mount_empty_url ()
