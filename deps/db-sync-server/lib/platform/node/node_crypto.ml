type crypto
type hash

external require_crypto : string -> crypto = "require"
external random_bytes : crypto -> int -> Node_buffer.t = "randomBytes" [@@mel.send]
external create_hash : crypto -> string -> hash = "createHash" [@@mel.send]
external hash_update : hash -> string -> hash = "update" [@@mel.send]
external hash_digest_hex : hash -> (_[@mel.as "hex"]) -> string = "digest" [@@mel.send]

let random_hex size = Node_buffer.to_hex (random_bytes (require_crypto "crypto") size)

let sha256_hex value =
  hash_digest_hex (hash_update (create_hash (require_crypto "crypto") "sha256") value)
