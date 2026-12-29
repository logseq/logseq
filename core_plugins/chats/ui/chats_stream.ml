(* Supply an ephemeral closing fence to the parser only, never to storage. *)
let close_fence source =
  let fence = ref None in
  String.split_on_char '\n' source |> List.iter (fun raw ->
    let line = String.trim raw in
    if String.length line >= 3 && (line.[0] = '`' || line.[0] = '~') then begin
      let n = ref 1 in
      while !n < String.length line && line.[!n] = line.[0] do incr n done;
      match !fence with
      | None when !n >= 3 -> fence := Some (String.sub line 0 !n)
      | Some mark when !n = String.length line && String.starts_with ~prefix:mark line -> fence := None
      | _ -> ()
    end);
  match !fence with None -> source | Some mark -> source ^ "\n" ^ mark

(* During streaming only the unfinished suffix needs another parse. Keep
   completed chunks at paragraph boundaries outside code fences. Completion
   renders the provider's exact answer as a single Markdown document. *)
type t = { tail: Buffer.t; mutable chunks: string list; mutable published: int }

let create () = {tail=Buffer.create 2048; chunks=[]; published=0}
let reset t = Buffer.reset t.tail; t.chunks <- []; t.published <- 0

let append t delta =
  Buffer.add_string t.tail delta;
  let size = Buffer.length t.tail in
  t.published = 0 || size - t.published >= max 256 (t.published / 8)

let snapshot t =
  let tail = Buffer.contents t.tail in
  let size = String.length tail in
  let rec boundary i =
    if i < 2048 then None
    else if tail.[i] = '\n' && tail.[i-1] = '\n' then Some (i+1)
    else boundary (i-1) in
  (match boundary (size-1) with
   | Some pos ->
       let prefix = String.sub tail 0 pos in
       if close_fence prefix = prefix then begin
         t.chunks <- prefix :: t.chunks;
         Buffer.clear t.tail;
         Buffer.add_substring t.tail tail pos (size-pos)
       end
   | None -> ());
  t.published <- Buffer.length t.tail;
  let current = if t.published = size then tail else Buffer.contents t.tail in
  List.rev_append t.chunks (if current = "" then [] else [current])
