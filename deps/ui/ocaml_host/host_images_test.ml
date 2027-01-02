module U = Unicode_samples

open Lui_protocol

let check name condition=if not condition then failwith name
let png () =
  let image=Image.create_rgb ~alpha:true ~max_val:255 4 3 in
  for y=0 to 2 do for x=0 to 3 do Image.write_rgba image x y 10 20 30 255 done done;
  let encoded=Buffer.create 256 in
  ImageLib.PNG.write (ImageUtil.chunk_writer_of_buffer encoded) image;
  Buffer.to_bytes encoded
let batch ops={generation=1;ops}
let add id url=[CreateNode (id,Image);SetProp (id,UrlValue,StringValue url)]

let () =
  if Host_platform.is_macos then begin
    let compatible_avif = Bytes.of_string "\000\000\000\024ftypmsf1\000\000\000\000msf1avis" in
    check "macOS recognizes AVIF sequences with a compatible avis brand"
      (Host_image.animated_avif compatible_avif)
  end

let () =
  match Host_images.source_of_url "http://192.168.1.20/image.png" with
  | Lui_resource_loaders.Fetch request ->
      check "remote images follow master private-network behavior" request.allow_private
  | _ -> failwith "remote image URLs should use the fetch loader"

let () =
  let execute, pump = Lui_resource.executor_queued () in
  let images = Host_images.create ~executor:execute ~on_change:ignore () in
  let store = Lui_store.create () in
  let initial = Theme_vars.current_dark () in
  Fun.protect ~finally:(fun () -> Host_images.dispose images; Theme_vars.set_dark initial) (fun () ->
    Theme_vars.set_dark false;
    let tex = "\\frac{x}{2}+\\sqrt{y}" in
    let url = Native_katex.resource_url ~tex ~display:true ~dark:false () in
    let run ops =
      let batch = batch ops in
      Lui_store.apply_batch store batch;
      Host_images.sync_batch images store batch in
    run (add 1 url @ add 2 url);
    Theme_vars.set_dark true;
    let run_worker () = Domain.join (Domain.spawn pump) in
    check "Two equal formulas share one job" (run_worker () = 1);
    Host.drain ();
    let image id = Option.get (Host_images.image_of images id) in
    let light = image 1 in
    check "Formula owners share the bitmap" (light == image 2);
    Host_images.refresh_math images store;
    check "Refreshing the captured theme queues one new raster" (run_worker () = 1);
    Host.drain ();
    let dark = image 1 in
    check "A theme switch during a pending load cannot recolor the original formula"
      (light.ipix <> dark.ipix && light.iw = dark.iw && light.ih = dark.ih);
    let red = Native_katex.resource_url ~ink:"#ff0000" ~tex ~display:true ~dark:true () in
    run (add 3 red);
    ignore (run_worker ());
    Host.drain ();
    let pixels = (image 3).ipix in
    let visible = ref false in
    for i = 0 to Bytes.length pixels / 4 - 1 do
      let channel n = Bytes.get_uint8 pixels (4 * i + n) in
      if channel 3 > 0 then visible := true;
      check "Direct math pixels are premultiplied RGBA"
        (channel 0 = channel 3 && channel 1 = 0 && channel 2 = 0)
    done;
    check "Explicit formula ink survives theme changes" !visible)

let () =
  let install mode =
    let snapshot = Ui_theme.snapshot mode in
    Theme_vars.install_snapshot
      (Theme_vars.J.to_string
         (`Assoc
           [ "mode", `String (if mode = Ui_theme.Dark then "dark" else "light")
           ; "vars", `Assoc (List.map (fun (k, v) -> k, `String v) snapshot.vars)
           ]));
    Theme_vars.set_dark (mode = Ui_theme.Dark)
  in
  let check_ink_pixels label expected (image : Lui_scene.image) =
    let pixels = image.ipix in
    let visible = ref false in
    for i = 0 to Bytes.length pixels / 4 - 1 do
      let r = Bytes.get_uint8 pixels (4 * i) in
      let g = Bytes.get_uint8 pixels (4 * i + 1) in
      let b = Bytes.get_uint8 pixels (4 * i + 2) in
      let a = Bytes.get_uint8 pixels (4 * i + 3) in
      check (label ^ ": pixel alpha stays within ink alpha") (a <= expected.Lui_scene.a);
      if a > 0 then begin
        visible := true;
        let premul c = (c * a + 127) / 255 in
        check (label ^ ": premultiplied RGB matches resolved theme ink")
          (abs (r - premul expected.Lui_scene.r) <= 1
           && abs (g - premul expected.Lui_scene.g) <= 1
           && abs (b - premul expected.Lui_scene.b) <= 1)
      end else
        check (label ^ ": transparent pixels stay zeroed") (r = 0 && g = 0 && b = 0)
    done;
    if expected.Lui_scene.a = 0 then
      check (label ^ ": transparent ink leaves every pixel clear") (not !visible)
    else
      check (label ^ ": rasterized formula has visible ink") !visible
  in
  let check_scaled_coverage label ~alpha ~(opaque : Lui_scene.image) ~(translucent : Lui_scene.image) =
    check (label ^ ": same bitmap dimensions")
      (opaque.iw = translucent.iw && opaque.ih = translucent.ih);
    let scaled_any = ref false in
    for i = 0 to Bytes.length opaque.ipix / 4 - 1 do
      let oa = Bytes.get_uint8 opaque.ipix (4 * i + 3) in
      let ta = Bytes.get_uint8 translucent.ipix (4 * i + 3) in
      let expected_a = (oa * alpha + 127) / 255 in
      check (label ^ ": pixel alpha scales opaque coverage") (ta = expected_a);
      if oa > 0 then begin
        check (label ^ ": translucent alpha never exceeds opaque") (ta <= oa);
        if oa >= 2 then begin
          check (label ^ ": translucent alpha is strictly below opaque") (ta < oa);
          scaled_any := true
        end
      end
    done;
    check (label ^ ": compared non-empty coverage") !scaled_any
  in
  let execute, pump = Lui_resource.executor_queued () in
  let images = Host_images.create ~executor:execute ~on_change:ignore () in
  let store = Lui_store.create () in
  let initial = Theme_vars.current_dark () in
  let run ops =
    let batch = batch ops in
    Lui_store.apply_batch store batch;
    Host_images.sync_batch images store batch
  in
  let run_worker () = Domain.join (Domain.spawn pump) in
  Fun.protect
    ~finally:(fun () ->
      Host_images.dispose images;
      install (if initial then Ui_theme.Dark else Ui_theme.Light))
    (fun () ->
      install Ui_theme.Dark;
      let inks = [ "accent"; "popover-foreground"; "info"; "#112233"; "#112233aa"; "transparent" ] in
      List.iteri
        (fun index ink ->
          let id = index + 1 in
          let url = Native_katex.resource_url ~ink ~tex:"x^2" ~display:false ~dark:true () in
          check ("math resource_of_url accepts " ^ ink)
            (match Native_katex.resource_of_url url with
             | Some r -> r.ink = Some ink
             | None -> false);
          run (add id url);
          check ("math job queued for " ^ ink) (run_worker () = 1);
          Host.drain ();
          let image = Option.get (Host_images.image_of images id) in
          let expected = Option.get (Theme_vars.color_of ink) in
          check_ink_pixels ("dark math " ^ ink) expected image)
        inks;
      (* Compare opaque, translucent (#11223380), and transparent on a formula
         exercising glyphs, a fraction rule, and an SVG radical. *)
      let rich_tex = "\\frac{x}{2}+\\sqrt{y}" in
      let mount_formula id ink =
        let url = Native_katex.resource_url ~ink ~tex:rich_tex ~display:true ~dark:true () in
        run (add id url);
        check ("math job queued for rich " ^ ink) (run_worker () = 1);
        Host.drain ();
        Option.get (Host_images.image_of images id)
      in
      let rich_opaque = mount_formula 20 "#112233" in
      let rich_half = mount_formula 21 "#11223380" in
      let rich_clear = mount_formula 22 "transparent" in
      check_ink_pixels "rich opaque math" (Lui_scene.color 0x11 0x22 0x33 255) rich_opaque;
      check_ink_pixels "rich translucent math" (Lui_scene.color 0x11 0x22 0x33 0x80) rich_half;
      check_ink_pixels "rich transparent math" (Lui_scene.color 0 0 0 0) rich_clear;
      check "transparent math keeps formula dimensions"
        (rich_clear.iw = rich_opaque.iw && rich_clear.ih = rich_opaque.ih);
      check_scaled_coverage "translucent #11223380 math"
        ~alpha:0x80 ~opaque:rich_opaque ~translucent:rich_half;
      run [ DropNode 20; DropNode 21; DropNode 22 ];
      let dark_accent = Option.get (Host_images.image_of images 1) in
      install Ui_theme.Light;
      Host_images.refresh_math images store;
      check "theme switch queues refreshed rasters for mounted formulas" (run_worker () = List.length inks);
      Host.drain ();
      let light_accent = Option.get (Host_images.image_of images 1) in
      check "semantic math ink recolors on light/dark theme switch"
        (dark_accent.ipix <> light_accent.ipix);
      check_ink_pixels "light math accent"
        (Option.get (Theme_vars.color_of "accent")) light_accent;
      Theme_vars.set_var "--lui-info" "#12ab34";
      Host_images.refresh_math images store;
      check "semantic math cache key tracks resolved token color within the same mode"
        (run_worker () = 1);
      Host.drain ();
      let opaque_info = Option.get (Host_images.image_of images 3) in
      check_ink_pixels "re-themed light math info"
        (Lui_scene.color 0x12 0xab 0x34 255) opaque_info;
      Theme_vars.set_var "--lui-info" "#12ab3480";
      Host_images.refresh_math images store;
      check "semantic math cache key tracks opacity-only changes"
        (run_worker () = 1);
      Host.drain ();
      let translucent_info = Option.get (Host_images.image_of images 3) in
      check_ink_pixels "re-themed translucent light math info"
        (Lui_scene.color 0x12 0xab 0x34 0x80) translucent_info;
      check_scaled_coverage "opacity-only info theme switch"
        ~alpha:0x80 ~opaque:opaque_info ~translucent:translucent_info;
      let invalid_url =
        Native_katex.resource_url ~ink:"muted-fg" ~tex:"x^2" ~display:false ~dark:true ()
      in
      check "math resource_of_url rejects unknown color token"
        (Native_katex.resource_of_url invalid_url = None);
      run (add 99 invalid_url);
      ignore (run_worker ());
      Host.drain ();
      check "invalid math ink URL fails without publishing a bitmap"
        (Host_images.image_of images 99 = None));
  print_endline "native math semantic color resolution: OK"

let () =
  let execute,pump=Lui_resource.executor_queued () in
  let loads=ref 0 and changed=ref [] in
  let images=Host_images.create ~executor:execute
    ~source:(fun _store _id url -> incr loads;Lui_resource_loaders.Bytes (if url="bad" then Bytes.of_string "invalid" else png ()))
    ~on_change:(fun id -> changed:=id::!changed) () in
  let store=Lui_store.create () in
  let apply ops=let batch=batch ops in Lui_store.apply_batch store batch;Host_images.sync_batch images store batch in
  apply (add 1 "cover" @ add 2 "cover");
  check "one shared decoded entry" (Host_images.resource_count images=1 && Host_images.owner_count images=2);
  check "no image before executor" (Host_images.image_of images 1=None);
  check "shared owners start one decode task" (pump ()=1);
  check "decode alone cannot publish" (Host_images.image_of images 1=None && !changed=[]);
  Host.drain ();
  let image=Option.get (Host_images.image_of images 1) in
  check "decoded PNG dimensions" (image.Lui_scene.iw=4 && image.ih=3);
  check "two nodes share one bitmap" (Host_images.image_of images 2=Some image);
  check "foreground notifies both owners" (List.sort Int.compare !changed=[1;2]);
  apply [DropNode 1];
  check "remaining owner keeps resource" (Host_images.resource_count images=1 && Host_images.owner_count images=1);
  apply [DropNode 2];
  check "last owner retires resource" (Host_images.resource_count images=0 && Host_images.owner_count images=0);
  changed:=[];
  apply (add 3 "first");apply [SetProp (3,UrlValue,StringValue "second")];
  ignore (pump ());Host.drain ();
  check "replaced source cannot notify stale owner" (!changed=[3] && Host_images.resource_count images=1);
  apply [SetProp (3,UrlValue,StringValue "pending")];
  apply [DropNode 3];
  ignore (pump ());Host.drain ();
  check "dropped pending resource cannot publish" (Host_images.resource_count images=0 && Host_images.image_of images 3=None);
  apply (add 4 "bad");ignore (pump ());Host.drain ();
  check "decode failure stays empty" (Host_images.image_of images 4=None);
  let attempts= !loads in
  for _=1 to 20 do ignore (Host_images.image_of images 4) done;
  check "painting never retries failed loads" (!loads=attempts);
  apply [DropNode 4];
  apply (add 5 "same");
  apply ([DropNode 5] @ add 5 "same");
  ignore (pump ());Host.drain ();
  check "reused node id owns a fresh generation" (Option.is_some (Host_images.image_of images 5));
  apply ([CreateNode (10,Box)] @ add 11 "nested" @ [InsertChild (10,11,0)]);
  apply [CreateNode (10,Box)];
  check "recreating a parent releases image descendants" (Host_images.owner_count images=1);
  apply (add 11 "nested" @ [InsertChild (10,11,0)]);
  apply [DropNode 10];
  check "dropping a parent releases image descendants" (Host_images.owner_count images=1);
  apply [CreateNode (5,Box)];
  check "replacing an image with a container releases its owner" (Host_images.owner_count images=0);
  apply (add 5 "restored");
  apply [SetProp (5,ImageIdValue,IntValue 99)];
  check "registered image source releases URL ownership" (Host_images.owner_count images=0);
  apply [RemoveProp (5,ImageIdValue)];
  check "removing registered source restores URL ownership" (Host_images.owner_count images=1);
  apply (add 6 "late");Host_images.dispose images;
  ignore (pump ());Host.drain ();
  check "dispose releases all owners" (Host_images.owner_count images=0 && Host_images.resource_count images=0);
  Printf.printf "native image ownership, decoding and foreground publication: OK\n%!"

let () =
  let execute,pump=Lui_resource.executor_queued () in
  let loads=ref 0 and visible=ref false in
  let images=Host_images.create ~executor:execute ~visible:(fun _ -> !visible)
    ~source:(fun _store _id _url -> incr loads;Lui_resource_loaders.Bytes (png ()))
    ~on_change:(fun _ -> ()) () in
  let store=Lui_store.create () in
  let apply ops=let patch=batch ops in
    Lui_store.apply_batch store patch;Host_images.sync_batch images store patch in
  apply (add 1 "lazy" @ [SetProp (1,LoadingValue,StringValue "lazy")]);
  check "lazy images do not load before approaching the viewport" (!loads=0 && pump ()=0);
  Host_images.sync_visible images store;
  check "an off-viewport lazy image stays pending" (!loads=0 && pump ()=0);
  visible:=true;
  Host_images.sync_visible images store;
  check "an approaching lazy image starts loading" (!loads=1 && pump ()=1);
  Host.drain ();
  check "an approaching lazy image publishes its bitmap" (Option.is_some (Host_images.image_of images 1));
  apply (add 2 "eager");
  check "eager images still load immediately" (!loads=2);
  Host.drain ();
  Host_images.dispose images;
  Printf.printf "native lazy image viewport loading: OK\n%!"

let () =
  let executor,pump=Lui_resource.executor_queued () in
  let images=Host_images.create ~executor ~source:(fun _store _id _url -> Lui_resource_loaders.Bytes (png ()))
    ~on_change:(fun _ -> ()) () in
  let store=Lui_store.create () in
  let apply ops=let batch=batch ops in Lui_store.apply_batch store batch;Host_images.sync_batch images store batch in
  apply (add 1 "cover" @ add 2 "cover");ignore (pump ());Host.drain ();
  let image=Option.get (Host_images.image_of images 1) in
  apply ([DropNode 1;DropNode 2] @ add 3 "cover");
  check "atomic owner transfer does not restart decoding" (pump ()=0);
  check "atomic owner transfer preserves the decoded bitmap" (Host_images.image_of images 3=Some image);
  apply [DropNode 3];
  check "transfer still releases the last owner" (Host_images.resource_count images=0);
  Host_images.dispose images;
  Printf.printf "native atomic image ownership transfer: OK\n%!"


let () =
  let escaped = "café 中文 # %20" in
  List.iter
    (fun (windows, path, expected) ->
      let actual = Platform_native.external_file_url ~windows path in
      check (Printf.sprintf "external clipboard file URL %S" path) (actual = expected))
    [ true, "\\\\server\\share name\\" ^ escaped ^ "\\assets",
      "file://server/share%20name/caf%C3%A9%20%E4%B8%AD%E6%96%87%20%23%20%2520/assets"
    ; true, {|\\?\UNC\server\share\assets|}, "file://server/share/assets"
    ; true, {|\\?\C:\Graphs\assets|}, "file:///C:/Graphs/assets"
    ; true, "C:\\Graphs\\" ^ escaped ^ "\\assets",
      "file:///C:/Graphs/caf%C3%A9%20%E4%B8%AD%E6%96%87%20%23%20%2520/assets"
    ; false, "/tmp/" ^ escaped ^ "/assets",
      "file:///tmp/caf%C3%A9%20%E4%B8%AD%E6%96%87%20%23%20%2520/assets"
    ; false, ("/tmp/" ^ U.e_nfd ^ U.yosh ^ U.woman_technologist_medium), "file:///tmp/e%CC%81%F0%A0%AE%B7%F0%9F%91%A9%F0%9F%8F%BD%E2%80%8D%F0%9F%92%BB"
    ; true, ({|C:\Graphs\|} ^ U.jamo ^ U.un_flag), "file:///C:/Graphs/%E1%84%80%E1%85%A1%F0%9F%87%BA%F0%9F%87%B3"
    ; false, "//server/share/assets", "file:////server/share/assets" ];
  let asset_dir = "//server/share (1)/" ^ escaped ^ "/assets" in
  let file = "10000000-0000-4000-8000-000000000015.png" in
  let root = Platform_native.external_file_url ~windows:true asset_dir in
  let resolve url = Host_images.shared_asset_path ~asset_dir (Uri.of_string url) in
  let markdown = "file://server/share%20%281%29/caf%C3%A9%20%E4%B8%AD%E6%96%87%20%23%20%2520/assets/" in
  check "Copied share images resolve under the active graph"
    (resolve (markdown ^ file) = Some (Filename.concat asset_dir file));
  List.iter (fun url -> check "Only the active graph's own assets resolve" (resolve url = None))
    [ root ^ "/..%5C" ^ file; root ^ "/%2F" ^ file; root ^ "/other/" ^ file;
      Uri.to_string (Uri.with_host (Uri.of_string (markdown ^ file)) (Some "other"));
      root ^ "/unrelated.png" ];
  print_endline "native external clipboard file URLs: OK"


let () =
  let path = Filename.temp_file "native image café 中文 # %20 " ".png" in
  Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
    Out_channel.with_open_bin path (fun output -> output_bytes output (png ()));
    let canonical = Platform_native.resource_url path in
    let canonical_uri = Uri.of_string canonical in
    let encoded = Uri.path canonical_uri in
    let url = Uri.to_string (Uri.make ~scheme:"file" ~path:encoded ()) in
    let executor,pump = Lui_resource.executor_queued () and changes = ref [] in
    let images = Host_images.create ~executor ~on_change:(fun id -> changes := id :: !changes) () in
    Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
      let store = Lui_store.create () in
      let apply ops = let patch=batch ops in
        Lui_store.apply_batch store patch;Host_images.sync_batch images store patch in
      let decoded = Platform_native.file_uri_path canonical_uri in
      check (Printf.sprintf "Resource URL must preserve the path: %S -> %S, expected %S" canonical decoded path)
        (decoded = path);
      let local = Uri.to_string (Uri.make ~scheme:"file" ~host:"localhost" ~path:encoded ()) in
      apply (add 1 url @ add 2 canonical @ add 3 local);
      check "Local file URI forms share one decoded resource" (Host_images.resource_count images=1);
      check "File URL owners share one decode task" (pump ()=1);
      check "File URL decoding publishes on the application thread" (!changes=[]);
      Host.drain ();
      let image = Host_images.image_of images 1 in
      check "Encoded Unicode file URLs must decode through the production image source"
        (match image with Some image -> image.Lui_scene.iw=4 && image.ih=3 | None -> false);
      check "File URL owners retain the same decoded bitmap"
        (Host_images.image_of images 2=image && Host_images.image_of images 3=image);
      check "File URL readiness notifies every mounted owner" (List.sort Int.compare !changes=[1;2;3]);
      apply [DropNode 1;DropNode 2;DropNode 3];
      check "File URL pixels release with their final owner"
        (Host_images.resource_count images=0 && Host_images.owner_count images=0);
      let missing = Uri.to_string (Uri.make ~scheme:"file" ~path:(encoded ^ ".missing") ()) in
      apply (add 4 missing);ignore (pump ());Host.drain ();
      check "A missing file URL fails without publishing a bitmap" (Host_images.image_of images 4=None)));
  print_endline "native file URL decoding, Unicode paths and ownership: OK"


let () =
  let path = Filename.temp_file "scroll-return" ".png" in
  let executor, pump = Lui_resource.executor_queued () and visible = ref true in
  let images = Host_images.create ~executor ~pixel_scale:(fun () -> 1.)
      ~visible:(fun _ -> !visible) ~on_change:ignore () in
  Fun.protect ~finally:(fun () -> Host_images.dispose images; Sys.remove path) (fun () ->
    Out_channel.with_open_bin path (fun output -> output_bytes output (png ()));
    let store = Lui_store.create () in
    let apply ops = let patch = batch ops in
      Lui_store.apply_batch store patch; Host_images.sync_batch images store patch in
    let mount id = apply (add id (Platform_native.resource_url path) @
      [ SetProp (id, LoadingValue, StringValue "lazy"); SetProp (id, WidthValue, IntValue 4);
        SetProp (id, HeightValue, IntValue 3) ]) in
    mount 1; ignore (pump ()); Host.drain ();
    let image = Option.get (Host_images.image_of images 1) in
    apply [DropNode 1];
    visible := false;
    mount 2;
    check "scroll return paints the last bitmap before lazy loading resumes"
      (Host_images.image_of images 2 = Some image);
    visible := true;
    Host_images.sync_visible images store;
    check "the returning bitmap stays visible during decode"
      (Host_images.image_of images 2 = Some image && Host_images.natural_size images 2 = None);
    ignore (pump ()); Host.drain ();
    check "the new owner publishes the original size" (Host_images.natural_size images 2 = Some (4, 3));
    apply [DropNode 2];
    check "previews do not keep image owners or resources alive"
      (Host_images.owner_count images = 0 && Host_images.resource_count images = 0);
    visible := false;
    Out_channel.with_open_bin path (fun output -> output_string output "changed");
    mount 3;
    check "a replaced local file cannot show old pixels" (Host_images.image_of images 3 = None));
  Printf.printf "native image scroll return: OK\n%!"

let bytes_of_hex value =
  Bytes.init (String.length value / 2) (fun index ->
    Char.chr (int_of_string ("0x" ^ String.sub value (index * 2) 2)))

let interlaced_png () =
  bytes_of_hex (String.concat ""
    [ "89504e470d0a1a0a0000000d4948445200000003000000020806000001ea73568c000000174944415408d763483192ac"
    ; "6780138c294692f50c50000054a904baeaa3e04c0000000049454e44ae426082" ])

let () =
  if Host_platform.is_macos || Host_platform.platform_code = 4 then
    match Host_image.decode (interlaced_png ()) with
    | Error error -> failwith ("interlaced PNG decode: " ^ error)
    | Ok image ->
        check "interlaced PNG decodes premultiplied pixels"
          (image.Lui_scene.iw = 3 && image.ih = 2
           && Bytes.to_string image.ipix = String.concat "" (List.init 6 (fun _ -> "\x32\x19\x0c\x7f")))

let () =
  if Host_platform.platform_code = 4 then begin
    (* The single RGB pixel matches the transparent color in tRNS. *)
    let png = bytes_of_hex (String.concat ""
      [ "89504e470d0a1a0a0000000d4948445200000001000000010802000000907753de"
      ; "0000000674524e53000100020003c94babf5"
      ; "0000000c49444154789c636064620600000e0007d76fe4780000000049454e44ae426082" ]) in
    let decoded = Result.get_ok (Host_image.decode png) in
    check "PNG transparency survives decoding" (decoded.ipix = Bytes.make 4 '\000');
    check "PNG rejects data after IEND"
      (Result.is_error (Host_image.decode (Bytes.cat png (Bytes.of_string "x"))));
    (* Flip the last bit of the tRNS checksum. *)
    Bytes.set_uint8 png 50 (Bytes.get_uint8 png 50 lxor 1);
    check "PNG rejects corrupt transparency" (Result.is_error (Host_image.decode png))
  end

let () =
  if Host_platform.is_macos || Host_platform.platform_code = 4 then begin
    (* Two plays of a transparent 6x6 GIF. The blue patch is cleared before
       the green patch appears. The blue frame declares a 10 ms delay. *)
    let encoded = bytes_of_hex (String.concat ""
      [ "47494638396106000600810000000000ff00000000ff00ff0021ff0b4e45545343415045322e30030101000021f90405960000002c0000"
      ; "00000600060000021c0c4110044110044110044110044110044110044110044110044110050021f90409010000002c0200020002000200"
      ; "000204144551050021f90405960000002c04000400020002000002041cc77105003b" ]) in
    (* Keep only the first image and end with a comment containing a comma,
       the same byte as an image separator. *)
    let static_gif = Bytes.cat (Bytes.sub encoded 0 93)
      (Bytes.of_string "\x21\xfe\x01\x2c\x00\x3b") in
    check "A single GIF frame bypasses the shared animation budget"
      (not (Host_image.animated_gif static_gif));
    let oversized = Bytes.copy encoded in
    Bytes.set_uint16_le oversized 6 2049;
    Bytes.set_uint16_le oversized 8 2049;
    let executor, pump = Lui_resource.executor_queued () in
    let source _store _id = function
      | "oversized.gif" -> Lui_resource_loaders.Bytes oversized
      | _ -> Lui_resource_loaders.Bytes encoded in
    let images = Host_images.create ~executor
      ~source ~on_change:ignore () in
    Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
      let store = Lui_store.create () in
      let patch = batch (add 1 "transparent.gif" @ add 2 "oversized.gif") in
      Lui_store.apply_batch store patch;
      Host_images.sync_batch images store patch;
      let run_jobs () = ignore (pump ()); Host.drain () in
      let tick now =
        ignore (Host_images.tick images ~now ~visible:(fun _ -> true) ~on_frame:ignore);
        run_jobs () in
      run_jobs ();
      let image = Option.get (Host_images.image_of images 1) in
      let oversized_preview = Host_images.image_of images 2 in
      check "GIF above the animation limit keeps a still preview" (Option.is_some oversized_preview);
      let pixel x y = Bytes.sub_string image.ipix ((y * image.iw + x) * 4) 4 in
      let clear = "\x00\x00\x00\x00" in
      tick 0.;
      tick 1.49;
      check "GIF holds the transparent first frame for the declared delay"
        (image.iw = 6 && image.ih = 6 && pixel 0 0 = "\xff\x00\x00\xff" && pixel 2 2 = clear);
      tick 1.5;
      check "GIF composites a partial frame at its canvas offset"
        (pixel 0 0 = "\xff\x00\x00\xff" && pixel 2 2 = "\x00\x00\xff\xff");
      tick 1.55;
      check "GIF holds a frame encoded at 10 ms for 100 ms"
        (pixel 2 2 = "\x00\x00\xff\xff");
      tick 1.6;
      check "GIF disposal clears the previous patch to transparency"
        (pixel 2 2 = clear && pixel 4 4 = "\x00\xff\x00\xff");
      List.iter tick [3.1; 4.61; 4.72; 12.];
      check "GIF holds the final canvas after its two plays"
        (image.iversion = 6 && pixel 4 4 = "\x00\xff\x00\xff");
      check "The oversized GIF preview does not animate" ((Option.get oversized_preview).iversion = 1));
    print_endline "native GIF playback timing, disposal and loop count: OK"
  end

let animation_fixture () =
  (* A red canvas, a partial blue patch disposed to transparency, then
     a disjoint green patch. Frame delays are 150, 250 and 350 ms. *)
  bytes_of_hex (String.concat ""
    [ "52494646b400000057454250565038580a000000020000000f00000f0000414e494d06000000000000000200414e4d46280000000000000000000f00000f0000"
    ; "960000025650384c0f0000002f0fc003000710fd8ffe0722a2ff0100414e4d4628000000040000020000030000030000fa0000015650384c0f0000002f03c000"
    ; "000710d1fffe0722a2ff0100414e4d46280000000000000000000300000300005e0100025650384c0f0000002f03c0000007d0ff88fe0722a2ff0100" ])

let () =
  let encoded = animation_fixture () in
  let executor, pump = Lui_resource.executor_queued () in
  let ready = ref [] and painted = ref [] and visible = ref [1; 2] in
  let images = Host_images.create ~executor
    ~source:(fun _store _id _url -> Lui_resource_loaders.Bytes encoded)
    ~on_change:(fun id -> ready := id :: !ready) () in
  Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
    let store = Lui_store.create () in
    let apply ops =
      let patch = batch ops in
      Lui_store.apply_batch store patch;
      Host_images.sync_batch images store patch in
    let tick now = Host_images.tick images ~now ~visible:(fun id -> List.mem id !visible)
      ~on_frame:(fun id -> painted := id :: !painted) in
    let run_jobs () = ignore (pump ()); Host.drain () in
    apply (add 1 "animation" @ add 2 "animation");
    run_jobs ();
    let image = Option.get (Host_images.image_of images 1) in
    let pixel () = Bytes.sub_string image.ipix ((4 * image.iw + 8) * 4) 4 in
    let red = "\xff\x00\x00\xff" and blue = "\x00\x00\xff\xff" in
    check "one red canvas shared by both owners"
      (image.iw = 16 && image.ih = 16 && pixel () = red
       && Option.get (Host_images.image_of images 2) == image);
    ignore (tick 0.); run_jobs ();
    ignore (tick 0.149);
    check "first frame holds for 150 ms" (pixel () = red);
    ignore (tick 0.150); run_jobs ();
    check "one frame change repaints both owners"
      (pixel () = blue && image.iversion = 2 && List.sort compare !painted = [1; 2]);
    visible := [];
    check "hidden owners unschedule playback" (tick 0.200 = infinity);
    check "hidden bitmap remains on the blue patch" (tick 9. = infinity && pixel () = blue);
    visible := [2];
    ignore (tick 10.);
    ignore (tick 10.199);
    check "resume uses the remaining blue time" (pixel () = blue);
    painted := [];
    ignore (tick 10.201); run_jobs ();
    check "disposal clears to transparency and repaints only the visible owner"
      (pixel () = "\x00\x00\x00\x00" && !painted = [2]);
    List.iter (fun now -> ignore (tick now); run_jobs ()) [10.56; 10.72; 10.98];
    check "two plays hold the final canvas"
      (tick 60. = infinity && image.iversion = 6 && pixel () = "\x00\x00\x00\x00");
    check "animation dimensions are published once per owner"
      (List.sort compare !ready = [1; 2] && image.iw = 16 && image.ih = 16);
    apply [DropNode 1; DropNode 2];
    apply (add 3 "animation");
    run_jobs ();
    visible := [3];
    ignore (tick 61.);
    let retired = Option.get (Host_images.image_of images 3) in
    apply [DropNode 3];
    run_jobs ();
    check "queued work on a retired animation cannot publish"
      (tick 62. = infinity && Host_images.resource_count images = 0
       && retired.iversion = 1));
  print_endline "native shared animation pause, disposal and retirement: OK"

let () =
  let old_temp_dir = Filename.get_temp_dir_name () in
  let temp_dir = Filename.temp_dir "logseq-webp-export-test-" "" in
  Fun.protect ~finally:(fun () ->
    Filename.set_temp_dir_name old_temp_dir;
    Array.iter (fun name -> Sys.remove (Filename.concat temp_dir name))
      (Sys.readdir temp_dir);
    Sys.rmdir temp_dir) (fun () ->
    Filename.set_temp_dir_name temp_dir;
    let encoded = animation_fixture () in
    let executor, pump = Lui_resource.executor_queued () in
    let images = Host_images.create ~executor ~defer_webp:true
      ~source:(fun _store _id _url -> Lui_resource_loaders.Bytes encoded)
      ~on_change:(fun _ -> ()) () in
    Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
      let store = Lui_store.create () in
      let patch = batch (add 1 "animation" @ add 2 "animation") in
      Lui_store.apply_batch store patch;
      Host_images.sync_batch images store patch;
      ignore (pump ());
      Host.drain ();
      let resolve = Option.get (Host_images.export_image_resolver images) in
      List.iter (fun id ->
        let placeholder = Option.get (Host_images.image_of images id) in
        let image = Option.get (resolve placeholder) in
        check "each occurrence of a deferred WebP resolves to its first frame"
          (image.iw = 16 && image.ih = 16
           && Bytes.sub_string image.ipix ((4 * image.iw + 8) * 4) 4
              = "\xff\x00\x00\xff"))
        [1; 2]);
    check "disposing the image cache removes its staged previews"
      (Sys.readdir temp_dir = [||]));
  print_endline "native repeated deferred WebP preview and cleanup: OK"

let () =
  (* A 4 by 2, two-frame WebP with EXIF orientation 6. *)
  let encoded = bytes_of_hex (String.concat ""
    [ "52494646ae00000057454250565038580a0000000a000000030000010000"
    ; "414e494d06000000ffffffff0200414e4d462e0000000000000000000300"
    ; "00010000960000025650384c160000002f034000000f10f3bffff31f0e14"
    ; "0208808226a2fff1414e4d462a000000000000000000030000010000fa00"
    ; "00025650384c120000002f034000000f30fff31ff31f15ca10d1ff004558"
    ; "49461a00000049492a000800000001001201030001000000060000000000"
    ; "0000" ]) in
  let get = function Ok result -> result | Error message -> failwith message in
  let animation, info = get (Host_image.open_animation encoded) in
  Fun.protect ~finally:(fun () -> Host_image.close_animation animation) (fun () ->
    check "animated WebP reports EXIF-adjusted dimensions" (info.width = 2 && info.height = 4);
    List.iter (fun (top, bottom) ->
      let frame = get (Host_image.next_frame animation ~restart:false) in
      check "animated WebP applies EXIF orientation to each frame"
        (Bytes.sub_string frame.pixels 0 4 = top &&
         Bytes.sub_string frame.pixels 28 4 = bottom))
      ["\xff\x00\x00\xff", "\x00\x00\xff\xff";
       "\x00\xff\x00\xff", "\xff\xff\x00\xff"]);
  print_endline "native animated WebP EXIF orientation: OK"

let jpeg_baseline () = bytes_of_hex (String.concat ""
  [ "ffd8ffe000104a46494600010100000100010000ffdb0043000101010101010101010101010101010101010101010101";
    "0101010101010101010101010101010101010101010101010101010101010101010101010101010101ffdb0043010101";
    "010101010101010101010101010101010101010101010101010101010101010101010101010101010101010101010101";
    "0101010101010101010101010101ffc00011080008001003011100021101031101ffc4001f0000010501010101010100";
    "000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d010203000411051221";
    "31410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a";
    "434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a9293949596979899";
    "9aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1";
    "f2f3f4f5f6f7f8f9faffc4001f0100030101010101010101010000000000000102030405060708090a0bffc400b51100";
    "020102040403040705040400010277000102031104052131061241510761711322328108144291a1b1c109233352f015";
    "6272d10a162434e125f11718191a262728292a35363738393a434445464748494a535455565758595a63646566676869";
    "6a737475767778797a82838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4";
    "c5c6c7c8c9cad2d3d4d5d6d7d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8f9faffda000c03010002110311003f00fc";
    "47ff0085cdff0052dffe563ffbd75fe827fc50affeb293ff00388fff0095d3fd64ff008aea7fd62dff00e76eff00f244";
    "7f619ff0c45ff553bff2cbff00f0b2bfe25ffe2657fea8bffcd8ff00fc027fccbffc520bfeb21bff003937ff0094c3ff";
    "d9" ])
let jpeg_progressive () = bytes_of_hex (String.concat ""
  [ "ffd8ffe000104a46494600010100000100010000ffdb0043000101010101010101010101010101010101010101010101";
    "0101010101010101010101010101010101010101010101010101010101010101010101010101010101ffdb0043010101";
    "010101010101010101010101010101010101010101010101010101010101010101010101010101010101010101010101";
    "0101010101010101010101010101ffc20011080008001003011100021101031101ffc400150001010000000000000000";
    "0000000000000809ffc4001501010100000000000000000000000000000809ffda000c0301000210031000000111a096";
    "561a25ccbfffc400161001010100000000000000000000000000001516ffda0008010100010502b2c43fffc400181100";
    "020300000000000000000000000000001867a6e6ffda0008010301013f017aa2dbbe4450643a9e98ffc4001c11000103";
    "050000000000000000000000000017186567a5a6e4e6ffda0008010201013f0162b54b08eb852a16e3a07fffc4001a10";
    "00010501000000000000000000000000003435a3a4e3e4ffda0008010100063f024d36439d2eb3ffc400141001000000";
    "00000000000000000000000010ffda0008010100013f21213fffda000c0301000200030000001003ffc4001411010000";
    "0000000000000000000000000010ffda0008010301013f1006bfffc40014110100000000000000000000000000000010";
    "ffda0008010201013f1006bfffc40014100100000000000000000000000000000010ffda0008010100013f10023fffd9" ])
let jpeg_gray () = bytes_of_hex (String.concat ""
  [ "ffd8ffe000104a46494600010100000100010000ffdb0043000101010101010101010101010101010101010101010101";
    "0101010101010101010101010101010101010101010101010101010101010101010101010101010101ffc0000b080003";
    "000701011100ffc4001f0000010501010101010100000000000000000102030405060708090a0bffc400b51000020103";
    "03020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f024336272";
    "82090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475";
    "767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9";
    "cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffda0008010100003f00f89ebfffd9" ])

let oriented_jpeg encoded orientation =
  let header=bytes_of_hex "ffe1002245786966000049492a0008000000010012010300010000000100000000000000" in
  Bytes.set_uint8 header 28 orientation;
  Bytes.concat Bytes.empty [Bytes.sub encoded 0 2;header;Bytes.sub encoded 2 (Bytes.length encoded-2)]

let oriented_webp () =
  bytes_of_hex "524946465200000057454250565038580a000000080000000100000000005650384c110000002f010000000fb0fff31ff31f1532a2ff0100455849461a00000049492a0008000000010012010300010000000600000000000000"

let () =
  let executor, pump = Lui_resource.executor_queued () in
  let visible = ref false in
  let encoded = oriented_jpeg (jpeg_baseline ()) 6 in
  let source = ref encoded and changes = ref [] in
  let images = Host_images.create ~executor ~pixel_scale:(fun () -> 2.)
    ~visible:(fun _ -> !visible)
    ~source:(fun _ _ _ -> Lui_resource_loaders.Bytes !source)
    ~on_change:(fun id -> changes := id :: !changes) () in
  let store = Lui_store.create () in
  let apply ops =
    let patch = batch ops in
    Lui_store.apply_batch store patch;
    Host_images.sync_batch images store patch in
  let thumbnail id =
    add id "photo" @ [SetProp (id, LoadingValue, StringValue "lazy");
      SetProp (id, WidthValue, IntValue 2); SetProp (id, HeightValue, IntValue 4)] in
  Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
    apply (thumbnail 1 @ thumbnail 2);
    apply [DropNode 1];
    check "Passing a thumbnail during a fling skips its decode" (pump () = 0);
    visible := true;
    Host_images.sync_visible images store;
    apply (add 3 "photo");
    check "A thumbnail and lightbox load separate bitmaps" (pump () = 2);
    Host.drain ();
    let preview = Option.get (Host_images.image_of images 2) in
    let full = Option.get (Host_images.image_of images 3) in
    check "Thumbnail uses device pixels and keeps the oriented natural size"
      (preview.iw = 4 && preview.ih = 8 && Host_images.natural_size images 2 = Some (8,16));
    check "A lightbox keeps all source pixels" (full.iw = 8 && full.ih = 16);
    let copy id = Option.get (Host_images.clipboard_png images id) () in
    check "Copying a thumbnail yields the same PNG as copying the full image"
      (copy 2 = copy 3);
    let resizing = SetProp (2, DataAttrs,
      StringValue (data_attrs_encode ["data-asset-resizing", "true"])) in
    let size w = [SetProp (2, WidthValue, IntValue w); SetProp (2, HeightValue, IntValue (2 * w))] in
    let preview_visible () = match Host_images.image_of images 2 with
      | Some image -> image == preview
      | None -> false in
    apply [resizing];
    List.iter (fun w ->
      apply (size w);
      check "A live resize keeps drawing the same bitmap without decoding" (preview_visible () && pump () = 0))
      [3; 5; 4];
    apply (RemoveProp (2, DataAttrs) :: size 2);
    check "Cancelling reuses the starting bitmap" (preview_visible () && pump () = 0);
    apply (resizing :: size 4);
    apply [RemoveProp (2, DataAttrs)];
    check "Release keeps the preview visible until the final bitmap arrives" (preview_visible ());
    check "The temporary preview does not report its pixel dimensions as the original size"
      (Host_images.natural_size images 2 = None);
    check "Resize requests the new resolution" (pump () = 1);
    Host.drain ();
    check "A resized asset is not stuck on the old thumbnail"
      ((Option.get (Host_images.image_of images 2)).ih = 16
       && Host_images.natural_size images 2 = Some (8,16));
    changes := [];
    source := Bytes.empty;
    apply (size 3);
    check "The old bitmap is visible while the source reloads"
      (Option.is_some (Host_images.image_of images 2) && pump () = 1);
    Host.drain ();
    check "A failed reload repaints the removed preview"
      (!changes = [2] && Host_images.image_of images 2 = None);
    source := encoded;
    apply (size 4);
    ignore (pump ());
    Host.drain ();
    apply (resizing :: size 3);
    apply [SetProp (2, UrlValue, StringValue "different")];
    check "A different image never shows the old preview" (Host_images.image_of images 2 = None);
    apply [DropNode 2];
    check "Dropping the resized thumbnail releases it" (Host_images.owner_count images = 1))

let test_publish_image_variants () =
  let w, h = 1001, 2001 in
  let pixels = Bytes.make (w * h * 4) '\128' in
  let source = Bytes.of_string (Host_png.encode_compressed ~w ~h pixels) in
  let decode_variant label encoded =
    match Host_image.decode encoded with
    | Ok image -> image
    | Error error -> failwith (label ^ ": " ^ error)
  in
  let check_dimensions label image w h =
    check label (image.Lui_scene.iw = w && image.ih = h)
  in
  List.iter (fun (mime, matches_format) ->
      List.iter (fun (size, expected_width) ->
          let label = Printf.sprintf "%s @%d" mime size in
          let width, encoded = Host_image.publish_variant_with_width ~mime ~size source
            |> Option.get in
          check (label ^ " reports the encoded width") (width = expected_width);
          check (label ^ " has the advertised format") (matches_format encoded);
          let encoded =
            if Sys.win32 && mime = "image/webp" then
              (* WIC display decoding can require the optional Windows WebP
                 extension. Publishing supplies its own WebP decoder. *)
              Option.get (Host_image.publish_variant ~mime:"image/png" ~size:1600 encoded)
            else encoded
          in
          let image = decode_variant label encoded in
          check_dimensions (label ^ " preserves aspect ratio") image expected_width size;
          if mime <> "image/jpeg" then
            check (label ^ " preserves translucent pixels")
              (Bytes.get_uint8 image.ipix 3 = 128
               && abs (Bytes.get_uint8 image.ipix 0 - 64) <= 4))
        [1024, 512; 1600, 800])
    [ "image/png", (fun b -> Bytes.starts_with ~prefix:(bytes_of_hex "89504e470d0a1a0a") b)
    ; "image/jpeg", (fun b -> Bytes.starts_with ~prefix:(bytes_of_hex "ffd8ff") b)
    ; "image/webp", (fun b -> Bytes.length b >= 12 &&
        Bytes.sub_string b 0 4 = "RIFF" && Bytes.sub_string b 8 4 = "WEBP") ];
  let source = oriented_jpeg (jpeg_baseline ()) 6 in
  let encoded = Option.get (Host_image.publish_variant ~mime:"image/jpeg" ~size:1024 source) in
  check_dimensions "Publishing preserves the orientation and size of a small JPEG"
    (decode_variant "oriented JPEG" encoded) 8 16;
  if not Host_platform.is_macos && not Sys.win32 then begin
    let cmyk_jpeg = bytes_of_hex
      "ffd8ffee000e41646f626500640000000002ffdb0043000302020302020303030304030304050805050404050a070706080c\
      0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffdb0043010304040504050905\
      0509140d0b0d1414141414141414141414141414141414141414141414141414141414141414141414141414141414141414\
      141414141414ffc00014080008080004011100021101031101041100ffc40016000101010000000000000000000000000000\
      0708ffc40014100100000000000000000000000000000000ffc400160101010100000000000000000000000000000609ffc4\
      0014110100000000000000000000000000000000ffda000e040100021103110400003f00aaad599edaa00000000000000000\
      0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
      0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
      0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
      0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
      000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000fffd9" in
    let webp = bytes_of_hex
      "524946468600000057454250565038207a000000300a009d012a000808003e31188b44a221a1102400200304b4b770bb008f\
      6e0000159bd1570832086aa935db68b84190435549aedb45c20c821aaa4d76da2e106410d5526bb6d170832086aa935db68b\
      84190435549aedb459c000feff8a4ffffd6a6463e8c5ffffeb60fff5b07ffad83ffad000000000000000" in
    List.iter (fun (mime, source) ->
        List.iter (fun (size, height) ->
            let label = Printf.sprintf "Resized source %s @%d" mime size in
            let encoded = Option.get (Host_image.publish_variant ~mime ~size source) in
            let image = decode_variant label encoded in
            check_dimensions label image size height;
            let channel = Bytes.get_uint8 image.ipix in
            check (label ^ " preserves the red source color")
              (channel 0 > 185 && channel 1 < 50 && channel 2 < 80))
          [1024, 4; 1600, 6])
      [ "image/jpeg", cmyk_jpeg; "image/webp", webp ];
    let source = png () in
    (* Insert a valid eXIf chunk with orientation 6 after IHDR. *)
    let exif = bytes_of_hex "0000001a6558496649492a0008000000010012010300010000000600000000000000b7481129" in
    let oriented_png = Bytes.concat Bytes.empty
      [ Bytes.sub source 0 33; exif; Bytes.sub source 33 (Bytes.length source - 33) ] in
    List.iter (fun (mime, original, w, h) ->
        let encoded = Option.get (Host_image.publish_variant ~mime ~size:1024 original) in
        check_dimensions ("Publishing preserves orientation and size for " ^ mime)
          (decode_variant mime encoded) w h)
      [ "image/png", oriented_png, 3, 4; "image/webp", oriented_webp (), 1, 2 ]
  end;
  begin
    (* Exact fixtures from the Chromium createImageBitmap/canvas comparison.
       They all use a 4 by 4 canvas. The offset frame is a green 2 by 2
       rectangle in the bottom-right corner. *)
    let chromium_fixtures =
      [ "APNG default image is the first frame", "image/png", `Red,
        String.concat ""
          [ "89504e470d0a1a0a0000000d4948445200000004000000040806000000a9f19e7e000000086163544c000000020000"
          ; "0000f38d93700000001a6663544c00000000000000040000000400000000000000000001000500005c2e44dc000000"
          ; "1249444154789c63f8cfc0f01f1933902e00003c401fe1e08177b40000001a6663544c000000010000000400000004"
          ; "0000000000000000000100050000c75dae08000000156664415400000002789c636060f8ff1f15932c00001c601fe1"
          ; "5b4a7d490000000049454e44ae426082" ]
      ; "APNG distinct poster", "image/png", `Green,
        String.concat ""
          [ "89504e470d0a1a0a0000000d4948445200000004000000040806000000a9f19e7e000000086163544c000000020000"
          ; "0000f38d93700000001249444154789c63f8cfc0f01f1933902e00003c401fe1e08177b40000001a6663544c000000"
          ; "00000000040000000400000000000000000001000500005c2e44dc000000136664415400000001789c6360f88f0649"
          ; "1700002c501fe11a8f64f90000001a6663544c0000000200000004000000040000000000000000000100050000b1b8"
          ; "9735000000156664415400000003789c636060f8ff1f15932c00001c601fe1b418cba80000000049454e44ae426082" ]
      ; "APNG distinct poster with offset SOURCE", "image/png", `Offset_green,
        String.concat ""
          [ "89504e470d0a1a0a0000000d4948445200000004000000040806000000a9f19e7e000000086163544c000000020000"
          ; "0000f38d93700000001249444154789c63f8cfc0f01f1933902e00003c401fe1e08177b40000001a6663544c000000"
          ; "00000000020000000200000002000000020001000500002cfb33d5000000126664415400000001789c6360f80f8530"
          ; "060043ce07f9cf154da00000001a6663544c0000000200000004000000040000000000000000000100050000b1b897"
          ; "35000000156664415400000003789c636060f8ff1f15932c00001c601fe1b418cba80000000049454e44ae426082" ]
      ; "APNG distinct poster with offset OVER", "image/png", `Offset_green,
        String.concat ""
          [ "89504e470d0a1a0a0000000d4948445200000004000000040806000000a9f19e7e000000086163544c000000020000"
          ; "0000f38d93700000001249444154789c63f8cfc0f01f1933902e00003c401fe1e08177b40000001a6663544c000000"
          ; "00000000020000000200000002000000020001000500015bfc0343000000126664415400000001789c6360f80f8530"
          ; "060043ce07f9cf154da00000001a6663544c0000000200000004000000040000000000000000000100050000b1b897"
          ; "35000000156664415400000003789c636060f8ff1f15932c00001c601fe1b418cba80000000049454e44ae426082" ]
      ; "WebP with opaque red animation background", "image/webp", `Offset_green,
        String.concat ""
          [ "524946468400000057454250565038580a00000002000000030000030000414e494d060000000000ffff0000414e4d"
          ; "4628000000010000010000010000010000c80000005650384c0f0000002f0140000007d0ff88fe0722a2ff0100414e"
          ; "4d4628000000000000000000030000030000c80000025650384c0f0000002f03c000000710d1fffe0722a2ff0100" ] ] in
    List.iter (fun (label, mime, first_frame, source) ->
      let source = bytes_of_hex source in
      List.iter (fun size ->
        let label = Printf.sprintf "%s @%d" label size in
        let width, encoded = match Host_image.publish_variant_with_width ~mime ~size source with
          | Some variant -> variant
          | None -> failwith (label ^ ": publishing did not report an encoded width")
        in
        check (label ^ " reports the full canvas width") (width = 4);
        let encoded =
          if mime = "image/webp" then begin
            check (label ^ " is static WebP")
              (Bytes.length encoded > 20 && Bytes.sub_string encoded 0 4 = "RIFF"
               && Bytes.sub_string encoded 8 4 = "WEBP"
               && (Bytes.sub_string encoded 12 4 <> "VP8X"
                   || Bytes.get_uint8 encoded 20 land 2 = 0));
            if Sys.win32 then
              Host_image.publish_variant ~mime:"image/png" ~size encoded |> Option.get
            else encoded
          end else encoded
        in
        let image = decode_variant label encoded in
        check_dimensions label image 4 4;
        let pixel index =
          let offset = index * 4 in
          let channel delta = Bytes.get_uint8 image.ipix (offset + delta) in
          let r, g, b, a = channel 0, channel 1, channel 2, channel 3 in
          let green =
            a = 255 && (if mime = "image/png" then (r, g, b) = (0, 255, 0)
                        else g > 150 && g > r + 75 && g > b + 75) in
          match first_frame with
          | `Red -> (r, g, b, a) = (255, 0, 0, 255)
          | `Green -> green
          | `Offset_green when index mod 4 >= 2 && index / 4 >= 2 -> green
          | `Offset_green -> (r, g, b, a) = (0, 0, 0, 0)
        in
        check (label ^ " matches Chromium frame and canvas pixels")
          (List.for_all pixel (List.init 16 Fun.id)))
        [1024; 1600])
      chromium_fixtures
  end;
  if Host_platform.is_macos then begin
    (* A 1700×16 APNG with EXIF orientation 6 before acTL, a red poster,
       and a 16×4 green first frame at (417, 8). Chromium rotates the canvas
       and its partial frame, then downsizes the result. *)
    let rotated = bytes_of_hex (String.concat ""
        [ "89504e470d0a1a0a0000000d49484452000006a4000000100806000000705b1e610000001a6558496649492a0008000000"
        ; "010012010300010000000600000000000000b7481129000000086163544c0000000200000000f38d93700000009d494441"
        ; "5478daedd92101000008c0b0f72f0d29404dacc0ed9b1a000000000000b892080000000000001852000000000000185200"
        ; "00000000006048010000000000604801000000000060480100000000008021050000000000802105000000000080210500"
        ; "00000000008614000000000000861400000000000086140000000000001852000000000000185200000000000060480100"
        ; "00000000f065014cb9b7dee400ad360000001a6663544c000000000000001000000004000001a100000008000100050000"
        ; "3ebd15b400000014666441540000000178da6360f84f211cfa06000084047f81799904cc0000001a6663544c0000000200"
        ; "00001000000004000001a100000008000100050000d32bc65d00000016666441540000000378da636060f8ff9f323ce40d"
        ; "000044447f8146f4c4b00000000049454e44ae426082" ]) in
    List.iter (fun (size, width, probe_x) ->
        let encoded = Option.get (Host_image.publish_variant ~mime:"image/png" ~size rotated) in
        let image = Result.fold ~ok:Fun.id ~error:failwith (Host_image.decode encoded) in
        let pixel x y = Bytes.sub_string image.Lui_scene.ipix ((y * image.iw + x) * 4) 4 in
        check (Printf.sprintf "APNG EXIF rotation and scaled transparent canvas @%d" size)
          (image.iw = width && image.ih = size
           && pixel 0 0 = "\000\000\000\000"
           && pixel (width - 1) (size / 4) = "\000\000\000\000"
           && pixel probe_x (3 * size / 4) = "\000\000\000\000"
           && let green = pixel probe_x (size / 4) in
              green.[0] = '\000' && Char.code green.[1] > 220 && green.[2] = '\000'
                && Char.code green.[3] > 220))
      [1024, 10, 3; 1600, 15, 5]
  end

let () = begin
  if Host_image.supports_publish_variants then test_publish_image_variants ();
  let errors=ref [] in
  let expect message condition=if not condition then errors:=message::!errors in
  let colors=[|(240,20,30);(20,220,40);(30,40,230);(230,220,30)|] in
  let orders=[|[|0;1;2;3|];[|1;0;3;2|];[|3;2;1;0|];[|2;3;0;1|];
    [|0;2;1;3|];[|2;0;3;1|];[|3;1;2;0|];[|1;3;0;2|]|] in
  let load name encoded accept =
    let executor,pump=Lui_resource.executor_queued () in
    let images=Host_images.create ~executor ~source:(fun _store _id _url -> Lui_resource_loaders.Bytes encoded)
      ~on_change:(fun _ -> ()) () in
    let store=Lui_store.create () in
    Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
      let initial=batch (add 1 name @ add 2 name) in
      Lui_store.apply_batch store initial;Host_images.sync_batch images store initial;
      expect (name ^ ": one decode task") (pump ()=1);
      expect (name ^ ": publication waits for foreground") (Host_images.image_of images 1=None);
      Host.drain ();
      (match Host_images.image_of images 1 with
       | None -> expect (name ^ ": JPEG does not publish a decoded bitmap") false
       | Some image ->
         expect (name ^ ": both owners share the decoded bitmap") (Host_images.image_of images 2=Some image);
         accept image);
      let removed=batch [DropNode 1;DropNode 2] in
      Lui_store.apply_batch store removed;Host_images.sync_batch images store removed;
      expect (name ^ ": last owner releases the resource")
        (Host_images.resource_count images=0 && Host_images.owner_count images=0)) in
  List.iter (fun (name,fixture) ->
    for orientation=1 to 8 do
      let label=Printf.sprintf "%s orientation %d" name orientation in
      load label (oriented_jpeg (fixture ()) orientation) (fun image ->
        let width,height=if orientation<=4 then 16,8 else 8,16 in
        expect (label ^ ": EXIF-adjusted dimensions") (image.Lui_scene.iw=width && image.ih=height);
        if image.iw=width && image.ih=height then
          List.iteri (fun quadrant (x,y) ->
            let offset=(y*width+x)*4 in
            let red,green,blue=colors.(orders.(orientation-1).(quadrant)) in
            expect (label ^ ": top-left RGBA pixel order and orientation")
              (abs (Bytes.get_uint8 image.ipix offset-red)<=8 &&
               abs (Bytes.get_uint8 image.ipix (offset+1)-green)<=8 &&
               abs (Bytes.get_uint8 image.ipix (offset+2)-blue)<=8 &&
               Bytes.get_uint8 image.ipix (offset+3)=255))
            [width/4,height/4;3*width/4,height/4;width/4,3*height/4;3*width/4,3*height/4])
    done) ["baseline",jpeg_baseline;"progressive",jpeg_progressive];
  load "grayscale" (jpeg_gray ()) (fun image ->
    expect "Grayscale JPEG dimensions" (image.Lui_scene.iw=7 && image.ih=3);
    expect "Grayscale JPEG expands to opaque RGBA"
      (Bytes.length image.ipix=7*3*4 && Bytes.get_uint8 image.ipix 0=101 &&
       Bytes.get_uint8 image.ipix 1=101 && Bytes.get_uint8 image.ipix 2=101 && Bytes.get_uint8 image.ipix 3=255));
  List.iter (fun encoded ->
    let executor,pump=Lui_resource.executor_queued () in
    let images=Host_images.create ~executor ~source:(fun _store _id _url -> Lui_resource_loaders.Bytes encoded)
      ~on_change:(fun _ -> expect "Malformed JPEG must not publish a bitmap" false) () in
    Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
      let store=Lui_store.create () and initial=batch (add 1 "malformed-jpeg") in
      Lui_store.apply_batch store initial;Host_images.sync_batch images store initial;
      ignore (pump ());Host.drain ();
      expect "Truncated and malformed JPEG reject without a bitmap" (Host_images.image_of images 1=None)))
    (let without_end_marker encoded = Bytes.sub encoded 0 (Bytes.length encoded - 2) in
     (* Image I/O and WIC can recover a complete scan without the end marker. *)
     let strict_truncation =
       if Host_platform.is_macos || Sys.win32 then []
       else [without_end_marker (jpeg_baseline ())] in
     [Bytes.sub (jpeg_baseline ()) 0 200] @ strict_truncation @
     [bytes_of_hex "ffd8ffe000104a46494600"]);
  let path=Filename.temp_file "native-jpeg-file" ".jpg" in
  Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
    Out_channel.with_open_bin path (fun output -> output_bytes output (jpeg_baseline ()));
    let local=try Some (Host_icons.file_image path) with _ -> None in
    expect "Local file images use the same JPEG decoder"
      (match local with Some image -> image.Lui_scene.iw=16 && image.ih=8 | None -> false));
  let oriented_webp=oriented_webp () in
  (* Base Windows installations do not guarantee a WIC WebP codec. *)
  if not Sys.win32 then begin
    let webp=bytes_of_hex "52494646220000005745425056503820160000003001009d012a010001000ec0fe25a400037000000000" in
    expect "platform decoder handles WebP outside the bundled codec set"
      (match Host_image.decode webp with
       | Ok image -> image.Lui_scene.iw=1 && image.ih=1 && Bytes.length image.ipix=4
       | Error _ -> false);
    expect "truncated WebP rejects without a bitmap"
      (match Host_image.decode (Bytes.sub webp 0 (Bytes.length webp - 2)) with
       | Ok _ -> false
       | Error _ -> true);
    expect "WebP EXIF orientation rotates dimensions and pixels"
      (match Host_image.decode oriented_webp with
       | Ok image ->
         let pixel offset channel = Bytes.get_uint8 image.Lui_scene.ipix (offset + channel) in
         image.Lui_scene.iw=1 && image.ih=2 &&
         pixel 0 0 > 200 && pixel 0 1 < 80 &&
         pixel 4 1 > 200 && pixel 4 0 < 80
       | Error _ -> false)
  end;
  if not Host_platform.is_macos && not Sys.win32 then begin
    let without_exif_flag = Bytes.copy oriented_webp in
    Bytes.set without_exif_flag 20 '\000';
    expect "Linux WebP ignores EXIF without the VP8X feature flag"
      (match Host_image.decode without_exif_flag with
       | Ok image -> image.Lui_scene.iw=2 && image.ih=1
       | Error _ -> false);
    let exif_outside_riff = Bytes.copy oriented_webp in
    Bytes.set exif_outside_riff 4 (Char.chr 48);
    Bytes.set exif_outside_riff 5 '\000';
    Bytes.set exif_outside_riff 6 '\000';
    Bytes.set exif_outside_riff 7 '\000';
    expect "Linux WebP ignores EXIF outside the RIFF boundary"
      (match Host_image.decode exif_outside_riff with
       | Ok image -> image.Lui_scene.iw=2 && image.ih=1
       | Error _ -> false);
    let avif=bytes_of_hex "0000001c667479706176696600000000617669666d6966316d696166000000ea6d657461000000000000002168646c72000000000000000070696374000000000000000000000000000000000e7069746d00000000000100000022696c6f630000000044400001000100000000010e000100000000000000230000002369696e6600000000000100000015696e6665020000000001000061763031000000006a697072700000004b6970636f00000013636f6c726e636c78000200020006800000000c6176314381000c000000001469737065000000000000001000000010000000107069786900000000030808080000001769706d610000000000000001000104818203840000002b6d64617412000a09180cffda204040d0803214441000001000047fba5bdd381b9f2b8c1b5f6e80" in
    let heic=bytes_of_hex "0000001c6674797068656963000000006d696631686569636d696166000001ad6d657461000000000000002168646c72000000000000000070696374000000000000000000000000000000000e7069746d0000000000020000001069646174000000000010001000000038696c6f630100000044400002000100000000000001d1000100000000000000c100020001000000000000000100000000000000080000003869696e6600000000000200000015696e66650200000100010000687663310000000015696e666502000000000200006772696400000000d869707270000000b66970636f00000076687663430103700000000000000000001ef000fcfdf8f800000f03200001001840010c01ffff03700000030090000003000003001eba0240210001002a42010103700000030090000003000003001ea020810596eaae9ae6e04040c0800000030080000003008422000100064401c173c18900000014697370650000000000000010000000100000001469737065000000000000004000000040000000107069786900000000030808080000001a69706d610000000000000002000102810300020202840000001a69726566000000000000000e64696d67000200010001000000c96d646174000000bd2801af06b21b3d658066d61b1dfc768ffffa339f21ec28eb53eec489ffdefdfffb2beb03eba121d7d76ae2a21c33f2558f530eacb8785a59678e5ee77aa86ab6231964ecadcd580c89ddaea2a2b1999c0e04577415ced99b1b6f5d07008944c4a07df994f6ab978c4574f7c2d2aa3eea8664edcf5172baaa72b2c2886a5f412f6f203a8c6d5cd9fc5f40d64be2b9f394904c970f47596d5650a2b85c47ed8fed02e3ddd9068330434f075349a26aec57321622ae1889768e298ade08c0" in
    let alpha_avif=bytes_of_hex "0000001c667479706176696600000000617669666d6966316d696166000001986d657461000000000000002168646c72000000000000000070696374000000000000000000000000000000000e7069746d00000000000100000034696c6f63000000004440000200020000000001bc0001000000000000001700010000000001d3000100000000000000230000003869696e6600000000000200000015696e66650200000000010000617630310000000015696e666502000000000200006176303100000000d769707270000000b16970636f00000013636f6c726e636c78000200020006800000000c6176314381001c0000000014697370650000000000000010000000100000000e7069786900000000010800000038617578430000000075726e3a6d7065673a6d706567423a636963703a73797374656d733a617578696c696172793a616c706861000000000c6176314381000c000000001469737065000000000000001000000010000000107069786900000000030808080000001e69706d61000000000000000200010481860788000204820384850000001a69726566000000000000000e6175786c000200010001000000426d64617412000a05180cffda54320c441000004004a5dc11d82d9512000a09180cffda204040d0803214441000001000047fba5bdd381b9f2b8c1b5f6e80" in
    let premult_avif=bytes_of_hex "0000001c667479706176696600000000617669666d6966316d696166000001a66d657461000000000000002168646c72000000000000000070696374000000000000000000000000000000000e7069746d00000000000100000034696c6f63000000004440000200020000000001ca0001000000000000001500010000000001df0001000000000000001f0000003869696e6600000000000200000015696e66650200000000010000617630310000000015696e666502000000000200006176303100000000d769707270000000b16970636f00000013636f6c726e636c78000200020006800000000c6176314381001c0000000014697370650000000000000010000000100000000e7069786900000000010800000038617578430000000075726e3a6d7065673a6d706567423a636963703a73797374656d733a617578696c696172793a616c706861000000000c61763143812000000000001469737065000000000000001000000010000000107069786900000000030808080000001e69706d61000000000000000200010481860788000204820384850000002869726566000000000000000e6175786c0002000100010000000e7072656d0001000100020000003c6d64617412000a05180cffda54320a4400007048588694d18012000a08380cffda408081a4321144000086c61c7983b1b485fe660edc18a0" in
    let validate label encoded =
      expect label
        (match Host_image.decode encoded with
         | Ok image ->
           let pixel x y channel = Bytes.get_uint8 image.Lui_scene.ipix ((y * image.Lui_scene.iw + x) * 4 + channel) in
           image.Lui_scene.iw=16 && image.ih=16 &&
           pixel 4 8 0 > pixel 4 8 1 + 40 &&
           pixel 12 8 1 > pixel 12 8 0 + 40
         | Error _ -> false) in
    validate "Linux libheif decodes AVIF images" avif;
    let compatible_brand_avif = Bytes.copy avif in
    Bytes.set compatible_brand_avif 8 'M';
    Bytes.set compatible_brand_avif 9 'A';
    Bytes.set compatible_brand_avif 10 '1';
    Bytes.set compatible_brand_avif 11 'B';
    validate "Linux libheif decodes compatible-brand AVIF images" compatible_brand_avif;
    let sequence_avif = Bytes.copy avif in
    Bytes.set sequence_avif 8 'a';
    Bytes.set sequence_avif 9 'v';
    Bytes.set sequence_avif 10 'i';
    Bytes.set sequence_avif 11 's';
    expect "Linux AVIF image sequences stay unsupported"
      (match Host_image.decode sequence_avif with Ok _ -> false | Error _ -> true);
    let compatible_sequence_avif = Bytes.copy compatible_brand_avif in
    Bytes.set compatible_sequence_avif 24 'a';
    Bytes.set compatible_sequence_avif 25 'v';
    Bytes.set compatible_sequence_avif 26 'i';
    Bytes.set compatible_sequence_avif 27 's';
    expect "Linux compatible-brand AVIF sequences stay unsupported"
      (match Host_image.decode compatible_sequence_avif with Ok _ -> false | Error _ -> true);
    validate "Linux libheif decodes HEIC images" heic;
    expect "Linux libheif premultiplies AVIF alpha"
      (match Host_image.decode alpha_avif with
       | Ok image ->
         let pixel x y channel = Bytes.get_uint8 image.Lui_scene.ipix ((y * image.Lui_scene.iw + x) * 4 + channel) in
         image.Lui_scene.iw=16 && image.ih=16 &&
         pixel 4 8 0 >= 110 && pixel 4 8 0 <= 140 &&
         pixel 4 8 3 >= 120 && pixel 4 8 3 <= 136 &&
         pixel 12 8 1 > 200 && pixel 12 8 3 = 255
       | Error _ -> false);
    expect "Linux libheif keeps premultiplied AVIF alpha"
      (match Host_image.decode premult_avif with
       | Ok image ->
         let pixel x y channel = Bytes.get_uint8 image.Lui_scene.ipix ((y * image.Lui_scene.iw + x) * 4 + channel) in
         image.Lui_scene.iw=16 && image.ih=16 &&
         pixel 4 8 0 >= 100 && pixel 4 8 0 <= 150 &&
         pixel 4 8 3 >= 120 && pixel 4 8 3 <= 136
       | Error _ -> false);
    expect "truncated AVIF/HEIC reject without a bitmap"
      (List.for_all (fun encoded ->
         match Host_image.decode encoded with Ok _ -> false | Error _ -> true)
         [Bytes.sub avif 0 (Bytes.length avif / 2); Bytes.sub heic 0 (Bytes.length heic / 2)])
  end;
  List.iter prerr_endline (List.rev !errors);
  check "Native JPEG decode, orientation, source ownership and local files" (!errors=[]);
  print_endline "native JPEG baseline/progressive, EXIF orientation, grayscale and local file: OK"
end

let () = match Sys.getenv_opt "LOGSEQ_NATIVE_IMAGE_PROBE_URL" with
  | None -> ()
  | Some url ->
      let foreground=Domain.self () and notices=ref 0 in
      let images=Host_images.create ~on_change:(fun _ ->
        check "network completion stays on foreground" (Domain.self ()=foreground);incr notices) () in
      let store=Lui_store.create () in
      let initial=batch (add 1 url) in
      Lui_store.apply_batch store initial;Host_images.sync_batch images store initial;
      let deadline=Unix.gettimeofday () +. 35. in
      while Host_images.image_of images 1=None && Unix.gettimeofday ()<deadline do
        Host.drain ();Thread.delay 0.005
      done;
      let bitmap=Option.get (Host_images.image_of images 1) in
      check "real HTTPS image publishes once" (!notices=1);
      List.iter (fun scale ->
        let hooks={Lui_paint.default_hooks with image_of=Host_images.image_of images} in
        let host=Lui_host.create ~hooks ~layout:(module Lui_layout)
          ~renderer:{name="image-probe";render=(fun _ -> Bytes.empty)}
          ~width:300 ~height:300 ~scale () in
        ignore (Lui_host.apply_batch host (batch
          ([CreateNode (10,Root);CreateNode (20,Column);InsertChild (10,20,0)] @
           add 1 url @ [InsertChild (20,1,0);SetProp (1,WidthValue,IntValue 70)])));
        ignore (Lui_host.repaint host);
        let rect=Option.get (Lui_host.layout_rect host 1) in
        check "HTTPS image has natural rendered height" (abs_float (rect.h -. Float.round
          (70. *. float_of_int bitmap.ih /. float_of_int bitmap.iw *. scale))<0.01);
        check "HTTPS image paints through native scene" (List.exists (function
          | Lui_scene.Image op -> op.iimage=bitmap | _ -> false) (Lui_host.scene host).ops);
        Printf.printf "native HTTPS bitmap=%dx%d scale=%.0f frame=%.2fx%.2f\n%!"
          bitmap.iw bitmap.ih scale (rect.w /. scale) (rect.h /. scale)) [1.;2.];
      Host_images.dispose images
