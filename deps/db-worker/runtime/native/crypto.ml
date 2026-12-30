(* Native crypto via mirage-crypto (AES-GCM, RSA-OAEP), x509
   (spki/pkcs8 DER), and pbkdf — the same WebCrypto primitives the
   melange impl delegates to crypto.subtle. *)

exception Operation_error

let () = Mirage_crypto_rng_unix.use_default ()

module Gcm = Mirage_crypto.AES.GCM
module Oaep = Mirage_crypto_pk.Rsa.OAEP (Digestif.SHA256)

let sha256_hex s =
  Db_worker_effect.pure
    Digestif.SHA256.(to_hex (digest_string s))

let random_bytes n = Mirage_crypto_rng.generate n

module Aes_gcm = struct
  (* raw 32-byte key material; Gcm.key is rebuilt per op so export is
     just the string itself. *)
  type key = string

  let generate () = Db_worker_effect.pure (Mirage_crypto_rng.generate 32)

  let import_key raw =
    if String.length raw <> 32
    then Db_worker_effect.error (Failure "Crypto.Aes_gcm.import_key: key must be 32 bytes")
    else Db_worker_effect.pure raw

  let export_key key = Db_worker_effect.pure key

  let encrypt ~key ~iv data =
    try
      Db_worker_effect.pure
        (Gcm.authenticate_encrypt ~key:(Gcm.of_secret key) ~nonce:iv data)
    with e -> Db_worker_effect.error e

  let decrypt ~key ~iv data =
    try
      match Gcm.authenticate_decrypt ~key:(Gcm.of_secret key) ~nonce:iv data with
      | Some plain -> Db_worker_effect.pure plain
      | None -> Db_worker_effect.error Operation_error
    with e -> Db_worker_effect.error e
end

module Rsa = struct
  type key_pair =
    { public_key : string
    ; private_key : string
    }

  let generate () =
    Db_worker_effect.pure
      (let priv = X509.Private_key.generate ~bits:4096 `RSA in
       { public_key = X509.Public_key.encode_der (X509.Private_key.public priv)
       ; private_key = X509.Private_key.encode_der priv
       })

  let encrypt ~public_key data =
    match X509.Public_key.decode_der public_key with
    | Ok (`RSA pub) ->
        (try Db_worker_effect.pure (Oaep.encrypt ~key:pub data)
         with e -> Db_worker_effect.error e)
    | _ ->
        Db_worker_effect.error
          (Failure "Crypto.Rsa.encrypt: invalid spki public key")

  let decrypt ~private_key data =
    match X509.Private_key.decode_der private_key with
    | Ok (`RSA priv) ->
        (match
           try Oaep.decrypt ~key:priv data
           with _ -> None
         with
         | Some plain -> Db_worker_effect.pure plain
         | None -> Db_worker_effect.error Operation_error)
    | _ ->
        Db_worker_effect.error
          (Failure "Crypto.Rsa.decrypt: invalid pkcs8 private key")


  (* JWK base64url decode — url-safe alphabet, optional padding. *)
  let decode_b64url s =
    let b64 =
      let buf = Buffer.create (String.length s) in
      String.iter
        (function
          | '-' -> Buffer.add_char buf '+'
          | '_' -> Buffer.add_char buf '/'
          | c -> Buffer.add_char buf c)
        s;
      Buffer.contents buf
    in
    let table = Array.make 256 (-1) in
    String.iteri (fun i c -> table.(Char.code c) <- i)
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let len = String.length b64 in
    let out = Buffer.create (len * 6 / 8) in
    let rec go i acc bits =
      if i < len then
        match b64.[i] with
        | '=' -> ()
        | c ->
            let v = table.(Char.code c) in
            if v < 0 then invalid_arg "bad base64 char";
            let acc = (acc lsl 6) lor v and bits = bits + 6 in
            if bits >= 8 then begin
              Buffer.add_char out (Char.chr ((acc lsr (bits - 8)) land 0xFF));
              go (i + 1) (acc land ((1 lsl (bits - 8)) - 1)) (bits - 8)
            end
            else go (i + 1) acc bits
    in
    go 0 0 0;
    Buffer.contents out

  (* big-endian byte string -> Z (Z.of_bits is little-endian). *)
  let z_of_be s =
    let n = String.length s in
    Z.of_bits (String.init n (fun i -> String.unsafe_get s (n - 1 - i)))

  let verify_rs256_jwk ~jwk ~signature ~data =
    try
      let json = Yojson.Safe.from_string jwk in
      let field name =
        match Yojson.Safe.Util.member name json with
        | `String s -> s
        | _ -> failwith ("Crypto.Rsa.verify_rs256_jwk: missing " ^ name)
      in
      let n = z_of_be (decode_b64url (field "n")) in
      let e = z_of_be (decode_b64url (field "e")) in
      match Mirage_crypto_pk.Rsa.pub ~e ~n with
      | Ok pub ->
          Db_worker_effect.pure
            (Mirage_crypto_pk.Rsa.PKCS1.verify
               ~hashp:(function `SHA256 -> true | _ -> false)
               ~key:pub ~signature (`Message data))
      | Error (`Msg msg) -> Db_worker_effect.error (Failure msg)
    with exn -> Db_worker_effect.error exn
end

module Pbkdf2 = struct
  let sha256_k =
    [| 0x428a2f98; 0x71374491; 0xb5c0fbcf; 0xe9b5dba5; 0x3956c25b; 0x59f111f1; 0x923f82a4; 0xab1c5ed5;
       0xd807aa98; 0x12835b01; 0x243185be; 0x550c7dc3; 0x72be5d74; 0x80deb1fe; 0x9bdc06a7; 0xc19bf174;
       0xe49b69c1; 0xefbe4786; 0x0fc19dc6; 0x240ca1cc; 0x2de92c6f; 0x4a7484aa; 0x5cb0a9dc; 0x76f988da;
       0x983e5152; 0xa831c66d; 0xb00327c8; 0xbf597fc7; 0xc6e00bf3; 0xd5a79147; 0x06ca6351; 0x14292967;
       0x27b70a85; 0x2e1b2138; 0x4d2c6dfc; 0x53380d13; 0x650a7354; 0x766a0abb; 0x81c2c92e; 0x92722c85;
       0xa2bfe8a1; 0xa81a664b; 0xc24b8b70; 0xc76c51a3; 0xd192e819; 0xd6990624; 0xf40e3585; 0x106aa070;
       0x19a4c116; 0x1e376c08; 0x2748774c; 0x34b0bcb5; 0x391c0cb3; 0x4ed8aa4a; 0x5b9cca4f; 0x682e6ff3;
       0x748f82ee; 0x78a5636f; 0x84c87814; 0x8cc70208; 0x90befffa; 0xa4506ceb; 0xbef9a3f7; 0xc67178f2 |]

  let mask32 = 0xffffffff
  let rotr x n = ((x lsr n) lor (x lsl (32 - n))) land mask32 [@@inline]

  let byte32 payload i =
    (Char.code (Bytes.get payload i) lsl 24)
    lor (Char.code (Bytes.get payload (i + 1)) lsl 16)
    lor (Char.code (Bytes.get payload (i + 2)) lsl 8)
    lor Char.code (Bytes.get payload (i + 3))
  [@@inline]

  let sha256_compress state schedule payload off =
    for t = 0 to 15 do
      schedule.(t) <- byte32 payload (off + (t * 4))
    done;
    for t = 16 to 63 do
      let x = schedule.(t - 15) in
      let s0 = rotr x 7 lxor rotr x 18 lxor (x lsr 3) in
      let y = schedule.(t - 2) in
      let s1 = rotr y 17 lxor rotr y 19 lxor (y lsr 10) in
      schedule.(t) <- (schedule.(t - 16) + s0 + schedule.(t - 7) + s1) land mask32
    done;
    let a = ref state.(0) and b = ref state.(1) and c = ref state.(2) and d = ref state.(3) in
    let e = ref state.(4) and f = ref state.(5) and g = ref state.(6) and h = ref state.(7) in
    for t = 0 to 63 do
      let big_sigma1 = rotr !e 6 lxor rotr !e 11 lxor rotr !e 25 in
      let choose = (!e land !f) lxor ((lnot !e) land !g) in
      let temp1 = (!h + big_sigma1 + choose + sha256_k.(t) + schedule.(t)) land mask32 in
      let big_sigma0 = rotr !a 2 lxor rotr !a 13 lxor rotr !a 22 in
      let majority = (!a land !b) lxor (!a land !c) lxor (!b land !c) in
      let temp2 = (big_sigma0 + majority) land mask32 in
      h := !g;
      g := !f;
      f := !e;
      e := (!d + temp1) land mask32;
      d := !c;
      c := !b;
      b := !a;
      a := (temp1 + temp2) land mask32
    done;
    state.(0) <- (state.(0) + !a) land mask32;
    state.(1) <- (state.(1) + !b) land mask32;
    state.(2) <- (state.(2) + !c) land mask32;
    state.(3) <- (state.(3) + !d) land mask32;
    state.(4) <- (state.(4) + !e) land mask32;
    state.(5) <- (state.(5) + !f) land mask32;
    state.(6) <- (state.(6) + !g) land mask32;
    state.(7) <- (state.(7) + !h) land mask32

  let sha256_initial_state () =
    [| 0x6a09e667; 0xbb67ae85; 0x3c6ef372; 0xa54ff53a;
       0x510e527f; 0x9b05688c; 0x1f83d9ab; 0x5be0cd19 |]

  let store32 out off x =
    Bytes.set out off (Char.chr ((x lsr 24) land 0xff));
    Bytes.set out (off + 1) (Char.chr ((x lsr 16) land 0xff));
    Bytes.set out (off + 2) (Char.chr ((x lsr 8) land 0xff));
    Bytes.set out (off + 3) (Char.chr (x land 0xff))

  let write_sha256_digest state out =
    for i = 0 to 7 do
      store32 out (i * 4) state.(i)
    done

  let compressed_sha256_block payload =
    let state = sha256_initial_state () in
    let schedule = Array.make 64 0 in
    sha256_compress state schedule payload 0;
    state

  (* PBKDF2 feeds the previous 32-byte HMAC digest back into HMAC. Both the
     inner and outer messages are therefore exactly 96 bytes, so their second
     SHA-256 block has fixed padding. Keeping that specialized loop in native
     integer arithmetic avoids the per-iteration context/digest allocations of
     the generic Digestif interface. *)
  let make_hmac_sha256_32 ipad opad =
    let inner_base = compressed_sha256_block ipad in
    let outer_base = compressed_sha256_block opad in
    let state = Array.make 8 0 in
    let schedule = Array.make 64 0 in
    let block = Bytes.make 64 '\000' in
    Bytes.set block 32 '\x80';
    Bytes.set block 62 '\x03';
    fun input out ->
      Bytes.blit input 0 block 0 32;
      Array.blit inner_base 0 state 0 8;
      sha256_compress state schedule block 0;
      write_sha256_digest state out;
      Bytes.blit out 0 block 0 32;
      Array.blit outer_base 0 state 0 8;
      sha256_compress state schedule block 0;
      write_sha256_digest state out

  let pbkdf2_sha256 ~password ~salt ~count ~dk_len =
    if count <= 0 then failwith "count must be a positive integer";
    if dk_len <= 0 then failwith "derived key length must be a positive integer";
    let module H = Digestif.SHA256 in
    let h_len = H.digest_size in
    let block_size = 64 in
    let normalized_key = Bytes.make block_size '\000' in
    if String.length password > block_size then
      Bytes.blit_string H.(to_raw_string (digest_string password)) 0 normalized_key 0 h_len
    else
      Bytes.blit_string password 0 normalized_key 0 (String.length password);
    let ipad = Bytes.create block_size and opad = Bytes.create block_size in
    for i = 0 to block_size - 1 do
      let key_byte = Char.code (Bytes.get normalized_key i) in
      Bytes.set ipad i (Char.chr (key_byte lxor 0x36));
      Bytes.set opad i (Char.chr (key_byte lxor 0x5c))
    done;
    let hmac32 = make_hmac_sha256_32 ipad opad in
    let block_count = (dk_len + h_len - 1) / h_len in
    let output = Buffer.create (block_count * h_len) in
    let u = Bytes.create h_len in
    for block_index = 1 to block_count do
      let first = Bytes.create (String.length salt + 4) in
      Bytes.blit_string salt 0 first 0 (String.length salt);
      Bytes.set_int32_be first (String.length salt) (Int32.of_int block_index);
      let first_digest = H.(to_raw_string (hmac_bytes ~key:password first)) in
      Bytes.blit_string first_digest 0 u 0 h_len;
      let block_output = Bytes.copy u in
      for _iteration = 2 to count do
        hmac32 u u;
        for j = 0 to h_len - 1 do
          Bytes.set block_output j
            (Char.chr (Char.code (Bytes.get block_output j) lxor Char.code (Bytes.get u j)))
        done
      done;
      Buffer.add_string output (Bytes.unsafe_to_string block_output)
    done;
    String.sub (Buffer.contents output) 0 dk_len

  let derive_aes_gcm_256 ~password ~salt ~iterations =
    Db_worker_effect.pure
      (pbkdf2_sha256 ~password ~salt ~count:iterations ~dk_len:32)
end
