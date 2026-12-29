type crypto
type hash
type hmac
type cipher

external require_crypto : string -> crypto = "require"
external random_bytes : crypto -> int -> Node_buffer.t = "randomBytes" [@@mel.send]
external create_hash : crypto -> string -> hash = "createHash" [@@mel.send]
external create_hmac : crypto -> string -> string -> hmac = "createHmac" [@@mel.send]
external create_cipheriv : crypto -> (_[@mel.as "aes-256-gcm"]) -> Node_buffer.t -> Node_buffer.t -> cipher = "createCipheriv" [@@mel.send]
external create_decipheriv : crypto -> (_[@mel.as "aes-256-gcm"]) -> Node_buffer.t -> Node_buffer.t -> cipher = "createDecipheriv" [@@mel.send]
external cipher_update : cipher -> Node_buffer.t -> Node_buffer.t = "update" [@@mel.send]
external cipher_final : cipher -> Node_buffer.t = "final" [@@mel.send]
external cipher_auth_tag : cipher -> Node_buffer.t = "getAuthTag" [@@mel.send]
external cipher_set_auth_tag : cipher -> Node_buffer.t -> unit = "setAuthTag" [@@mel.send]
external hmac_update : hmac -> string -> hmac = "update" [@@mel.send]
external hmac_digest_hex : hmac -> (_[@mel.as "hex"]) -> string = "digest" [@@mel.send]
external hash_update : hash -> string -> hash = "update" [@@mel.send]
external hash_digest_hex : hash -> (_[@mel.as "hex"]) -> string = "digest" [@@mel.send]

let random_hex size = Node_buffer.to_hex (random_bytes (require_crypto "crypto") size)

let sha256_hex value =
  hash_digest_hex (hash_update (create_hash (require_crypto "crypto") "sha256") value)

let hmac_sha256_hex secret value =
  hmac_digest_hex (hmac_update (create_hmac (require_crypto "crypto") "sha256" secret) value)

let aes_gcm_encrypt key iv plaintext =
  let cipher = create_cipheriv (require_crypto "crypto") key iv in
  let first = cipher_update cipher plaintext in
  let final = cipher_final cipher in
  Node_buffer.concat [| first; final; cipher_auth_tag cipher |]

let aes_gcm_decrypt key iv encrypted =
  let encrypted_length = Node_buffer.length encrypted in
  if encrypted_length < 16 then invalid_arg "invalid encrypted package"
  else
    let ciphertext = Node_buffer.subarray encrypted 0 (encrypted_length - 16) in
    let tag = Node_buffer.subarray encrypted (encrypted_length - 16) encrypted_length in
    let cipher = create_decipheriv (require_crypto "crypto") key iv in
    cipher_set_auth_tag cipher tag;
    let first = cipher_update cipher ciphertext in
    let final = cipher_final cipher in
    Node_buffer.concat [| first; final |]
