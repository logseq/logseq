open Chats_core

let issuer = "https://auth.openai.com"
let resource = "https://api.openai.com/v1"
let token_endpoint = issuer ^ "/api/accounts/oauth/token"
let client = "test-client"
let host_id = "urn:uuid:05ecf526-00ce-4952-94cd-a923703abc74"
let scope = "openid chatgpt.tokens.use.direct"

let () = Mirage_crypto_rng_unix.use_default ()

let check condition message = if not condition then failwith message
let equal expected actual message = check (expected = actual) message

let contains text needle =
  let n = String.length needle in
  let rec loop i =
    i + n <= String.length text &&
    (String.sub text i n = needle || loop (i + 1))
  in
  n = 0 || loop 0

let b64url s = Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet s
let b64_json json = b64url (Yojson.Safe.to_string json)
let z64 z = b64url (Mirage_crypto_pk.Z_extra.to_octets_be z)

let private_key = Mirage_crypto_pk.Rsa.generate ~bits:2048 ()
let public_jwk =
  Mirage_crypto_pk.Rsa.(`Assoc [
    "kty", `String "RSA";
    "kid", `String "test";
    "n", `String (z64 private_key.n);
    "e", `String (z64 private_key.e);
  ])

let id_token ?(subject="user") ~client_id ~nonce ?(clock=0.) () =
  let now = int_of_float (Unix.gettimeofday () +. clock) in
  let head = b64_json (`Assoc ["alg", `String "RS256"; "kid", `String "test"]) in
  let payload = b64_json (`Assoc [
    "sub", `String subject;
    "aud", `String client_id;
    "iss", `String issuer;
    "iat", `Int now;
    "exp", `Int (now + 3600);
    "nonce", `String nonce;
  ]) in
  let signed = head ^ "." ^ payload in
  let signature = Mirage_crypto_pk.Rsa.PKCS1.sign ~hash:`SHA256 ~key:private_key (`Message signed) in
  signed ^ "." ^ b64url signature

let flatten_query query =
  List.concat_map (fun (key, values) ->
    match values with
    | [] -> [key, ""]
    | _ -> List.map (fun value -> key, value) values) query

let form_fields body = flatten_query (Uri.query_of_encoded body)
let form_value key fields = List.assoc_opt key fields
let encode_query fields = Uri.encoded_of_query (List.map (fun (key, value) -> key, [value]) fields)

let rec write_all fd data off =
  if off < String.length data then
    let n = Unix.write_substring fd data off (String.length data - off) in
    if n = 0 then failwith "loopback write" else write_all fd data (off + n)

let read_all fd =
  let buf = Bytes.create 4096 and out = Buffer.create 4096 in
  let rec loop () =
    match Unix.read fd buf 0 (Bytes.length buf) with
    | 0 -> Buffer.contents out
    | n -> Buffer.add_subbytes out buf 0 n; loop ()
  in
  loop ()

let first_chunk body =
  if body = "" then "" else
  let line_end = String.index body '\r' in
  let size = int_of_string ("0x" ^ String.sub body 0 line_end) in
  if size = 0 then "" else String.sub body (line_end + 2) size

let find_substring text needle =
  let n = String.length needle in
  let rec loop i =
    if i + n > String.length text then None
    else if String.sub text i n = needle then Some i
    else loop (i + 1)
  in
  loop 0

let loopback_get port path =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_of_string "127.0.0.1", port));
    let request = Printf.sprintf "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n" path port in
    write_all fd request 0;
    let raw = read_all fd in
    let head_end = match find_substring raw "\r\n\r\n" with
      | Some index -> index + 4
      | None -> failwith "loopback response headers"
    in
    let head = String.sub raw 0 head_end in
    let status_line = List.hd (String.split_on_char '\r' head) in
    let status = int_of_string (List.nth (String.split_on_char ' ' status_line) 1) in
    let body = String.sub raw head_end (String.length raw - head_end) in
    status, first_chunk body)

type capture = {
  events: fields list ref;
  opens: string list ref;
  callbacks: (int * string) list ref;
  threads: Thread.t list ref;
}

type fake = {
  mutable exchange_errors: (int * json) list;
  mutable codes: string list;
  mutable calls: string list;
  mutable revoke_fields: (string * string) list option;
  bad_nonce: bool;
  missing_key: bool;
  clock_skew: bool;
  no_plan: bool;
  missing_access: bool;
  expired_refresh: bool;
}

let fresh_fake ?(exchange_errors=[]) ?(bad_nonce=false) ?(missing_key=false)
    ?(clock_skew=false) ?(no_plan=false) ?(missing_access=false) ?(expired_refresh=false) () =
  {exchange_errors; codes=[]; calls=[]; revoke_fields=None;
   bad_nonce; missing_key; clock_skew; no_plan; missing_access; expired_refresh}

let new_capture () = {events=ref []; opens=ref []; callbacks=ref []; threads=ref []}
let assoc_field key fields = List.assoc key fields

let sha256_base64url s =
  b64url Digestif.SHA256.(to_raw_string (digest_string s))

let token_error status error =
  status, `Assoc ["error", error; "error_description", `String "private"]

let transport fake capture _job ~url ~headers:_ ~body ~include_errors:_ emit =
  fake.calls <- url :: fake.calls;
  let respond status json = emit (Yojson.Safe.to_string json); status in
  if url = token_endpoint then (
    let fields = form_fields (Option.get body) in
    equal (Some resource) (form_value "resource" fields) "token resource";
    match form_value "grant_type" fields with
    | Some "authorization_code" ->
        equal (Some client) (form_value "client_id" fields) "token client";
        let open_url = List.hd !(capture.opens) in
        let open_uri = Uri.of_string open_url in
        if Uri.get_query_param open_uri "client_id" = Some "dynamic_agent_client" then
          check (List.exists (fun fields ->
            assoc_field "type" fields = `String "clientIssued" &&
            assoc_field "client" fields = `String client) !(capture.events))
            "client must be issued before exchange";
        equal (Uri.get_query_param open_uri "redirect_uri") (form_value "redirect_uri" fields) "redirect uri";
        let verifier = Option.get (form_value "code_verifier" fields) in
        equal (Uri.get_query_param open_uri "code_challenge") (Some (sha256_base64url verifier)) "pkce verifier";
        let code = Option.get (form_value "code" fields) in
        fake.codes <- code :: fake.codes;
        (match fake.exchange_errors with
         | (status, error) :: rest ->
             fake.exchange_errors <- rest;
             let status, json = token_error status error in
             respond status json
         | [] ->
             let nonce = if fake.bad_nonce then "wrong" else Option.get (Uri.get_query_param open_uri "nonce") in
             let token = id_token ~client_id:client ~nonce ~clock:(if fake.clock_skew then 120. else 0.) () in
             let access = if fake.missing_access then [] else ["access_token", `String "secret-original"] in
             respond 200 (`Assoc ([
               "id_token", `String token;
               "scope", `String (if fake.no_plan then "openid" else scope);
               "refresh_token", `String "secret-refresh";
               "expires_in", `Int 2;
             ] @ access)))
    | Some "refresh_token" ->
        equal (Some client) (form_value "client_id" fields) "refresh client";
        equal (Some "secret-refresh") (form_value "refresh_token" fields) "refresh token";
        if fake.expired_refresh then
          let status, json = token_error 400 (`String "invalid_grant") in
          respond status json
        else respond 200 (`Assoc [
          "access_token", `String "secret-new";
          "refresh_token", `String "secret-rotated";
          "expires_in", `Int 3600;
        ])
    | _ -> failwith "grant type")
  else if url = issuer ^ "/.well-known/jwks.json" then
    respond 200 (`Assoc ["keys", `List (if fake.missing_key then [] else [public_jwk])])
  else if url = issuer ^ "/.well-known/openid-configuration" then
    respond 200 (`Assoc ["revocation_endpoint", `String (issuer ^ "/revoke")])
  else if url = issuer ^ "/revoke" then (
    fake.revoke_fields <- Some (form_fields (Option.get body));
    200)
  else failwith "unexpected request"

let callback_path redirect params =
  let uri = Uri.of_string redirect in
  let port = Option.value (Uri.port uri) ~default:80 in
  port, Uri.path uri ^ "?" ^ encode_query params

let drive_callback capture ?error ?(omit_code=false) url attempt =
  let open_uri = Uri.of_string url in
  let query key = Option.get (Uri.get_query_param open_uri key) in
  let redirect = query "redirect_uri" in
  let make params = callback_path redirect params in
  let wrong_port, wrong_path = make ["state", "wrong"; "code", "wrong"] in
  let wrong = loopback_get wrong_port wrong_path in
  let correct_params =
    ["state", query "state"] @
    (match error with
     | Some value -> ["error", value]
     | None when omit_code -> []
     | None -> ["code", "code-" ^ string_of_int attempt]) @
    (if attempt = 1 && query "client_id" = "dynamic_agent_client" then ["client_id", client] else [])
  in
  let correct_port, correct_path = make correct_params in
  let correct = loopback_get correct_port correct_path in
  capture.callbacks := correct :: wrong :: !(capture.callbacks)

let send capture behavior fields =
  capture.events := fields :: !(capture.events);
  match assoc_field "type" fields with
  | `String "open" ->
      let url = match assoc_field "url" fields with `String value -> value | _ -> failwith "open url" in
      capture.opens := url :: !(capture.opens);
      let attempt = List.length !(capture.opens) in
      let thread = Thread.create (fun () -> behavior url attempt) () in
      capture.threads := thread :: !(capture.threads)
  | _ -> ()

let command suffix extra = `Assoc ([
  "host", `String host_id;
  "callbackText", `String ("Return" ^ suffix);
  "failureText", `String ("Sign-in failed" ^ suffix);
  "planText", `String ("Allow ChatGPT plan usage" ^ suffix);
] @ extra)

let run_authorize ~suffix ?(retry=true) ?(extra=[]) ?error ?omit_code fake =
  let capture = new_capture () in
  let job = Chats_core.job ~seconds:8. in
  set_transport job (transport fake capture);
  let behavior = drive_callback capture ?error ?omit_code in
  let result = match Chats_oauth.authorize job ~retry (command suffix extra) (send capture behavior) with
    | account -> Ok account
    | exception error -> Error error
  in
  List.iter Thread.join !(capture.threads);
  result, capture

let events capture = List.rev !(capture.events)
let event_types capture = List.map (fun fields -> assoc_field "type" fields) (events capture)
let opens capture = List.rev !(capture.opens)
let callbacks capture = List.rev !(capture.callbacks)

let expect_problem reason = function
  | Error (Problem actual) -> equal reason actual "problem reason"
  | Error error -> raise error
  | Ok _ -> failwith "unexpected sign-in success"

let test_registration_after_failed_exchange suffix =
  List.iter (fun retry ->
    let rejected = 400, `String "invalid_grant" in
    let fake = fresh_fake ~exchange_errors:[rejected; rejected] () in
    let result, capture = run_authorize ~suffix ~retry fake in
    (match result with Error Invalid_grant -> () | _ -> failwith "expected rejected exchange");
    let issued = List.filter (fun fields -> assoc_field "type" fields = `String "clientIssued")
      (events capture) in
    let client_id = match issued with
      | [fields] -> assoc_field "client" fields
      | _ -> failwith "expected one issued client after rejected exchange" in
    equal (`String client) client_id "issued client";
    check (not (List.mem (`String "registration") (event_types capture))) "unverified account";
    let result, next = run_authorize ~suffix ~retry ~extra:["client", client_id] (fresh_fake ()) in
    (match result with Ok _ -> () | Error error -> raise error);
    let uri = Uri.of_string (List.hd (opens next)) in
    equal (Some client) (Uri.get_query_param uri "client_id") "next sign-in client";
    equal None (Uri.get_query_param uri "agent_name_hint") "next sign-in registration";
    equal [`String "open"; `String "registration"] (event_types next) "verified sign-in")
    [false; true]

let test_authorize suffix =
  let fake = fresh_fake () in
  let result, capture = run_authorize ~suffix fake in
  let account = match result with
    | Ok account -> account
    | Error error -> raise error
  in
  equal client account.Chats_oauth.client "account client";
  equal "secret-original" account.Chats_oauth.access "account access";
  equal (Some "secret-refresh") account.Chats_oauth.refresh "account refresh";
  check (Chats_oauth.has_direct account.Chats_oauth.scope) "account scope";
  equal [`String "open"; `String "clientIssued"; `String "registration"] (event_types capture) "authorize events";
  equal [(400, ""); (200, "Return" ^ suffix)] (callbacks capture) "callback responses";
  let open_uri = Uri.of_string (List.hd (opens capture)) in
  equal (Some host_id) (Uri.get_query_param open_uri "ext_agent_host_id") "host id";
  equal (Some "dynamic_agent_client") (Uri.get_query_param open_uri "client_id") "dynamic client";
  equal (Some "Logseq") (Uri.get_query_param open_uri "agent_name_hint") "agent hint";
  equal (Some "S256") (Uri.get_query_param open_uri "code_challenge_method") "pkce method";
  equal (Some ("openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"))
    (Uri.get_query_param open_uri "scope") "authorize scope";
  equal (Some resource) (Uri.get_query_param open_uri "resource") "resource";
  let registration = List.nth (events capture) 2 in
  equal (`String client) (assoc_field "client" registration) "registration client";
  equal (`String "user") (assoc_field "subject" registration) "registration subject";
  equal (`Bool false) (assoc_field "reconsent" registration) "registration reconsent";
  let serialized = Yojson.Safe.to_string (`List (List.map (fun fields -> `Assoc fields) (events capture))) in
  check (not (contains serialized "secret-")) "events expose credentials"

let test_invalid_grant_retry suffix =
  let fake = fresh_fake ~exchange_errors:[400, `String "invalid_grant"] () in
  let result, capture = run_authorize ~suffix fake in
  (match result with Ok _ -> () | Error error -> raise error);
  equal [`String "open"; `String "clientIssued"; `String "open"; `String "registration"] (event_types capture) "retry events";
  equal ["code-1"; "code-2"] (List.rev fake.codes) "authorization codes";
  let initial, retry = match opens capture with
    | [first; second] -> Uri.of_string first, Uri.of_string second
    | _ -> failwith "open count"
  in
  equal (Some client) (Uri.get_query_param retry "client_id") "retry client";
  equal None (Uri.get_query_param retry "agent_name_hint") "retry agent hint";
  List.iter (fun key ->
    check (Uri.get_query_param retry key <> None &&
      Uri.get_query_param retry key <> Uri.get_query_param initial key) ("retry " ^ key))
    ["state"; "nonce"; "code_challenge"]

let test_rejections suffix =
  let cases = [
    "bad nonce", fresh_fake ~bad_nonce:true (), [], None, false, "sign-in-identity";
    "missing key", fresh_fake ~missing_key:true (), [], None, false, "sign-in-identity";
    "clock", fresh_fake ~clock_skew:true (), [], None, false, "sign-in-clock";
    "subject", fresh_fake (), ["subject", `String "other"], None, false, "sign-in-account";
    "no plan", fresh_fake ~no_plan:true (), [], None, false, "plan";
    "missing access", fresh_fake ~missing_access:true (), [], None, false, "sign-in-exchange";
    "refused", fresh_fake (), [], Some "access_denied", false, "plan";
    "incomplete", fresh_fake (), [], None, true, "auth";
  ] in
  List.iter (fun (name, fake, extra, error, omit_code, reason) ->
    let result, capture = run_authorize ~suffix ~extra ?error ~omit_code fake in
    expect_problem reason result;
    if error <> None || omit_code then (
      equal [] fake.calls (name ^ " network calls");
      equal [`String "open"] (event_types capture) (name ^ " must not save a client"));
    if name = "refused" then equal [(400, ""); (400, "Allow ChatGPT plan usage" ^ suffix)] (callbacks capture) "refusal response";
    if name = "incomplete" then equal [(400, ""); (400, "Sign-in failed" ^ suffix)] (callbacks capture) "failure response";
    if name = "no plan" then
      check (List.mem (`String "registration") (event_types capture)) "missing registration") cases

let test_refresh () =
  let fake = fresh_fake () in
  let capture = new_capture () in
  let job = Chats_core.job ~seconds:4. in
  set_transport job (transport fake capture);
  let account = {
    Chats_oauth.client=client;
    scope;
    access="secret-original";
    refresh=Some "secret-refresh";
    expires=Unix.gettimeofday () +. 1.;
  } in
  let updated = Chats_oauth.refresh job account in
  equal "secret-new" updated.Chats_oauth.access "refreshed access";
  equal (Some "secret-rotated") updated.Chats_oauth.refresh "rotated refresh";
  equal scope updated.Chats_oauth.scope "refresh keeps scope";
  check (updated.Chats_oauth.expires > Unix.gettimeofday () +. 3000.) "refresh expiry";
  let fresh_job = Chats_core.job ~seconds:1. in
  set_transport fresh_job (fun _job ~url:_ ~headers:_ ~body:_ ~include_errors:_ _ -> failwith "unexpected refresh");
  let current = {updated with Chats_oauth.expires=Unix.gettimeofday () +. 3600.} in
  check (Chats_oauth.refresh fresh_job current == current) "unexpired refresh";
  let expired = fresh_fake ~expired_refresh:true () in
  let expired_job = Chats_core.job ~seconds:4. in
  set_transport expired_job (transport expired capture);
  (match Chats_oauth.refresh expired_job account with
   | exception Problem "auth" -> ()
   | _ -> failwith "expired refresh accepted")

let test_revoke () =
  let fake = fresh_fake () in
  let capture = new_capture () in
  let job = Chats_core.job ~seconds:4. in
  set_transport job (transport fake capture);
  let account = {
    Chats_oauth.client=client;
    scope;
    access="secret-new";
    refresh=Some "secret-rotated";
    expires=Unix.gettimeofday () +. 3600.;
  } in
  Chats_oauth.revoke job account;
  match fake.revoke_fields with
  | None -> failwith "revocation missing"
  | Some fields ->
      equal (Some "secret-rotated") (form_value "token" fields) "revoke token";
      equal (Some "refresh_token") (form_value "token_type_hint" fields) "revoke hint";
      equal (Some client) (form_value "client_id" fields) "revoke client"

let () =
  List.iter (fun suffix ->
    test_registration_after_failed_exchange suffix;
    test_authorize suffix;
    test_invalid_grant_retry suffix;
    test_rejections suffix) [""; "é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷"];
  test_refresh ();
  test_revoke ()
