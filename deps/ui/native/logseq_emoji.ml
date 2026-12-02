(* logseq-em-emoji — native twin: emits the generic logseq-em-emoji
   element so the host-side wire shape stays identical (attrs JSON
   carrying id + data-emoji); no dedicated schema is registered. *)
let identifier = "logseq-em-emoji"

let el ?key ?(data_attrs = []) ~name () : Lui_elements.t =
  let ch =
    match (try Emoji_mart.emoji_char name with _ -> None) with
    | Some c -> c
    | None -> ""
  in
  let ext_props =
    if ch = "" || data_attrs = [] then []
    else [ "data-attrs", Lui_protocol.StringValue (Lui_protocol.data_attrs_encode data_attrs) ] in
  Logseq_el.el ?key ~tag:"em-emoji" ~text:ch ~ext_props
    ~attrs:[ ("id", name); ("data-emoji", ch) ]
    []
