let failures=ref 0
let check message value =
  if not value then (incr failures;Printf.eprintf "FAIL: %s\n%!" message)

let await ?(timeout=4.) promise =
  let result=ref None in
  ignore (Js.Promise.catch (fun error -> result:=Some (Error error);Js.Promise.resolve ())
    (Js.Promise.then_ (fun value -> result:=Some (Ok value);Js.Promise.resolve ()) promise));
  let deadline=Unix.gettimeofday ()+.timeout in
  while !result=None && Unix.gettimeofday ()<deadline do Host.drain ();Thread.delay 0.001 done;
  match !result with Some value -> value | None -> failwith "Native Fetch completion timed out"

let with_server ?(requests=1) respond run =
  let socket=Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback,0));Unix.listen socket 4;
  let port=match Unix.getsockname socket with Unix.ADDR_INET (_,port) -> port | _ -> assert false in
  let received=ref [] and error=ref None in
  let worker=Thread.create (fun () ->
    try for _=1 to requests do
      let readable,_,_=Unix.select [socket] [] [] 2. in
      if readable=[] then failwith "Native Fetch did not connect";
      let connection,_=Unix.accept ~cloexec:true socket in
      let input=Unix.in_channel_of_descr connection and output=Unix.out_channel_of_descr connection in
      Fun.protect ~finally:(fun () -> close_out_noerr output;close_in_noerr input) (fun () ->
        let request=String.trim (input_line input) in
        let rec headers collected =
          let line=String.trim (input_line input) in
          if line="" then List.rev collected else
          let colon=String.index line ':' in
          headers ((String.lowercase_ascii (String.sub line 0 colon),
            String.trim (String.sub line (colon+1) (String.length line-colon-1)))::collected) in
        let headers=headers [] in
        let length=match List.assoc_opt "content-length" headers with None -> 0 | Some value -> int_of_string value in
        let body=really_input_string input length in
        received:=(request,headers,body)::!received;
        let status,extra,response=respond request headers body in
        Printf.fprintf output "HTTP/1.1 %d Test\r\nConnection: close\r\nContent-Length: %d\r\n%s\r\n%s"
          status (String.length response) extra response;
        flush output)
    done with failure -> error:=Some failure) () in
  let value=Fun.protect ~finally:(fun () -> Thread.join worker;Unix.close socket)
    (fun () -> run ("http://127.0.0.1:" ^ string_of_int port)) in
  check "Native Fetch reaches the real server" (!error=None);
  value,List.rev !received

let test_publish_linear_png () =
  (* Deflated linear RGB ICC profile. These source samples all round to zero
     at eight bits, but the sRGB transfer function distinguishes them. *)
  let profile = Transit.base64_decode
      "eJx1kT9IQlEUxj9TMVKowKGhQaKiQUEqyKGGdBBCwqygouV5fWrw3uvx3pNwbmkMWluK5qhRGmx0D2qJ\
       2qMhCFpCbt/NSIk8l3vPj4/z3T/nAgMpQ5huIAmYlucUsunY1vZOLPSCCHwIYgIJTbj2cj6fQ9/4uGct\
       4y6h9upf92+ES7orAN8geV7YjkdeJOcOPFvxETkqqlqJfEqOO7wguaX0YocfFVc6/KbY2ShkgIEAeaTS\
       w8UeFlXHJEfJk6ZREz/3US+J6NbmOvMY5zgKyCKNGIqoYQ8GPCSYrT6e5LdnFft0CK426nBYX0GVzjjV\
       GlzozGXqOoeBuur531665bnZzu6RNBB8kvJ9CgidAO1jKT/PpGyfA36+/dbq+g+fgaWmlPKmq82kgNEw\
       0Gp0tZUmcL0ADDVszdF+f4Nnd/rC8Kvlkv1ZewUyD8DVBTBdBoZ3vwBQ/GTO" in
  let png = Buffer.create 512 in
  Buffer.add_string png "\x89PNG\r\n\x1a\n";
  Host_png.chunk png "IHDR" (Bytes.of_string "\000\000\000\003\000\000\000\002\016\006\000\000\000");
  Host_png.chunk png "iCCP" (Bytes.of_string ("Linear RGB\000\000" ^ profile));
  let pixels = Bytes.make 50 '\000' in
  let write_row row alpha values =
    List.iteri (fun x value ->
      let offset = row * 25 + 1 + x * 8 in
      for channel = 0 to 2 do
        Bytes.set_uint16_be pixels (offset + channel * 2) value
      done;
      Bytes.set_uint16_be pixels (offset + 6) alpha) values
  in
  write_row 0 65535 [0; 64; 128];
  write_row 1 32768 [65535; 0; 65535];
  Host_png.chunk png "IDAT" (Bytes.of_string (Host_png.deflate_stored pixels));
  Host_png.chunk png "IEND" Bytes.empty;
  let encoded = Host_image.publish_variant ~mime:"image/png" ~size:1024
      (Buffer.to_bytes png) |> Option.get in
  let image = Result.fold ~ok:Fun.id ~error:failwith (Host_image.decode encoded) in
  check "Published 16-bit linear PNG preserves sRGB shadow detail"
    (List.for_all (fun (index, expected) ->
       abs (Bytes.get_uint8 image.Lui_scene.ipix index - expected) <= 1)
       [0, 0; 4, 3; 8, 6]);
  check "Published 16-bit linear PNG preserves the second row and its alpha"
    (image.Lui_scene.iw = 3 && image.ih = 2 &&
     List.for_all (fun (index, expected) -> Bytes.get_uint8 image.ipix index = expected)
       [12, 128; 15, 128; 16, 0; 19, 128; 20, 128; 23, 128])

let test_publish_image_uploads () =
  Asset_store.install_image_variant_encoder Host_image.publish_variant;
  let marker = Filename.temp_file "native-publish" ".tmp" in
  let graph_root = marker ^ ".graphs" in
  Unix.mkdir graph_root 0o700;
  Unix.putenv "LOGSEQ_GRAPHS_DIR" graph_root;
  let repo = "publish-test" and uuid = "10000000-0000-4000-8000-000000000001" in
  let name = uuid ^ ".png" in
  Fun.protect ~finally:(fun () ->
      let path = Asset_store.asset_path repo name in
      if Sys.file_exists path then Sys.remove path;
      List.iter (fun path -> if Sys.file_exists path then Unix.rmdir path)
        [Asset_store.asset_dir repo; Asset_store.graph_dir repo; graph_root];
      Sys.remove marker)
    (fun () ->
      let payload =
        let open Wire in
        let datom attr value = Array [Int 1; kw attr; value; Int 1; Bool true] in
        Map [kw "datoms", Array [datom "block/uuid" (Uuid uuid);
          datom "logseq.property.asset/type" (String "png")]] in
      let tagged = not Host_platform.is_macos && not Sys.win32 in
      let color = if tagged then "\180\075\055\255" else "\255\255\255\255" in
      let pixels = Bytes.init (2048 * 8 * 4) (fun i -> color.[i mod 4]) in
      let original = Host_png.encode_compressed ~w:2048 ~h:8 pixels in
      let original =
        if not tagged then original else
          (* A deflated Display P3 ICC profile. In sRGB, (180, 75, 55) becomes
             (195, 66, 46). The color difference detects ignored profiles. *)
          let profile = Transit.base64_decode
              "eJx1kD1IQlEUx3+pYaQRkURDg4NFQ0FfUEMN6WCEhFlBVos+vwKfPd5TwrmlMWhtKYK2qFEabHQMglqi9miIgpaQ23kZ\
                GJHncu/58T/nf7n3gGMhr+mWawz0QtGMhYP+9fiG3/2Mlzba6WM8oVnGfDQaoWV83EmvxO2ofVfrvn/Dk0pbGrR1CE9p\
                hlkUnhWO7BYNm/eFfVoukRI+Eh4x5YHCNVtPNvjB5myDX202V2MhcLiE/dlfnPzFWs7UhQPCAT1f0n7eY//Emy6srUju\
                lz1AjDBB/CQpsU2eIqOSCy08Y9+eJXbEoclpUMaU/iw5cY6IWsIiLTkjelpWnrI987+ztDKTE43bvUFof1TqfRDch1A/\
                UOrzWKn6CTjl79eFpn/vCeaqSqmrpjY8Az0eqFWa2mIVLqehs2IkzMS35JTtyGTg7Qy64tB7I/XNxpx+6pz7YPkFQvdw\
                cQpD0t+99QVVFmkt" in
          let chunk = Buffer.create 400 in
          Host_png.chunk chunk "iCCP" (Bytes.of_string ("Display P3\000\000" ^ profile));
          String.sub original 0 33 ^ Buffer.contents chunk ^
            String.sub original 33 (String.length original - 33)
      in
      ignore (Asset_store.write_asset ~repo ~name ~u8:(Bytes.of_string original));
      let response, requests = with_server ~requests:3 (fun _ _ _ -> 200,"","")
          (fun base -> await (Publish_view.upload_page_assets ~repo ~base ~token:None
            ~graph_uuid:"10000000-0000-4000-8000-000000000002" payload)) in
      check "Native image publishing finishes" (response = Ok ());
      check "Native image publishing sends three asset requests" (List.length requests = 3);
      let uploads = List.map (fun (request, headers, body) ->
          let metadata = Yojson.Safe.from_string (List.assoc "x-asset-meta" headers) in
          let field name = Yojson.Safe.Util.member name metadata in
          check "Published image metadata describes the uploaded bytes"
            (request = "POST /assets HTTP/1.1"
             && List.assoc "content-type" headers = "image/png"
             && field "content_type" = `String "image/png"
             && field "size" = `Int (String.length body)
             && field "checksum" = `String Digestif.SHA256.(to_hex (digest_string body)));
          let image = Result.fold ~ok:Fun.id ~error:failwith
              (Host_image.decode (Bytes.of_string body)) in
          if tagged then
            check "Published PNG converts Display P3 colors to sRGB"
              (List.for_all (fun (index, expected) ->
                 abs (Bytes.get_uint8 image.Lui_scene.ipix index - expected) <= 2)
                 [0, 195; 1, 66; 2, 46; 3, 255]);
          Yojson.Safe.Util.to_string (field "asset_uuid"), (image.Lui_scene.iw, body))
        requests in
      check "Published PNG reaches the base and both responsive URLs"
        (List.map (fun (id, (width, _)) -> id, width) (List.sort compare uploads)
         = [uuid, 1600; uuid ^ "@1024", 1024; uuid ^ "@1600", 1600]);
      check "The base PNG has the same bytes as the larger variant"
        (List.assoc_opt uuid uploads = List.assoc_opt (uuid ^ "@1600") uploads))

let () =
  let owner=Thread.id (Thread.self ()) in
  let payload="{\"value\":\"café 中文 😀\"}" in
  let released=Atomic.make false and responded_early=Atomic.make false in
  let response,_=with_server (fun _ _ _ ->
      let deadline=Unix.gettimeofday ()+.0.5 in
      while not (Atomic.get released) && Unix.gettimeofday ()<deadline do Thread.delay 0.001 done;
      Atomic.set responded_early (not (Atomic.get released));
      200,"Content-Type: application/json\r\n",payload)
    (fun base ->
      let callback=ref None in
      let pending=Fetch.fetch (base ^ "/content") in
      Atomic.set released true;
      check "Native Fetch returns while the response is still pending" (not (Atomic.get responded_early));
      ignore (Js.Promise.then_ (fun response ->
        callback:=Some (Thread.id (Thread.self ()));Js.Promise.resolve response) pending);
      check "Native Fetch settles only through the UI mailbox" (!callback=None);
      let response=await pending in
      check "Native Fetch callbacks run on the owning UI thread" (!callback=Some owner);
      response) in
  check "Native Fetch returns the real status and Unicode body"
    (match response with Ok response -> response.Fetch.Response.status=200 &&
      Fetch.Response.ok response && await (Fetch.Response.text response)=Ok payload | Error _ -> false);
  check "Native Fetch parses the actual Unicode JSON response"
    (match response with Ok response ->
      (match await (Fetch.Response.json response) with
       | Ok (Js.Json.JObject [("value",Js.Json.JString value)]) -> value="café 中文 😀"
       | _ -> false) | Error _ -> false);
  let response,received=with_server (fun _ _ body -> 201,"",body) (fun base ->
    await (Fetch.fetchWithInit (base ^ "/submit")
      (Fetch.RequestInit.make ~method_:Fetch.Post
        ~headers:(Fetch.HeadersInit.makeWithArray [|"X-Request","native";"Content-Type","text/plain"|])
        ~body:(Fetch.BodyInit.make "native request café 中文 😀") ()))) in
  check "Native Fetch sends the requested method, headers and body"
    (match received with [("POST /submit HTTP/1.1",headers,body)] ->
      List.assoc_opt "x-request" headers=Some "native" &&
      List.assoc_opt "content-type" headers=Some "text/plain" && body="native request café 中文 😀"
     | _ -> false);
  check "Native Fetch preserves created responses"
    (match response with Ok response -> response.Fetch.Response.status=201 && Fetch.Response.ok response | _ -> false);
  let response,_=with_server ~requests:2 (fun request _ _ ->
    if request="GET /redirect HTTP/1.1" then 302,"Location: /final\r\n",""
    else 200,"","redirected") (fun base -> await (Fetch.fetch (base ^ "/redirect"))) in
  check "Native Fetch follows redirects and returns the final response"
    (match response with Ok response -> response.Fetch.Response.status=200 &&
      await (Fetch.Response.text response)=Ok "redirected" | _ -> false);
  let response,_=with_server (fun _ _ _ -> 503,"","unavailable")
    (fun base -> await (Fetch.fetch (base ^ "/failure"))) in
  check "HTTP failure remains a response with its real status and body"
    (match response with Ok response -> response.Fetch.Response.status=503 &&
      not (Fetch.Response.ok response) && await (Fetch.Response.text response)=Ok "unavailable" | _ -> false);
  let response,_=with_server (fun _ _ _ -> 200,"","invalid json")
    (fun base -> await (Fetch.fetch (base ^ "/invalid-json"))) in
  check "Invalid response JSON rejects rather than inventing content"
    (match response with Ok response -> Result.is_error (await (Fetch.Response.json response)) | _ -> false);
  check "Malformed native Fetch URLs reject" (Result.is_error (await (Fetch.fetch "not a URL")));
  check "Unsupported native Fetch schemes reject" (Result.is_error (await (Fetch.fetch "file:///etc/hosts")));
  let socket=Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback,0));
  let port=match Unix.getsockname socket with Unix.ADDR_INET (_,port) -> port | _ -> assert false in
  Unix.close socket;
  check "Connection failures reject instead of resolving status zero"
    (Result.is_error (await (Fetch.fetch ("http://127.0.0.1:" ^ string_of_int port ^ "/"))));
  if Array.mem "--handbook" Sys.argv then begin
    match await ~timeout:35. (Fetch.fetch "https://handbooks.pages.dev/handbooks.edn") with
    | Ok response ->
        check "Public Handbook HTTPS returns actual content"
          (response.Fetch.Response.status=200 && String.length response.body>10_000);
        check "Public Handbook content contains the real EDN catalog"
          (match Edn.parse response.body with
           | Wire.Map fields -> List.assoc_opt (Wire.Keyword "title") fields=Some (Wire.String "Logseq Handbook")
           | _ -> false);
        Printf.printf "native Handbook HTTPS status=%d bytes=%d\n%!"
          response.status (String.length response.body)
    | Error failure -> incr failures;Printf.eprintf "Handbook HTTPS: %s\n%!" (Printexc.to_string failure)
  end;
  if Host_image.supports_publish_variants then test_publish_image_uploads ();
  if not Host_platform.is_macos && not Sys.win32 then test_publish_linear_png ();
  Printf.printf "native Fetch: %d failures\n%!" !failures;
  if !failures<>0 then exit 1
