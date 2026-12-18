(** Validation and typed decoding for db-sync protocol boundaries.

    Typed protocol values are constructed only by decoders or by explicit
    projections between typed values. Consumers may match and read them,
    but cannot synthesize unchecked envelopes outside this module. Private
    constructors preserve the decoder-validated shape of positions and
    UUID-bearing fields. *)

exception Coerce_error of string * Wire.t

type journal_tx_message = private
  { journal_tx_position : int
  ; journal_tx_payload : string
  ; journal_tx_id : string option
  ; journal_tx_outliner_op : string option
  }

type journal_page_message = private
  { journal_page_position : int
  ; journal_page_checksum : string option
  ; journal_page_head_position : int option
  ; journal_page_txs : journal_tx_message list
  }

type tx_batch_ok_message = private
  { tx_batch_position : int
  ; tx_batch_checksum : string option
  ; tx_batch_txs : journal_tx_message list
  ; tx_batch_t_before : int
  }

type user_presence_message = private
  { user_presence_user_id : string
  ; user_presence_email : string option
  ; user_presence_username : string option
  ; user_presence_name : string option
  ; user_presence_editing_block_uuid : string option
  }

type tx_reject_reason =
  | Reject_stale
  | Reject_empty_tx_data
  | Reject_invalid_tx
  | Reject_invalid_t_before
  | Reject_db_transact_failed
  | Reject_snapshot_upload_in_progress

type tx_reject_message = private
  { tx_reject_reason : tx_reject_reason
  ; tx_reject_position : int option
  ; tx_reject_error_detail : string option
  ; tx_reject_retryable : bool option
  ; tx_reject_data : string option
  ; tx_reject_success_tx_ids : string list option
  ; tx_reject_failed_tx_id : string option
  ; tx_reject_missing_block_uuids : string list option
  ; tx_reject_checksum : string option
  }

type tx_receipt_message = private
  { receipt_tx_id : string
  ; receipt_position : int
  }

type tx_receipts_page = private
  { receipts_through : int
  ; receipts_entries : tx_receipt_message list
  }

type server_message = private
  | Hello of
      { hello_position : int
      ; hello_checksum : string option
      }
  | Online_users of { online_user_entries : user_presence_message list }
  | Presence of
      { presence_user_id : string
      ; presence_editing_block_uuid : string option
      }
  | Pull_ok of journal_page_message
  | Tx_batch_ok of tx_batch_ok_message
  | Changed of { changed_position : int }
  | Tx_reject of tx_reject_message
  | Pong
  | Server_error of { server_error_message : string }

val string_of_tx_reject_reason : tx_reject_reason -> string
val journal_page_of_tx_batch : tx_batch_ok_message -> journal_page_message
val tx_receipts_page : Wire.t -> tx_receipts_page
val ws_client_message : Wire.t -> Wire.t
val ws_server_message : Wire.t -> server_message
val http_request_coercer : string -> (Wire.t -> Wire.t) option
val http_response_coercer : string -> (Wire.t -> Wire.t) option
