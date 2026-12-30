type outline = { text : string; note : string option; complete : bool; children : outline list }

(* The renderer already handles nested inline emphasis tags. Only convert
   Workflowy links and line breaks, which have different inline syntax. *)
let markdown text =
  let text = text |> Str_util.replace_all ~pat:"<br>" ~rep:"\n"
                  |> Str_util.replace_all ~pat:"<br/>" ~rep:"\n" in
  let out = Buffer.create (String.length text) in
  let rec loop start =
    match Str_util.index_from text start "<a " with
    | None -> Buffer.add_substring out text start (String.length text - start)
    | Some i ->
        match Str_util.index_from text (i + 3) "</a>" with
        | None -> Buffer.add_substring out text start (String.length text - start)
        | Some j ->
            Buffer.add_substring out text start (i - start);
            let anchor = String.sub text i (j - i + 4) in
            let link =
              let ( let* ) = Option.bind in
              let* stop = String.index_opt anchor '>' in
              let tag = String.sub anchor 0 stop in
              let* key = Str_util.index_of tag " href=" in
              let quote = key + 6 in
              if quote >= stop || not (String.contains "\"'" tag.[quote]) then None
              else
                let* end_quote = String.index_from_opt tag (quote + 1) tag.[quote] in
                let href = String.sub tag (quote + 1) (end_quote - quote - 1) in
                let label = String.sub anchor (stop + 1) (j - i - stop - 1) in
                if List.exists (fun prefix -> String.starts_with ~prefix href)
                     ["https://"; "http://"; "mailto:"]
                then Some ("[" ^ label ^ "](" ^ href ^ ")")
                else None
            in
            Buffer.add_string out (Option.value link ~default:anchor);
            loop (j + 4)
  in
  loop 0;
  Buffer.contents out

let convert ~title outlines =
  let open Wire in
  let rec block {text; note; complete; children} =
    let children = List.filter_map block children in
    let content = match note with
      | Some value when value <> "" -> text ^ "\n" ^ value
      | _ -> text
    in
    let content = markdown content in
    let status = if not complete then [] else
        [kw "build/properties",
         Map [kw "logseq.property/status", kw "logseq.property/status.done"];
         kw "build/tags", Set [kw "logseq.class/Task"]]
    in
    if not complete && String.trim content = "" && children = [] then None
    else Some (Map ((kw "block/title", String content) ::
                    (kw "build/children", Array children) :: status))
  in
  let blocks = List.filter_map block outlines in
  if String.trim title = "" || blocks = [] then invalid_arg "Empty Workflowy outline";
  Map [kw "pages-and-blocks", Array [
    Map [kw "page", Map [kw "block/title", String title];
         kw "blocks", Array blocks]]]
