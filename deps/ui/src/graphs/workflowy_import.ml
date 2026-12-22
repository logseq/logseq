type outline = { text : string; note : string option; complete : bool; children : outline list }

let markdown text =
  List.fold_left (fun s (pat, rep) -> Str_util.replace_all s ~pat ~rep) text
    ["<b>", "**"; "</b>", "**"; "<i>", "*"; "</i>", "*";
     "<s>", "~~"; "</s>", "~~"; "<br>", "\n"; "<br/>", "\n"]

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
    if String.trim content = "" && children = [] then None
    else Some (Map ((kw "block/title", String content) ::
                    (kw "build/children", Array children) :: status))
  in
  let blocks = List.filter_map block outlines in
  if String.trim title = "" || blocks = [] then invalid_arg "Empty Workflowy outline";
  Map [kw "pages-and-blocks", Array [
    Map [kw "page", Map [kw "block/title", String title];
         kw "blocks", Array blocks]]]
