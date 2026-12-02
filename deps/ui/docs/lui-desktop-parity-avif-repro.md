# Reproduce the macOS AVIF timing audit

The signed SDL3/Metal prototype was built on Logseq `1f48e3a5cf` with
LUI `e05b5904` on macOS 26.6.2. This page contains the exact prototype
diff and standalone probes, plus the synthetic inputs. Work in a
separate checkout and use an isolated graph and worker for host testing.

## Extract the files

From the repository root, run the following command. The extractor
restores the single-space blank context lines in the original diff so
the recovered patch can be checked against the signed run's source diff.

```sh
python3 - deps/ui/docs/lui-desktop-parity-avif-repro.md ./avif-probes <<'PY'
import base64
from pathlib import Path
import re
import sys

page = Path(sys.argv[1]).read_text()
target = Path(sys.argv[2])
target.mkdir(exist_ok=False)
pattern = r"(?m)^### `([^\x60]+)`\n\n~~~\w+\n(.*?)^~~~$"
files = re.findall(pattern, page, flags=re.DOTALL)
assert len(files) == 11
for filename, content in files:
    if filename.endswith((".avif", ".heics")):
        data = base64.b64decode(content)
    elif filename.endswith(".patch"):
        data = re.sub(r"(?m)^$", " ", content.removesuffix("\n")).encode() + b"\n"
    else:
        data = content.encode()
    (target / filename).write_bytes(data)
PY
```

The patch and fixtures have these SHA-256 hashes.

```text
ff401a5703b77ef241f8a2232bf55754cdc993cf271cea009fcb7030fc7c2da7  imageio-candidate.patch
379368df0082bb17cf78e16c93c12617c7042dd23d9a4822c1c32ee73b0afec1  alpha-two-plays.avif
30c6bdcf99609b53621347abf750a1100a56022f2ba23335006bcd4b34c5f65e  red-blue.avif
11bc66b69e9b28dfbfc738bc15f93655a9f493da0af32b47713e4a5c6896dbf1  budget-2048.avif
fa444747d321b5e92c61466c6a5e5e94a5b7475e7912c365e635dfb3de17b5df  red-blue.heics
```

## Run the probes

From the new `avif-probes` directory, run these commands on macOS.
The worker probes count a deadline as missed when the decoded frame
becomes ready more than 20 ms after its intended display time.
WebKit pixel sampling reports transitions at snapshot completion with
a 50 ms interval between requests.

```sh
swiftc -O -o predecode predecode.swift
for workers in 1 2 3; do ./predecode alpha-two-plays.avif "$workers" 2; done
./predecode red-blue.avif 2 2
./predecode budget-2048.avif 1 1

swiftc -O -o imageio-variants imageio-variants.swift
./imageio-variants alpha-two-plays.avif incremental
./imageio-variants alpha-two-plays.avif provider
./imageio-variants red-blue.heics incremental

swiftc -O -o webk-avif webk-avif.swift
./webk-avif alpha-two-plays.avif
./webk-avif alpha-two-plays.avif hidden
./webk-avif red-blue.avif

swiftc -parse-as-library -O -o avasset avasset.swift
./avasset alpha-two-plays.avif
```

To test the decoder directly, use `ffprobe` from FFmpeg to extract the
AV1 sample bytes, timestamps, and configuration records. The Swift probe
reports the VideoToolbox session and decode status for each track and
whether each sample produces a pixel buffer.

```sh
python3 videotoolbox-samples.py > videotoolbox-samples.json
swiftc -O -o avif-videotoolbox avif-videotoolbox.swift
./avif-videotoolbox videotoolbox-samples.json
```

To reproduce the signed host prototype, check out `1f48e3a5cf` in
a separate worktree, run `git apply --check /path/to/imageio-candidate.patch`
and apply the patch there. Use the pinned LUI revision and the
[experimental native host build](../ocaml_host/README.md).
Test the three-frame fixture with the native outline and lightbox.

## Patch, probes, and fixtures

### `imageio-candidate.patch`

~~~diff
diff --git a/deps/ui/ocaml_host/host_image.ml b/deps/ui/ocaml_host/host_image.ml
index 61f919128e..c1bc529a4c 100644
--- a/deps/ui/ocaml_host/host_image.ml
+++ b/deps/ui/ocaml_host/host_image.ml
@@ -29,10 +29,14 @@ external webp_open : bytes -> int -> int -> webp_decoder * int * int = "logseq_n
 external webp_next : webp_decoder -> bool -> bytes * int = "logseq_native_webp_next"
 external webp_close : webp_decoder -> unit = "logseq_native_webp_close"

-type gif_decoder
-external gif_open : bytes -> (gif_decoder * int * int) option = "logseq_native_gif_open"
-external gif_frame : gif_decoder -> int -> int -> int -> bytes * float = "logseq_native_gif_frame"
-external gif_close : gif_decoder -> unit = "logseq_native_gif_close"
+type imageio_decoder
+external imageio_open : bytes -> bool -> (imageio_decoder * int * int * int * int) option
+  = "logseq_native_imageio_animation_open"
+external imageio_frame : imageio_decoder -> int -> int -> int -> bytes * float
+  = "logseq_native_imageio_animation_frame"
+external imageio_close : imageio_decoder -> unit = "logseq_native_imageio_animation_close"
+
+type imageio_format = Gif | Avif

 let animated_gif encoded =
   let length = Bytes.length encoded in
@@ -65,7 +69,7 @@ let animated_gif encoded =

 type decoder =
   | Webp of { handle : webp_decoder; mutable timestamp : int }
-  | Gif of { handle : gif_decoder; width : int; height : int; mutable index : int }
+  | Imageio of { handle : imageio_decoder; width : int; height : int; mutable index : int }

 type decoder_state = Available of decoder | Decoding | Closed
 type animation = {
@@ -134,35 +138,48 @@ let open_animation encoded =
           raise exn
   with Failure message -> Error message

-let open_gif_animation encoded =
-  let width = Bytes.get_uint16_le encoded 6 in
-  let height = Bytes.get_uint16_le encoded 8 in
-  if width = 0 || height = 0 || width > max_canvas_bytes / 4 / height then Ok None
+let imageio_canvas_bytes width height =
+  if width <= 0 || height <= 0 || width > max_canvas_bytes / 4 / height then 0
+  else width * height * 4
+
+let open_imageio_animation format encoded =
+  let gif_width, gif_height =
+    match format with
+    | Gif -> Bytes.get_uint16_le encoded 6, Bytes.get_uint16_le encoded 8
+    | Avif -> 0, 0
+  in
+  let gif_canvas = imageio_canvas_bytes gif_width gif_height in
+  let encoded_bytes = Bytes.length encoded in
+  (* GIF dimensions are in the header. For AVIF, reserve the encoded copy
+     now and get the dimensions from ImageIO before decoding any frames. *)
+  let reserved = encoded_bytes + 5 * gif_canvas in
+  if (format = Gif && gif_canvas = 0) || not (reserve_animation reserved) then Ok None
   else
-    let canvas_bytes = width * height * 4 in
-    let decoder_bytes = Bytes.length encoded + 4 * canvas_bytes in
-    let reserved = decoder_bytes + canvas_bytes in
-    (* Reserve before ImageIO copies the input. Outside the animation
-       budget the caller can still use the existing first-frame decoder. *)
-    if not (reserve_animation reserved) then Ok None
-    else
-      match gif_open encoded with
-      | None ->
+    match imageio_open encoded (format = Avif) with
+    | None ->
+        release_reservation reserved;
+        Ok None
+    | Some (handle, frames, plays, width, height) ->
+        let width, height = if format = Gif then gif_width, gif_height else width, height in
+        let canvas_bytes = imageio_canvas_bytes width height in
+        if canvas_bytes = 0 || (format = Avif && not (reserve_animation (5 * canvas_bytes))) then begin
+          imageio_close handle;
           release_reservation reserved;
           Ok None
-      | Some (handle, frames, plays) ->
-          let decoder = Gif { handle; width; height; index = 0 } in
-          Ok (Some ({ decoder = Atomic.make (Available decoder); decoder_bytes;
+        end else
+          let decoder = Imageio { handle; width; height; index = 0 } in
+          Ok (Some ({ decoder = Atomic.make (Available decoder);
+                      decoder_bytes = encoded_bytes + 4 * canvas_bytes;
                       canvas_bytes = Atomic.make canvas_bytes },
                     { width; height; frames; plays }))
-      | exception exn ->
-          release_reservation reserved;
-          match exn with Failure message -> Error message | _ -> raise exn
+    | exception exn ->
+        release_reservation reserved;
+        match exn with Failure message -> Error message | _ -> raise exn

 let close_decoder animation decoder =
   (match decoder with
    | Webp { handle; _ } -> webp_close handle
-   | Gif { handle; _ } -> gif_close handle);
+   | Imageio { handle; _ } -> imageio_close handle);
   release_reservation animation.decoder_bytes

 let finish_animation animation =
@@ -191,10 +208,10 @@ let next_frame animation ~restart =
                   let delay = timestamp - (if restart then 0 else webp.timestamp) in
                   webp.timestamp <- timestamp;
                   pixels, float delay /. 1000.
-              | Gif gif ->
-                  let index = if restart then 0 else gif.index in
-                  let frame = gif_frame gif.handle index gif.width gif.height in
-                  gif.index <- index + 1;
+              | Imageio imageio ->
+                  let index = if restart then 0 else imageio.index in
+                  let frame = imageio_frame imageio.handle index imageio.width imageio.height in
+                  imageio.index <- index + 1;
                   frame in
             (* Match browser handling of very short or zero frame delays. *)
             let duration = if delay <= 0.01 then 0.1 else delay in
@@ -212,30 +229,40 @@ let heif_sequence_brand brand =
   | "avis" | "msf1" | "hevc" | "hevx" | "hevm" | "hevs" -> true
   | _ -> false

+let ftyp_end encoded =
+  let length = Bytes.length encoded in
+  if length < 16 || Bytes.sub_string encoded 4 4 <> "ftyp" then 0
+  else
+    let box_size = Int32.to_int (Bytes.get_int32_be encoded 0) in
+    let box_end = if box_size = 0 then length else box_size in
+    if box_end < 16 || box_end > length then 0 else box_end
+
 let sniff_heif encoded =
-  let length=Bytes.length encoded in
-  let be32 position =
-    (Bytes.get_uint8 encoded position lsl 24) lor
-    (Bytes.get_uint8 encoded (position + 1) lsl 16) lor
-    (Bytes.get_uint8 encoded (position + 2) lsl 8) lor
-    Bytes.get_uint8 encoded (position + 3) in
-  if length < 16 || Bytes.sub_string encoded 4 4 <> "ftyp" then false
+  let box_end = ftyp_end encoded in
+  if box_end = 0 then false
   else
-    let box_size=be32 0 in
-    let box_end=if box_size=0 then length else box_size in
-    if box_end < 16 || box_end > length then false
+    let major = Bytes.sub_string encoded 8 4 in
+    if heif_sequence_brand major then false
     else
-      let major=Bytes.sub_string encoded 8 4 in
-      if heif_sequence_brand major then false
-      else
-        let rec compatible position still =
-          if position + 4 > box_end then still
-          else
-            let brand=Bytes.sub_string encoded position 4 in
-            if heif_sequence_brand brand then false
-            else compatible (position + 4) (still || heif_brand brand) in
-        compatible 16 (heif_brand major)
+      let rec compatible position still =
+        if position + 4 > box_end then still
+        else
+          let brand = Bytes.sub_string encoded position 4 in
+          if heif_sequence_brand brand then false
+          else compatible (position + 4) (still || heif_brand brand) in
+      compatible 16 (heif_brand major)

+let imageio_animation_format encoded =
+  if not Host_platform.is_macos then None
+  else if animated_gif encoded then Some Gif
+  else
+    let box_end = ftyp_end encoded in
+    let rec compatible position =
+      position + 4 <= box_end
+      && (Bytes.sub_string encoded position 4 = "avis" || compatible (position + 4))
+    in
+    if box_end > 0 && (Bytes.sub_string encoded 8 4 = "avis" || compatible 16)
+    then Some Avif else None

 let decode encoded =
   match Lui_image.sniff encoded with
diff --git a/deps/ui/ocaml_host/host_image.mli b/deps/ui/ocaml_host/host_image.mli
index 941a55fbb8..9182e63e8f 100644
--- a/deps/ui/ocaml_host/host_image.mli
+++ b/deps/ui/ocaml_host/host_image.mli
@@ -16,7 +16,9 @@ val animated_webp_dimensions : bytes -> (int * int, string) result
 val animated_webp_preview : bytes -> (Lui_scene.image, string) result
 val open_animation : bytes -> (animation * animation_info, string) result
 val animated_gif : bytes -> bool
-val open_gif_animation : bytes -> ((animation * animation_info) option, string) result
+type imageio_format = Gif | Avif
+val imageio_animation_format : bytes -> imageio_format option
+val open_imageio_animation : imageio_format -> bytes -> ((animation * animation_info) option, string) result
 val next_frame : animation -> restart:bool -> (frame, string) result
 (* Release decoder storage while retaining the displayed canvas's reservation.
    An active decode releases the decoder when it leaves the codec. *)
diff --git a/deps/ui/ocaml_host/host_images.ml b/deps/ui/ocaml_host/host_images.ml
index 7b0958c94c..8a9d26f818 100644
--- a/deps/ui/ocaml_host/host_images.ml
+++ b/deps/ui/ocaml_host/host_images.ml
@@ -149,13 +149,22 @@ let decode ~defer_webp task encoded =
       if Resource.task_cancelled task then Error "cancelled"
       else if defer_webp then stage_preview encoded
       else Result.bind (Host_image.open_animation encoded) (decode_first_frame task))
-  else if not defer_webp && Host_image.animated_gif encoded then
-    decode_animation (fun () ->
-      if Resource.task_cancelled task then Error "cancelled"
-      else Result.bind (Host_image.open_gif_animation encoded) (function
-        | Some animation -> decode_first_frame task animation
-        | None -> still ()))
-  else still ()
+  else if defer_webp then still ()
+  else
+    match Host_image.imageio_animation_format encoded with
+    | None -> still ()
+    | Some format ->
+        decode_animation (fun () ->
+          if Resource.task_cancelled task then Error "cancelled"
+          else
+            let fallback = function
+              | Error _ when format = Host_image.Avif && not (Resource.task_cancelled task) ->
+                  still ()
+              | result -> result in
+            match Host_image.open_imageio_animation format encoded with
+            | Ok None -> still ()
+            | Ok (Some animation) -> fallback (decode_first_frame task animation)
+            | Error _ as error -> fallback error)

 let sync_node t retired store id =
   let url =
diff --git a/deps/ui/ocaml_host/host_images_test.ml b/deps/ui/ocaml_host/host_images_test.ml
index c82a33c8fb..10c9e360fc 100644
--- a/deps/ui/ocaml_host/host_images_test.ml
+++ b/deps/ui/ocaml_host/host_images_test.ml
@@ -212,6 +212,85 @@ let () =
     print_endline "native GIF playback timing, disposal and loop count: OK"
   end

+let () =
+  if Host_platform.is_macos then begin
+    (* AVIF with a color track and a changing alpha track. Encoded with
+       Pillow/libavif and remuxed with FFmpeg -loop 2 for two total plays. *)
+    let encoded = bytes_of_hex (String.concat ""
+      [ "0000002c66747970617669730000000061766973617669666d73663169736f386d6966316d6961664d413141000001a86d657461000000"
+      ; "000000002f68646c720000000000000000706963740000000000000000000000005069637475726548616e646c6572000000000e706974"
+      ; "6d0000000000010000002c696c6f6300000000440000020001000000010000074900000039000200000001000007820000002300000042"
+      ; "69696e660000000000020000001a696e6665020000000001000061763031436f6c6f72000000001a696e66650200000000020000617630"
+      ; "31416c706861000000001a69726566000000000000000e6175786c000200010001000000d769707270000000b16970636f000000146973"
+      ; "7065000000000000004000000040000000107069786900000000030808080000000c617631438120000000000013636f6c726e636c7800"
+      ; "01000d00068000000014697370650000000000000040000000400000000e706978690000000001080000000c6176314381001c00000000"
+      ; "38617578430000000075726e3a6d7065673a6d706567423a636963703a73797374656d733a617578696c696172793a616c706861000000"
+      ; "001e69706d61000000000000000200010401028304000204050687080000056d6d6f6f760000006c6d7668640000000000000000000000"
+      ; "00000003e80000082a00010000010000000000000000000000000100000000000000000000000000000001000000000000000000000000"
+      ; "00004000000000000000000000000000000000000000000000000000000000000003000002607472616b0000005c746b68640000000300"
+      ; "00000000000000000000010000000000001054000000000000000000000000000000000001000000000000000000000000000000010000"
+      ; "00000000000000000000000040000000004000000040000000000024656474730000001c656c737400000001000000010000082a000000"
+      ; "0000010000000001d86d646961000000206d64686400000000000000000000000000003e80000082a055c400000000002f68646c720000"
+      ; "000000000000706963740000000000000000000000005069637475726548616e646c657200000001816d696e6600000014766d68640000"
+      ; "000100000000000000000000002464696e660000001c6472656600000000000000010000000c75726c2000000001000001417374626c00"
+      ; "0000a573747364000000000000000100000095617630310000000000000001000000000000000000000000000000000040004000480000"
+      ; "004800000000000000010a414f4d20436f64696e670000000000000000000000000000000000000000000018ffff0000000c6176314381"
+      ; "20000000000013636f6c726e636c780001000d000680000000107061737000000001000000010000001063637374000000007c00000000"
+      ; "00002873747473000000000000000300000001000020800000000100004d8000000001000014a000000014737473730000000000000001"
+      ; "000000010000001c737473630000000000000001000000010000000100000001000000207374737a000000000000000000000003000000"
+      ; "390000002a000000280000001c7374636f000000000000000300000749000007a5000007ea000002997472616b0000005c746b68640000"
+      ; "00030000000000000000000000020000000000001054000000000000000000000001000000000001000000000000000000000000000000"
+      ; "01000000000000000000000000000040000000004000000040000000000024656474730000001c656c737400000001000000010000082a"
+      ; "000000000001000000000014747265660000000c6175786c00000001000001fd6d646961000000206d6468640000000000000000000000"
+      ; "0000003e80000082a055c400000000002f68646c720000000000000000617578760000000000000000000000005069637475726548616e"
+      ; "646c657200000001a66d696e6600000014766d68640000000100000000000000000000002464696e660000001c64726566000000000000"
+      ; "00010000000c75726c2000000001000001667374626c000000ca737473640000000000000001000000ba61763031000000000000000100"
+      ; "0000000000000000000000000000000040004000480000004800000000000000010a414f4d20436f64696e670000000000000000000000"
+      ; "000000000000000000000018ffff0000000c6176314381001c00000000107061737000000001000000010000001063637374000000007c"
+      ; "00000000000038617578690000000075726e3a6d7065673a6d706567423a636963703a73797374656d733a617578696c696172793a616c"
+      ; "706861000000002873747473000000000000000300000001000020800000000100004d8000000001000014a00000001473747373000000"
+      ; "0000000001000000010000001c737473630000000000000001000000010000000100000001000000207374737a00000000000000000000"
+      ; "0003000000230000001b000000160000001c7374636f000000000000000300000782000007cf00000812000000e76d6461740a0a200000"
+      ; "02afff9b5f2240322b100080800002000000b44c3a62772f48a46212b12ee2e7df596d1cb935d26f0e7d9a0021925b5b0f3bda7c0a0a00"
+      ; "000002afff9b5f2540321510008080000800800d24d416f3b4769332cc8c064f322830038080000046820000020000a0000a00e6f9269d"
+      ; "1b52d3487f2aec2da90abc0c3a7f588a8785363219300380800000468200000800a0000a452ef14bf9ea897fd2bc32263004c100020046"
+      ; "8200000200002000d3286fee4b721daa8ebf09069f490e8debe70d852df03032143004c10002004682000008002000d380c0edf0d0" ]) in
+    let executor, pump = Lui_resource.executor_queued () in
+    let images = Host_images.create ~executor
+      ~source:(fun _ -> Lui_resource_loaders.Bytes encoded) ~on_change:ignore () in
+    Fun.protect ~finally:(fun () -> Host_images.dispose images) (fun () ->
+      let store = Lui_store.create () in
+      let patch = batch (add 1 "timed.avif") in
+      Lui_store.apply_batch store patch;
+      Host_images.sync_batch images store patch;
+      let run_jobs () = ignore (pump ()); Host.drain () in
+      let tick now =
+        ignore (Host_images.tick images ~now ~visible:(fun _ -> true) ~on_frame:ignore);
+        run_jobs () in
+      run_jobs ();
+      let image = Option.get (Host_images.image_of images 1) in
+      let sample x y channel = Bytes.get_uint8 image.ipix ((y * image.iw + x) * 4 + channel) in
+      tick 0.;
+      tick 0.51;
+      check "AVIF holds the opaque red left half for its first declared delay"
+        (image.iw = 64 && image.ih = 64 && sample 16 16 0 > 245
+         && sample 16 16 3 = 255 && sample 48 16 3 = 0);
+      tick 0.53;
+      tick 1.76;
+      check "The longer second AVIF frame clears old pixels and premultiplies blue"
+        (sample 16 16 3 = 0 && sample 48 16 3 = 128
+         && sample 48 16 2 > 120 && sample 48 16 2 <= 128);
+      tick 1.78;
+      check "The third AVIF frame replaces the second canvas"
+        (sample 48 16 3 = 0 && sample 16 48 1 > 245 && sample 16 48 3 = 255);
+      tick 2.12;
+      check "AVIF restarts at its first frame for the second play" (sample 16 16 3 = 255);
+      List.iter tick [2.67; 3.93; 8.];
+      check "AVIF stays on the final frame after its second play"
+        (image.iversion = 6 && sample 16 16 3 = 0 && sample 16 48 1 > 245));
+    print_endline "native AVIF playback delay, alpha and loop count: OK"
+  end
+
 let animation_fixture () =
   (* A red canvas, a partial blue patch disposed to transparency, then
      a disjoint green patch. Frame delays are 150, 250 and 350 ms. *)
diff --git a/deps/ui/ocaml_host/ocaml_host_stubs.c b/deps/ui/ocaml_host/ocaml_host_stubs.c
index f846dffc8d..71c567a981 100644
--- a/deps/ui/ocaml_host/ocaml_host_stubs.c
+++ b/deps/ui/ocaml_host/ocaml_host_stubs.c
@@ -6942,17 +6942,23 @@ CAMLprim value logseq_native_webp_close(value animation_v) {
 }

 #if defined(__APPLE__)
-#define GifSource_val(v) (*(CGImageSourceRef *)Data_custom_val(v))
+typedef struct {
+  CGImageSourceRef source;
+  CFStringRef properties_key;
+  bool avif;
+} LogseqImageIOAnimation;

-static void logseq_free_gif_animation(value animation_v) {
-  CGImageSourceRef source = GifSource_val(animation_v);
-  if (source) CFRelease(source);
-  GifSource_val(animation_v) = NULL;
+#define ImageIOAnimation_val(v) ((LogseqImageIOAnimation *)Data_custom_val(v))
+
+static void logseq_free_imageio_animation(value animation_v) {
+  LogseqImageIOAnimation *animation = ImageIOAnimation_val(animation_v);
+  if (animation->source) CFRelease(animation->source);
+  animation->source = NULL;
 }

-static struct custom_operations logseq_gif_animation_ops = {
-  "logseq.gif.animation",
-  logseq_free_gif_animation,
+static struct custom_operations logseq_imageio_animation_ops = {
+  "logseq.imageio.animation",
+  logseq_free_imageio_animation,
   custom_compare_default,
   custom_hash_default,
   custom_serialize_default,
@@ -6961,11 +6967,15 @@ static struct custom_operations logseq_gif_animation_ops = {
   custom_fixed_length_default
 };

-static double logseq_gif_property(CFDictionaryRef properties, CFStringRef key,
-                                  double absent) {
-  CFDictionaryRef gif = properties ? CFDictionaryGetValue(properties, kCGImagePropertyGIFDictionary) : NULL;
-  if (!gif || CFGetTypeID(gif) != CFDictionaryGetTypeID()) return absent;
-  CFNumberRef number = CFDictionaryGetValue(gif, key);
+static CFDictionaryRef logseq_imageio_animation_properties(CFDictionaryRef properties,
+    CFStringRef key) {
+  CFDictionaryRef animation = properties ? CFDictionaryGetValue(properties, key) : NULL;
+  return animation && CFGetTypeID(animation) == CFDictionaryGetTypeID() ? animation : NULL;
+}
+
+static double logseq_imageio_number(CFDictionaryRef properties, CFStringRef key,
+    double absent) {
+  CFNumberRef number = properties ? CFDictionaryGetValue(properties, key) : NULL;
   double value;
   return number && CFGetTypeID(number) == CFNumberGetTypeID()
     && CFNumberGetValue(number, kCFNumberDoubleType, &value) && isfinite(value)
@@ -6973,13 +6983,24 @@ static double logseq_gif_property(CFDictionaryRef properties, CFStringRef key,
 }
 #endif

-CAMLprim value logseq_native_gif_open(value encoded_v) {
-  CAMLparam1(encoded_v);
+CAMLprim value logseq_native_imageio_animation_open(value encoded_v, value avif_v) {
+  CAMLparam2(encoded_v, avif_v);
 #if defined(__APPLE__)
   CAMLlocal2(animation_v, result_v);
+  bool avif = Bool_val(avif_v);
+  CFStringRef properties_key = kCGImagePropertyGIFDictionary;
+  if (avif) {
+    if (__builtin_available(macOS 13.0, *))
+      properties_key = kCGImagePropertyAVISDictionary;
+    else
+      CAMLreturn(Val_none);
+  }
   size_t length = caml_string_length(encoded_v);
-  animation_v = caml_alloc_custom_mem(&logseq_gif_animation_ops, sizeof(CGImageSourceRef), length);
-  GifSource_val(animation_v) = NULL;
+  animation_v = caml_alloc_custom_mem(&logseq_imageio_animation_ops,
+    sizeof(LogseqImageIOAnimation), length);
+  *ImageIOAnimation_val(animation_v) = (LogseqImageIOAnimation){
+    .properties_key = properties_key, .avif = avif,
+  };
   CFDataRef data = CFDataCreate(NULL, (const UInt8 *)Bytes_val(encoded_v), length);
   if (!data) caml_raise_out_of_memory();
   caml_enter_blocking_section();
@@ -6987,55 +7008,72 @@ CAMLprim value logseq_native_gif_open(value encoded_v) {
   CFRelease(data);
   size_t frames = source ? CGImageSourceGetCount(source) : 0;
   double plays = 1;
+  double width = 0, height = 0;
   bool complete = true;
   if (frames > 1) {
     complete = CGImageSourceGetStatus(source) == kCGImageStatusComplete;
     if (complete) {
       CFDictionaryRef properties = CGImageSourceCopyProperties(source, NULL);
+      CFDictionaryRef animation = logseq_imageio_animation_properties(properties, properties_key);
       /* ImageIO reports total plays, with zero meaning unlimited. */
-      plays = logseq_gif_property(properties, kCGImagePropertyGIFLoopCount, 1);
+      if (avif) {
+        /* The SDK declares the AVIS dictionary but not its member keys. */
+        plays = logseq_imageio_number(animation, CFSTR("LoopCount"), -1);
+        width = logseq_imageio_number(animation, CFSTR("CanvasPixelWidth"), 0);
+        height = logseq_imageio_number(animation, CFSTR("CanvasPixelHeight"), 0);
+      } else
+        plays = logseq_imageio_number(animation, kCGImagePropertyGIFLoopCount, 1);
       if (properties) CFRelease(properties);
     }
   }
   caml_leave_blocking_section();
-  GifSource_val(animation_v) = source;
-  if (frames <= 1) {
-    logseq_free_gif_animation(animation_v);
+  ImageIOAnimation_val(animation_v)->source = source;
+  if (frames <= 1 || (avif && (width < 1 || height < 1 || width > INT_MAX || height > INT_MAX))) {
+    logseq_free_imageio_animation(animation_v);
     CAMLreturn(Val_none);
   }
   if (!complete || frames > Max_long || plays < 0 || plays > 65536) {
-    logseq_free_gif_animation(animation_v);
-    caml_failwith("Cannot open animated GIF");
+    logseq_free_imageio_animation(animation_v);
+    caml_failwith(avif ? "Cannot open animated AVIF" : "Cannot open animated GIF");
   }
-  result_v = caml_alloc_tuple(3);
+  result_v = caml_alloc_tuple(5);
   Store_field(result_v, 0, animation_v);
   Store_field(result_v, 1, Val_long(frames));
   Store_field(result_v, 2, Val_long((int)plays));
+  Store_field(result_v, 3, Val_long((int)width));
+  Store_field(result_v, 4, Val_long((int)height));
   CAMLreturn(caml_alloc_some(result_v));
 #else
   CAMLreturn(Val_none);
 #endif
 }

-CAMLprim value logseq_native_gif_frame(value animation_v, value index_v,
-                                     value width_v, value height_v) {
+CAMLprim value logseq_native_imageio_animation_frame(value animation_v, value index_v,
+    value width_v, value height_v) {
   CAMLparam4(animation_v, index_v, width_v, height_v);
 #if defined(__APPLE__)
   CAMLlocal3(result_v, pixels_v, delay_v);
-  CGImageSourceRef source = GifSource_val(animation_v);
-  if (!source) caml_invalid_argument("Animated GIF decoder is closed");
+  const LogseqImageIOAnimation animation = *ImageIOAnimation_val(animation_v);
+  CGImageSourceRef source = animation.source;
+  if (!source) caml_invalid_argument("ImageIO animation decoder is closed");
   size_t index = Long_val(index_v), width = Long_val(width_v), height = Long_val(height_v);
   caml_enter_blocking_section();
   CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, index, NULL);
-  double delay = logseq_gif_property(properties, kCGImagePropertyGIFUnclampedDelayTime,
-    logseq_gif_property(properties, kCGImagePropertyGIFDelayTime, 0));
+  CFDictionaryRef frame = logseq_imageio_animation_properties(properties, animation.properties_key);
+  CFStringRef delay_key = animation.avif ? CFSTR("DelayTime") : kCGImagePropertyGIFDelayTime;
+  CFStringRef unclamped_key = animation.avif
+    ? CFSTR("UnclampedDelayTime") : kCGImagePropertyGIFUnclampedDelayTime;
+  double delay = logseq_imageio_number(frame, unclamped_key,
+    logseq_imageio_number(frame, delay_key, animation.avif ? -1 : 0));
   if (properties) CFRelease(properties);
   CFDictionaryRef options = CFDictionaryCreate(NULL,
     (const void *[]){kCGImageSourceShouldCache}, (const void *[]){kCFBooleanFalse}, 1,
     &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
-  CGImageRef image = options ? CGImageSourceCreateImageAtIndex(source, index, options) : NULL;
+  CGImageRef image = options && (!animation.avif || delay >= 0)
+    ? CGImageSourceCreateImageAtIndex(source, index, options) : NULL;
   if (options) CFRelease(options);
-  /* ImageIO decodes partial GIF frames onto the full logical canvas. */
+  /* ImageIO composites GIF patches and decodes AVIF color and alpha tracks
+     into full frames. Copy the complete canvas, including transparent pixels. */
   CGContextRef context = image && CGImageGetWidth(image) == width && CGImageGetHeight(image) == height
     ? logseq_srgb_bitmap(width, height) : NULL;
   if (context) {
@@ -7044,7 +7082,8 @@ CAMLprim value logseq_native_gif_frame(value animation_v, value index_v,
   }
   if (image) CGImageRelease(image);
   caml_leave_blocking_section();
-  if (!context) caml_failwith("Cannot decode animated GIF frame");
+  if (!context) caml_failwith(animation.avif
+    ? "Cannot decode animated AVIF frame" : "Cannot decode animated GIF frame");
   pixels_v = caml_alloc_initialized_string(width * height * 4, CGBitmapContextGetData(context));
   CGContextRelease(context);
   delay_v = caml_copy_double(delay);
@@ -7053,13 +7092,13 @@ CAMLprim value logseq_native_gif_frame(value animation_v, value index_v,
   Store_field(result_v, 1, delay_v);
   CAMLreturn(result_v);
 #else
-  caml_failwith("Animated GIF is not supported on this host");
+  caml_failwith("ImageIO animation is not supported on this host");
 #endif
 }

-CAMLprim value logseq_native_gif_close(value animation_v) {
+CAMLprim value logseq_native_imageio_animation_close(value animation_v) {
 #if defined(__APPLE__)
-  logseq_free_gif_animation(animation_v);
+  logseq_free_imageio_animation(animation_v);
 #else
   (void)animation_v;
 #endif
~~~

### `predecode.swift`

~~~swift
import Foundation
import ImageIO
import QuartzCore
import VideoToolbox

final class Measurements: @unchecked Sendable {
  private let lock = NSLock()
  private var completions: [Int: Double] = [:]
  func record(index: Int, ready: Double, elapsed: Double, bitmap: CGContext) {
    lock.lock()
    defer { lock.unlock() }
    completions[index] = ready
    let sample = bitmap.data!.assumingMemoryBound(to: UInt8.self)
    print("frame=\(index) ready=\(String(format: "%.3f", ready))s decode=\(String(format: "%.3f", elapsed))s rgba=\(sample[0]),\(sample[1]),\(sample[2]),\(sample[3])")
    fflush(stdout)
  }
  func readiness() -> [Int: Double] { completions }
}

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let workers = Int(CommandLine.arguments[2])!
let passes = Int(CommandLine.arguments[3])!
let data = try Data(contentsOf: input)
let source = CGImageSourceCreateWithData(data as CFData, nil)!
let count = CGImageSourceGetCount(source)
let global = CGImageSourceCopyProperties(source, nil)! as NSDictionary
let avis = global["{AVIS}"] as! NSDictionary
let frames = avis["FrameInfo"] as! [NSDictionary]
let delays = frames.map { ($0["DelayTime"] as! NSNumber).doubleValue }
let width = (avis["CanvasPixelWidth"] as! NSNumber).intValue
let height = (avis["CanvasPixelHeight"] as! NSNumber).intValue
print("file=\(input.lastPathComponent) workers=\(workers) frames=\(count) delays=\(delays) full_RGBA_bytes=\(count * width * height * 4) AV1_hardware=\(VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))")
fflush(stdout)

let start = CACurrentMediaTime()
let times = Measurements()
DispatchQueue.concurrentPerform(iterations: workers) { worker in
  let localSource = CGImageSourceCreateWithData(data as CFData, nil)!
  let options = [kCGImageSourceShouldCache: false] as CFDictionary
  for index in stride(from: worker, to: count * passes, by: workers) {
    let before = CACurrentMediaTime()
    let frame = CGImageSourceCreateImageAtIndex(localSource, index % count, options)!
    let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    canvas.setBlendMode(.copy)
    canvas.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
    let done = CACurrentMediaTime()
    times.record(index: index, ready: done - start, elapsed: done - before, bitmap: canvas)
  }
}

let ready = times.readiness()
let first = ready[0]!
let preload = (0..<count).map { ready[$0]! }.max()!
var deadline = first
var missed = 0
var worst = 0.0
for i in 1..<(count * passes) {
  deadline += delays[(i - 1) % count]
  let late = max(0, ready[i]! - deadline)
  if late > 0.02 { missed += 1 }
  worst = max(worst, late)
}
print("first=\(String(format: "%.3f", first))s all_first_pass_buffered=\(String(format: "%.3f", preload))s immediate_play_missed=\(missed)/\(count * passes - 1) worst_late=\(String(format: "%.3f", worst))s")
~~~

### `imageio-variants.swift`

~~~swift
import Foundation
import ImageIO
import QuartzCore

let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])) as CFData
let mode = CommandLine.arguments[2]
var options: [String: Any] = [kCGImageSourceShouldCache as String: true]
if mode.contains("immediate") {
  options[kCGImageSourceShouldCacheImmediately as String] = true
}
if mode.contains("hw-off") {
  // Diagnostic only. This key is absent from the public SDK.
  options["kCGImageSourceUseHardwareAcceleration"] = false
}
if mode.contains("webkit-keys") {
  // Diagnostic only. These options are absent from the public SDK.
  options["kCGImageSourceShouldPreferRGB32"] = true
  options["kCGImageSourceSkipMetadata"] = true
}
let source: CGImageSource
if mode.contains("incremental") {
  source = CGImageSourceCreateIncremental(options as CFDictionary)
  CGImageSourceUpdateData(source, bytes, true)
} else {
  source = CGImageSourceCreateWithData(bytes, options as CFDictionary)!
}
let count = CGImageSourceGetCount(source)
for idx in 0..<count {
  let start = CACurrentMediaTime()
  let image = CGImageSourceCreateImageAtIndex(source, idx, options as CFDictionary)!
  let afterImage = CACurrentMediaTime()
  if mode.contains("provider") {
    let bitmap = image.dataProvider!.data!
    print(mode, idx, "handle", afterImage - start, "provider", CACurrentMediaTime() - afterImage,
      "bytes", CFDataGetLength(bitmap))
  } else {
    let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    print(mode, idx, "handle", afterImage - start, "draw", CACurrentMediaTime() - afterImage)
  }
  fflush(stdout)
}
~~~

### `webk-avif.swift`

~~~swift
import AppKit
import WebKit
import QuartzCore

final class App: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
  var window: NSWindow!
  var view: WKWebView!
  var started = 0.0
  var last = ""
  func applicationDidFinishLaunching(_ notification: Notification) {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(self, name: "sample")
    view = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
    view.underPageBackgroundColor = .clear
    window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable],
      backing: .buffered, defer: false)
    window.title = "Isolated AVIF playback probe"
    window.contentView = view
    window.center()
    if CommandLine.arguments.count < 3 {
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    let bytes = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    view.loadHTMLString("""
      <style>body { margin: 0; background: transparent; }</style>
      <img width="192" height="128" id="asset">
      <script>
      const img = document.querySelector('#asset');
      const start = performance.now();
      const send = (name, value) => webkit.messageHandlers.sample.postMessage([name, performance.now() - start, value].join(' '));
      img.onerror = () => send('error', img.naturalWidth);
      img.onload = () => send('loaded', img.naturalWidth + ' ImageDecoder=' + typeof ImageDecoder);
      img.src = 'data:image/avif;base64,\(bytes.base64EncodedString())';
      </script>
    """, baseURL: nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 28) { NSApp.terminate(nil) }
  }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    print(message.body)
    fflush(stdout)
    if let value = message.body as? String, value.hasPrefix("loaded ") {
      started = CACurrentMediaTime()
      sample()
    }
  }
  func sample() {
    let cfg = WKSnapshotConfiguration()
    cfg.rect = NSRect(x: 0, y: 0, width: 192, height: 128)
    view.takeSnapshot(with: cfg) { [self] image, error in
      if let data = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) {
        var red = 0, green = 0, blue = 0, translucentBlue = 0
        for y in stride(from: 2, to: bitmap.pixelsHigh, by: 8) {
          for x in stride(from: 2, to: bitmap.pixelsWide, by: 8) {
            let rgb = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
            if rgb.redComponent > 0.7 && rgb.greenComponent < 0.4 && rgb.blueComponent < 0.4 { red += 1 }
            if rgb.greenComponent > 0.7 && rgb.redComponent < 0.4 && rgb.blueComponent < 0.4 { green += 1 }
            if rgb.blueComponent > 0.7 && rgb.redComponent < 0.4 && rgb.greenComponent < 0.4 { blue += 1 }
            if rgb.blueComponent > 0.8 && rgb.redComponent > 0.35 && rgb.redComponent < 0.7
               && rgb.greenComponent > 0.35 && rgb.greenComponent < 0.7 { translucentBlue += 1 }
          }
        }
        let corner = bitmap.colorAt(x: bitmap.pixelsWide - 4, y: 2)!
        let colors = "\(red > 10),\(green > 10),\(blue > 10),\(translucentBlue > 10) sampleAlpha=\(corner.alphaComponent)"
        if colors != last {
          last = colors
          print("pixels", CACurrentMediaTime() - started, colors)
          fflush(stdout)
        }
      }
      if CACurrentMediaTime() - started < 18 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.sample() }
      } else {
        NSApp.terminate(nil)
      }
    }
  }
}
let app = App()
NSApp = NSApplication.shared
NSApp.setActivationPolicy(.regular)
NSApp.delegate = app
NSApp.run()
~~~

### `avasset.swift`

~~~swift
import Foundation
import AVFoundation
import QuartzCore
import VideoToolbox

@main struct Probe {
  static func main() async {
    print("AV1 hardware", VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))
    let source = URL(fileURLWithPath: CommandLine.arguments[1])
    for hint: String? in [nil, "video/mp4"] {
      let asset = AVURLAsset(url: source, options: hint.map { [AVURLAssetOverrideMIMETypeKey: $0] })
      let start = CACurrentMediaTime()
      do {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        print("hint", hint as Any, "tracks", tracks.count)
        guard let video = tracks.first else { continue }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        guard reader.canAdd(output) else { print("cannot add track"); continue }
        reader.add(output)
        guard reader.startReading() else { print("cannot start", reader.error as Any); continue }
        while let sample = output.copyNextSampleBuffer() {
          print("pts", CMSampleBufferGetPresentationTimeStamp(sample).seconds,
            "duration", CMSampleBufferGetDuration(sample).seconds,
            "ready", CACurrentMediaTime() - start)
        }
        print("end", reader.status.rawValue, reader.error as Any)
      } catch {
        print("hint", hint as Any, "error", error)
      }
    }
  }
}
~~~

### `avif-videotoolbox.swift`

~~~swift
import Foundation
import CoreMedia
import QuartzCore
import VideoToolbox

struct Track: Decodable {
  struct Packet: Decodable {
    var data: Data
    var timestamp: Int64
    var duration: Int64
  }
  var name: String
  var width: Int32
  var height: Int32
  var timescale: Int32
  var format: Data
  var packets: [Packet]
}

let tracks = try JSONDecoder().decode([Track].self,
  from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
print("AV1 hardware support:", VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))

for track in tracks {
  for hardware in [false, true] {
    let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: hardware] as CFDictionary
    let ext = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:
                ["av1C": track.format as CFData]] as CFDictionary
    var format: CMVideoFormatDescription?
    let formatStatus = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
      codecType: kCMVideoCodecType_AV1, width: track.width, height: track.height,
      extensions: ext, formatDescriptionOut: &format)
    print(track.name, "requireHardware=\(hardware)", "format=\(formatStatus)")
    guard let format else { continue }
    var session: VTDecompressionSession?
    var record = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: { _, _, status, _, image, pts, _ in
        if let image {
          print("output", pts.seconds, status, CVPixelBufferGetWidth(image),
            CVPixelBufferGetHeight(image), CVPixelBufferGetPixelFormatType(image))
        } else {
          print("output", pts.seconds, status, "no frame")
        }
      }, decompressionOutputRefCon: nil)
    let start = CACurrentMediaTime()
    let openStatus = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
      formatDescription: format, decoderSpecification: spec,
      imageBufferAttributes: nil, outputCallback: &record, decompressionSessionOut: &session)
    print("session", openStatus, "elapsed", CACurrentMediaTime() - start)
    guard let session else { continue }

    for packet in track.packets {
      var block: CMBlockBuffer?
      let bufferStatus = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
        memoryBlock: nil, blockLength: packet.data.count, blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil, offsetToData: 0, dataLength: packet.data.count,
        flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
      guard let block, bufferStatus == noErr else { fatalError("block \(bufferStatus)") }
      let copyStatus = packet.data.withUnsafeBytes { bytes in
        CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
          offsetIntoDestination: 0, dataLength: bytes.count)
      }
      guard copyStatus == noErr else { fatalError("copy \(copyStatus)") }
      var timing = CMSampleTimingInfo(
        duration: CMTime(value: packet.duration, timescale: track.timescale),
        presentationTimeStamp: CMTime(value: packet.timestamp, timescale: track.timescale),
        decodeTimeStamp: .invalid)
      var sample: CMSampleBuffer?
      var size = packet.data.count
      let sampleStatus = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
        dataBuffer: block, formatDescription: format, sampleCount: 1,
        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
      guard let sample, sampleStatus == noErr else { fatalError("sample \(sampleStatus)") }
      var info: VTDecodeInfoFlags = []
      let decodeStart = CACurrentMediaTime()
      let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
        flags: [], frameRefcon: nil, infoFlagsOut: &info)
      print("decode", timing.presentationTimeStamp.seconds, status, "elapsed",
        CACurrentMediaTime() - decodeStart)
    }
    print("finish", VTDecompressionSessionFinishDelayedFrames(session), "wait",
      VTDecompressionSessionWaitForAsynchronousFrames(session))
    VTDecompressionSessionInvalidate(session)
  }
}
~~~

### `videotoolbox-samples.py`

~~~python
import base64
import json
from pathlib import Path
import subprocess


def as_base64(data):
    return base64.b64encode(data).decode("ascii")


def track(path, index):
    data = path.read_bytes()
    result = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", str(index), "-show_data",
        "-show_entries", "stream=extradata,width,height,time_base:packet=pos,size,pts,duration",
        "-of", "json", str(path),
    ]))
    stream, = result["streams"]
    numerator, denominator = stream["time_base"].split("/")
    assert numerator == "1"
    av1c = bytes.fromhex("".join(
        line.split(": ", 1)[1].split("  ", 1)[0]
        for line in stream["extradata"].splitlines() if line
    ))
    packets = []
    for packet in result["packets"]:
        start = int(packet["pos"])
        end = start + int(packet["size"])
        packets.append(dict(data=as_base64(data[start:end]), timestamp=int(packet["pts"]),
                            duration=int(packet["duration"])))
    return dict(name=f"{path}:{index}", width=stream["width"], height=stream["height"],
                timescale=int(denominator), format=as_base64(av1c), packets=packets)


print(json.dumps([
    track(Path("alpha-two-plays.avif"), 2),
    track(Path("alpha-two-plays.avif"), 3),
    track(Path("budget-2048.avif"), 1),
]))
~~~

### `alpha-two-plays.avif`

~~~text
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
~~~

### `red-blue.avif`

~~~text
AAAALGZ0eXBhdmlzAAAAAGF2aXNhdmlmbXNmMWlzbzhtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAA
AAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAA
AAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAA/UAAAAoAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIA
AAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAADAAAAAgAAAABBw
aXhpAAAAAAMICAgAAAAMYXYxQ4EADAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAA
AQABBAECgwQAAALIbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAE4gAAQAAAQAAAAAAAAAA
AAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAgAAAlR0cmFrAAAAaHRraGQBAAADAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAf///
//////8AAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAA
AMAAAACAAAAAAAAkZWR0cwAAABxlbHN0AAAAAQAAAAEAABOIAAAAAAABAAAAAAHAbWRpYQAAACBt
ZGhkAAAAAAAAAAAAAAAAAABAAAABQABVxAAAAAAAL2hkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAA
AABQaWN0dXJlSGFuZGxlcgAAAAFpbWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAc
ZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABKXN0YmwAAACMc3RzZAAAAAAAAAABAAAAfGF2MDEA
AAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAwACAAEgAAABIAAAAAAAAAAEWTGF2YzYzLjEuMTAyIGxp
YnN2dGF2MQAAAAAAAAAAAAAY//8AAAAMYXYxQ4EADAAAAAAKZmllbAEAAAAAEGNjc3QAAAAAfAAA
AAAAABhzdHRzAAAAAAAAAAEAAAAFAABAAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAEXNkdHAAAAAA
IBgQGBAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAUAAAABAAAAKHN0c3oAAAAAAAAAAAAAAAUAAAAo
AAAAawAAAAMAAAAUAAAAAwAAABRzdGNvAAAAAAAAAAEAAAP1AAAAtW1kYXQKCwIAAAUdr/+JXyAI
MhkQAIwggUUIIEAAAAMlAqtafwyeZCjiiYbAMkAoBABAAAARIwAccMMIAAQAF3V7OHNVLLOR93Jo
e5XDTvQC+si0Oi+b6HNAV/DxsK51flbv/dnU/l0Oh0pQ1egcMhMoAgIAACSRIwAAAEAAYACf4H2A
MhIwAwAAASQiRgAAAIAAwACcfCAaAcgyEjAGABJISSJGAAAAgADAAKjqMBoBmA==
~~~

### `red-blue.heics`

~~~text
AAAANGZ0eXBtc2YxAAAAAG1pZjFNaUhCbXNmMU1pUHJoZWljaGV2Y2lzbzhtaWFmTWlBbgAAAYtt
ZXRhAAAAAAAAACFoZGxyAAAAAAAAAABwaWN0AAAAAAAAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYA
AAAAAAAAAQAAAAx1cmwgAAAAAQAAAA5waXRtAAAAAAABAAAAI2lpbmYAAAAAAAEAAAAVaW5mZQIA
AAAAAQAAaHZjMQAAAADraXBycAAAAMppcGNvAAAAE2NvbHJuY2x4AAIAAgAGgAAAAAxjbGxpAMsA
QAAAABRpc3BlAAAAAAAAAGAAAABAAAAACWlyb3QAAAAAEHBpeGkAAAAAAwgICAAAAHZodmNDAQFg
AAAAsAAAAAAAHvAA/P34+AAACwOgAAEAGEABDAH//wFgAAADALAAAAMAAAMAHhcCQKEAAQAoQgEB
AWAAAAMAsAAAAwAAAwAeoBQgQcEPiBe5FkUv/Ln8T+puBAQMAaIAAQAIRAHAYXGimyAAAAAZaXBt
YQAAAAAAAAABAAEGgQIDBYaEAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAAc8AAABzAAAAAW1kYXQA
AAAAAAAAgwAAADtOAQUyR1ZK3FxMQz+U78URPNFDqAEAAAMAAwMAAAMAAQIAAIcACwAAAwAAAwAA
DiQMA4kkAQ3/////gAAAADAoAa+i/kczf/m1N/+bc5D5bEsZ/aXkv+yHyOpdL+7f/P5qG7FAPm3G
CDSlvjwnBGAAAAABbWRhdAAAAAAAAAgLAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
ABICAdABrGhKcuRAWphUAAADA20AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
JQIB0AIVWNCUWcDLtz//6h/3/57f//29GzWY/LC6oBwcv9m4DIIAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAl
AgHQAxXY0JRZwMu3P//qH/f/nt///b0bNZj8sLqgHBy/2bgMggAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEkC
AdAEFJdGoDoB0kovoM/H/8t9gp3/85T6E9/+ex//6ukwg1/vSoP+SZ1QnuAIo7/89j9/suw2Pn83
gF/dvnaDPmv5n6wRgfqAAAADlG1vb3YAAABsbXZoZAAAAADnNJZ+5zSWfgAAAlgAAAu4AAEAAAEA
AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAIAAAMgdHJhawAAAFx0a2hkAAAAB+c0ln7nNJZ+AAAAAQAAAAAAAAu4
AAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAABgAAAA
QAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAALuAAAAAAAAQAAAAACmG1kaWEAAAAgbWRoZAAA
AADnNJZ+5zSWfgAAA+gAABOIVcQAAAAAADNoZGxyAAAAAAAAAABwaWN0AAAAAAAAAAAAAAAAQ29y
ZSBNZWRpYSBQaWN0dXJlAAAAAj1taW5mAAAAFHZtaGQAAAABAAAAAAAAAAAAAAAkZGluZgAAABxk
cmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAH9c3RibAAAARNzdHNkAAAAAAAAAAEAAAEDaHZjMQAA
AAAAAAABAAAAAAAAAAAAAAAAAAAAAABgAEAASAAAAEgAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAABj//wAAAHZodmNDAQFgAAAAsAAAAAAAHvAA/P34+AAACwOgAAEAGEAB
DAH//wFgAAADALAAAAMAAAMAHhcCQKEAAQAoQgEBAWAAAAMAsAAAAwAAAwAeoBQgQcEPiBe5FkUv
/Ln8T+puBAQMAaIAAQAIRAHAYXGimyAAAAAQY2NzdAAAAACEAAAAAAAAE2NvbHJuY2x4AAIAAgAG
gAAAAApmaWVsAQAAAAAKY2hybQAAAAAAGXNncGQBAAAAc3luYwAAAAEAAAABFAAAACRzYmdwAAAA
AHN5bmMAAAACAAAAAQAAAAEAAAAEAAAAAAAAABhzdHRzAAAAAAAAAAEAAAAFAAAD6AAAABRzdHNz
AAAAAAAAAAEAAAABAAAAEXNkdHAAAAAAIBgYGBgAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAEAAAAB
AAAAKHN0c3oAAAAAAAAAAAAAAAUAAABzAAAAFgAAACkAAAApAAAATQAAACRzdGNvAAAAAAAAAAUA
AAHPAAAEAAAABgAAAAgAAAAKAA==
~~~

### `budget-2048.avif`

~~~text
AAAALGZ0eXBhdmlzAAAAAGF2aWZhdmlzbXNmMWlzbzhtaWYxbWlhZk1BMUIAAADrbWV0YQAAAAAA
AAAhaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAAB5pbG9jAAAA
AEQAAAEAAQAAAAEAAAPtAAAA1AAAAChpaW5mAAAAAAABAAAAGmluZmUCAAAAAAEAAGF2MDFDb2xv
cgAAAABqaXBycAAAAEtpcGNvAAAAFGlzcGUAAAAAAAAIAAAACAAAAAAQcGl4aQAAAAADCAgIAAAA
DGF2MUOBDAwAAAAAE2NvbHJuY2x4AAEADQAGgAAAABdpcG1hAAAAAAAAAAEAAQQBAoMEAAACzm1v
b3YAAAB4bXZoZAEAAAAAAAAA5zSy5wAAAADnNLLnAAAD6P//////////AAEAAAEAAAAAAAAAAAAA
AAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAEAAAJOdHJhawAAAGh0a2hkAQAAAQAAAADnNLLnAAAAAOc0sucAAAABAAAAAP//////
////AAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAgA
AAAIAAAAAAAALGVkdHMAAAAkZWxzdAEAAAEAAAABAAAAAAAAB9AAAAAAAAAAAAABAAAAAAGybWRp
YQAAACxtZGhkAQAAAAAAAADnNLLnAAAAAOc0sucAAAPoAAAAAAAAB9BVxAAAAAAAIWhkbHIAAAAA
AAAAAHBpY3QAAAAAAAAAAAAAAAAAAAABXW1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5m
AAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAR1zdGJsAAAAlXN0c2QAAAAAAAAAAQAAAIVh
djAxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAACAAIAABIAAAASAAAAAAAAAABCkFPTSBDb2RpbmcA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAADGF2MUOBDAwAAAAAE2NvbHJuY2x4AAEADQAGgAAA
ABBjY3N0AAAAAHwAAAAAAAAgc3R0cwAAAAAAAAACAAAAAQAAAyAAAAABAAAEsAAAABxzdHNjAAAA
AAAAAAEAAAABAAAAAgAAAAEAAAAcc3RzegAAAAAAAAAAAAAAAgAAANQAAADVAAAAFHN0Y28AAAAA
AAAAAQAAA+0AAAAUc3RzcwAAAAAAAAABAAAAAQAAAbFtZGF0EgAKCwAAAGKr///3K+QhMsIBEADo
DIAAAJAAIAAVDHVZA9jSHAHGD1LK52zgE6icGuDDyRUMdVkD2NIcAcYPUsrnbOATqJwa4MPJFQx1
WQPY0hwBxg9Syuds4BOonBrgw8kVDHVZA9jSHAHGD1LK52zgE6icGuDDyRUMdVkD2NIcAcYPUsrn
bOATqJwa4MPJFQx1WQPY0hwBxg9Syuds4BOonBrgw8kVDHVZA9jSHAHGD1LK52zgE6icGuDDyQx1
WQPY0hwBxg9Syuds4BOonBrgw8kSADLQATADwIAAAHugMgAAAkAAoAAAFgB0+vcKTRM+32I6ldQ7
L8HWD3QJzLTpFgB0+vcKTRM+32I6ldQ7L8HWD3QJzLTpFgB0+vcKTRM+32I6ldQ7L8HWD3QJzLTp
FgB0+vcKTRM+32I6ldQ7L8HWD3QJzLTpFgB0+vcKTRM+32I6ldQ7L8HWD3QJzLTpFgB0+vcKTRM+
32I6ldQ7L8HWD3QJzLTpFgB0+vcKTRM+32I6ldQ7L8HWD3QJzLTpAHT69wpNEz7fYjqV1DsvwdYP
dAnMtOk=
~~~
