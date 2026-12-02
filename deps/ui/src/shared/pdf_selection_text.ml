(* cljs fix-selection-text-breakline *)
let normalize (text : string) =
  if String.trim text = "" then ""
  else
    let sp = "|#|" in
    let s = text in
    let b = Buffer.create (String.length s) in
    (* [\r\n]+ -> "|#|" *)
    let i = ref 0 in
    while !i < String.length s do
      let c = s.[!i] in
      if c = '\r' || c = '\n' then (
        while !i < String.length s && (s.[!i] = '\r' || s.[!i] = '\n') do
          incr i
        done;
        Buffer.add_string b sp)
      else (
        Buffer.add_char b c;
        incr i)
    done;
    let s = Buffer.contents b in
    (* "-|#|" -> "" (hyphen line-wrap) *)
    let s =
      let b = Buffer.create (String.length s) in
      let rec go i =
        if i < String.length s then
          if
            s.[i] = '-'
            && i + 3 < String.length s
            && String.sub s (i + 1) 3 = sp
          then go (i + 4)
          else (
            Buffer.add_char b s.[i];
            go (i + 1))
      in
      go 0;
      Buffer.contents b
    in
    (* "|#|([a-zA-Z_])" -> " $1"; remaining "|#|" -> "" *)
    let b = Buffer.create (String.length s) in
    let rec go i =
      if i + 3 <= String.length s && String.sub s i 3 = sp then
        if i + 3 < String.length s then (
          let c = s.[i + 3] in
          if
            (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_'
          then Buffer.add_string b (" " ^ String.make 1 c)
          else Buffer.add_char b c;
          go (i + 4))
        else go (i + 3)
      else if i < String.length s then (
        Buffer.add_char b s.[i];
        go (i + 1))
    in
    go 0;
    Buffer.contents b
