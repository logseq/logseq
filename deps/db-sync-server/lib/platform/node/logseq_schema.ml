open Datascript

let attr ?(cardinality = One) ?unique ?(indexed = false) ?value_type () =
  { cardinality
  ; unique
  ; indexed
  ; is_component = false
  ; no_history = false
  ; doc = None
  ; value_type
  ; tuple_attrs = None
  ; tuple_types = None
  }

let schema =
  [ "db/ident", attr ~unique:Identity ()
  ; "kv/value", attr ()
  ; "block/uuid", attr ~unique:Identity ()
  ; "block/parent", attr ~indexed:true ~value_type:RefType ()
  ; "block/order", attr ~indexed:true ()
  ; "block/collapsed?", attr ()
  ; "block/page", attr ~indexed:true ~value_type:RefType ()
  ; "block/refs", attr ~cardinality:Many ~value_type:RefType ()
  ; "block/tags", attr ~cardinality:Many ~value_type:RefType ()
  ; "block/link", attr ~indexed:true ~value_type:RefType ()
  ; "block/alias", attr ~cardinality:Many ~indexed:true ~value_type:RefType ()
  ; "block/created-at", attr ~indexed:true ()
  ; "block/updated-at", attr ~indexed:true ()
  ; "block/name", attr ~indexed:true ()
  ; "block/title", attr ~indexed:true ()
  ; "block/journal-day", attr ~indexed:true ()
  ; "block/tx-id", attr ()
  ; "block/closed-value-property", attr ~cardinality:Many ~value_type:RefType ()
  ; "file/path", attr ~unique:Identity ()
  ; "file/content", attr ()
  ; "file/created-at", attr ()
  ; "file/last-modified-at", attr ()
  ; "file/size", attr ()
  ]
