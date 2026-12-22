open Promise_ext

type destination = Page of string | Asset of string

(* Notion appends a space and the page's 32-digit identifier. Only strip
   that suffix so ordinary numbers and whitespace inside titles survive. *)
let page_title path =
  let name = Filename.remove_extension (Filename.basename path) in
  let stem, identified = match String.rindex_opt name ' ' with
    | Some i when i > 0 && String.length name - i = 33 &&
        String.for_all (function '0'..'9' | 'A'..'F' | 'a'..'f' -> true | _ -> false)
          (String.sub name (i + 1) 32) -> String.sub name 0 i, true
    | _ -> name, false
  in
  match String.trim stem with
  | "" | "." | ".." -> invalid_arg "Empty Notion title"
  | title -> title, identified

let relative_path from target =
  let parent = Filename.dirname from in
  let rec resolve acc = function
    | [] -> Some (String.concat "/" (List.rev acc))
    | "." :: rest -> resolve acc rest
    | ".." :: rest ->
        (match acc with [] -> None | _ :: tail -> resolve tail rest)
    | name :: rest -> resolve (name :: acc) rest
  in
  let base = if parent = "." then [] else List.rev (String.split_on_char '/' parent) in
  resolve base (String.split_on_char '/' target)

let link_target destinations from href =
  if String.contains href ':' || String.starts_with ~prefix:"/" href then None
  else
    let path = List.hd (String.split_on_char '#' href) in
    let decoded = try Ui_services.nav_decode_uri path with _ -> path in
    Option.bind (relative_path from decoded) (Hashtbl.find_opt destinations)

(* Keep literal examples intact, including fenced blocks and inline code. *)
let outside_code rewrite text =
  let n = String.length text in
  let out = Buffer.create n in
  let rec loop start =
    match String.index_from_opt text start '`' with
    | None -> Buffer.add_string out (rewrite (String.sub text start (n - start)))
    | Some first ->
        Buffer.add_string out (rewrite (String.sub text start (first - start)));
        let rec skip i = if i < n && text.[i] = '`' then skip (i + 1) else i in
        let next = skip first in
        let marker = String.sub text first (next - first) in
        match Str_util.index_from text next marker with
        | None -> Buffer.add_substring out text first (n - first)
        | Some last ->
            let stop = last + String.length marker in
            Buffer.add_substring out text first (stop - first);
            loop stop
  in
  if not (String.contains text '`') then rewrite text
  else (loop 0; Buffer.contents out)

let rewrite_links destinations path text =
  let result = Buffer.create (String.length text) in
  let rec copy start =
    match Str_util.index_from text start "](" with
    | None -> Buffer.add_substring result text start (String.length text - start)
    | Some i ->
        match String.index_from_opt text (i + 2) ')' with
        | None -> Buffer.add_substring result text start (String.length text - start)
        | Some j ->
            let target = String.sub text (i + 2) (j - i - 2) in
            let label = String.rindex_from_opt text i '[' in
            (match link_target destinations path target, label with
             | Some (Page title), Some l when l >= start ->
                 Buffer.add_substring result text start (l - start);
                 let caption = String.sub text (l + 1) (i - l - 1) in
                 if caption = title || caption = "" then Buffer.add_string result ("[[" ^ title ^ "]]")
                 else Buffer.add_string result ("[" ^ caption ^ "]([[" ^ title ^ "]])")
             | Some (Asset name), _ ->
                 Buffer.add_substring result text start (i + 2 - start);
                 Buffer.add_string result ("../assets/" ^ name ^ ")")
             | _ -> Buffer.add_substring result text start (j + 1 - start));
            copy (j + 1)
  in
  copy 0;
  Buffer.contents result

let entries archive =
  let size = ref 0 in
  Zip.checked_entries archive |> List.filter (fun (entry : Zip.zip_entry) ->
      let path = entry.e_name in
      if String.ends_with ~suffix:"/" path || String.starts_with ~prefix:"__MACOSX/" path
         || Filename.basename path = ".DS_Store" then false
      else begin
        if not (Str_util.valid_relative_path path) || entry.e_size < 0 ||
           entry.e_size > 512 * 1024 * 1024 - !size then invalid_arg "Invalid Notion ZIP entry";
        size := !size + entry.e_size;
        true
      end)

let files ~read archive =
  let* () = Js.Promise.resolve () in
  let* archive, entries = match entries archive with
    | [part] when Filename.extension part.e_name = ".zip" ->
        let* inner = read archive part in
        Js.Promise.resolve (inner, entries inner)
    | items -> Js.Promise.resolve (archive, items)
  in
  let destinations = Hashtbl.create (List.length entries) in
  let titles = Hashtbl.create 32 in
  let next_suffix = Hashtbl.create 32 in
  let rec unique stem number =
    let title = if number = 1 then stem else Printf.sprintf "%s (%d)" stem number in
    let key = Sdk_util.page_name_sanity_lc title in
    if Hashtbl.mem titles key then unique stem (number + 1)
    else begin
      Hashtbl.add titles key ();
      Hashtbl.replace next_suffix (Sdk_util.page_name_sanity_lc stem) (number + 1);
      title
    end
  in
  List.iteri (fun i (entry : Zip.zip_entry) ->
      let path = entry.e_name in
      if Hashtbl.mem destinations path then invalid_arg "Duplicate ZIP entry";
      let ext = String.lowercase_ascii (Filename.extension path) in
      let asset () = Asset (Printf.sprintf "notion-%d%s" (i + 1) ext) in
      let dest = match ext with
        | ".md" | ".csv" ->
            let stem, identified = page_title path in
            (* Uploaded text files in a page folder lack Notion's page id.
               Keep their original bytes, including non-UTF-8 attachments. *)
            if not identified && String.contains path '/' then asset ()
            else
              let number = Option.value
                  (Hashtbl.find_opt next_suffix (Sdk_util.page_name_sanity_lc stem)) ~default:1 in
              Page (unique stem number)
        | _ -> asset ()
      in
      Hashtbl.add destinations path dest) entries;
  if Hashtbl.length titles = 0 then invalid_arg "No Markdown or CSV pages";
  let rec collect acc = function
    | [] -> Js.Promise.resolve (Wire.Array (List.rev acc))
    | (entry : Zip.zip_entry) :: tail ->
        let path = entry.e_name in
        let* content = read archive entry in
        let output, fields = match Hashtbl.find destinations path with
          | Page title ->
              if not (String.is_valid_utf_8 content) then invalid_arg "Invalid Notion UTF-8";
              let text = Platform.decode_utf8_bytes content in
              let markdown =
                if String.lowercase_ascii (Filename.extension path) = ".csv"
                then Notion_csv.to_markdown text
                else outside_code (rewrite_links destinations path) text
              in
              (* The file graph reader parses dots as namespace separators
                 before decoding percent escapes. *)
              let filename = title |> Str_util.replace_all ~pat:"%" ~rep:"%25"
                                   |> Str_util.replace_all ~pat:"." ~rep:"%2E" in
              "pages/" ^ filename ^ ".md", [Wire.kw "file/content", Wire.String markdown]
          | Asset name ->
              "assets/" ^ name, [Wire.kw "asset/payload", Wire.Binary content;
                                 Wire.kw "asset/size", Wire.Int (String.length content)]
        in
        collect (Wire.Map ((Wire.kw "path", Wire.String output) :: fields) :: acc) tail
  in
  collect [] entries
