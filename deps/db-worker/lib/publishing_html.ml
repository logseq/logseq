(* Faithful port of deps/publishing/src/logseq/publishing/html.cljs —
   the index.html builder behind build-publishing-html.

   init() wiring: none — called by Endpoint_publish. *)

open Datascript

(* cljs escape-html — copied from hiccup but tweaked for publish usage.
   The logseq____ prefix is intentional: the client unescapes it. *)
let escape_html (text : string) : string =
  let b = Buffer.create (String.length text) in
  String.iter (fun c -> match c with
    | '&' -> Buffer.add_string b "logseq____&amp;"
    | '<' -> Buffer.add_string b "logseq____&lt;"
    | '>' -> Buffer.add_string b "logseq____&gt;"
    | '"' -> Buffer.add_string b "logseq____&quot;"
    | '\'' -> Buffer.add_string b "logseq____&apos;"
    | c -> Buffer.add_char b c) text;
  Buffer.contents b

(* cljs html — vectors are [tag attrs? & elts], maps are attr maps
   (nil values skipped), seqs join with " ", anything else is str. *)
type html_node =
  | Hvec of html_node list
  | Hmap of (string * string option) list
  | Hseq of html_node list
  | Hstr of string

let rec html (v : html_node) : string =
  match v with
  | Hvec (tag :: rest) -> (
      let tag_name = match tag with Hstr s -> s | _ -> "" in
      let attrs, elts =
        match rest with
        | Hmap kvs :: rest' -> (Hmap kvs, rest')
        | _ -> (Hmap [], rest)
      in
      Printf.sprintf "<%s%s>%s</%s>\n" tag_name (html attrs)
        (html (Hseq elts)) tag_name)
  | Hvec [] -> ""
  | Hmap kvs ->
      String.concat ""
        (List.filter_map
           (fun (k, v) ->
             match v with
             | Some s -> Some (Printf.sprintf " %s=\"%s\"" k s)
             | None -> None)
           kvs)
  | Hseq xs -> String.concat " " (List.map html xs)
  | Hstr s -> s

let json_string_of (s : string) : string =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | '\b' -> Buffer.add_string b "\\b"
      | '\012' -> Buffer.add_string b "\\f"
      | c when Char.code c < 0x20 ->
          Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let opt_str (m : Sqlite_build.BM.t) (k : string) : string option =
  match Sqlite_build.bm_get_opt m k with
  | Some (String s) -> Some s
  | _ -> None

(* cljs publishing-html *)
let publishing_html (transit_db : string) (app_state : value)
    (options : value) : string =
  let m = Sqlite_build.bm_of_value options in
  let name' = opt_str m "name" in
  let icon = Option.value ~default:"static/img/logo.png" (opt_str m "icon") in
  (* cljs (or alias name') — nil project/title/description mean the html
     attr is skipped, not rendered empty *)
  let project =
    match opt_str m "alias" with
    | Some a -> Some a
    | None -> name'
  in
  let title = opt_str m "title" in
  let description = opt_str m "description" in
  let url = opt_str m "url" in
  let app_state_str = Ds_wire.edn_of_transit (Ds_wire.transit_of_value app_state) in
  let head =
    Hvec
      [ Hstr "head"
      ; Hvec [ Hstr "meta"; Hmap [ "charset", Some "utf-8" ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap
              [ ( "content"
                , Some
                    "minimum-scale=1, initial-scale=1, width=device-width, \
                     shrink-to-fit=no" )
              ; "name", Some "viewport" ] ]
      ; Hvec
          [ Hstr "link"
          ; Hmap
              [ "type", Some "text/css"; "href", Some "static/css/style.css"
              ; "rel", Some "stylesheet" ] ]
      ; Hvec
          [ Hstr "link"
          ; Hmap
              [ "type", Some "text/css"; "href", Some "static/css/custom.css"
              ; "rel", Some "stylesheet" ] ]
      ; Hvec
          [ Hstr "link"
          ; Hmap
              [ "type", Some "text/css"; "href", Some "static/css/export.css"
              ; "rel", Some "stylesheet" ] ]
      ; Hvec
          [ Hstr "link"
          ; Hmap
              [ "href", Some icon; "type", Some "image/png"
              ; "rel", Some "shortcut icon" ] ]
      ; Hvec
          [ Hstr "link"
          ; Hmap
              [ "href", Some icon; "sizes", Some "192x192"
              ; "rel", Some "shortcut icon" ] ]
      ; Hvec
          [ Hstr "link"
          ; Hmap
              [ "href", Some icon; "rel", Some "apple-touch-icon" ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap [ "name", Some "apple-mobile-web-app-title"; "content", project ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap [ "name", Some "apple-mobile-web-app-capable"; "content", Some "yes" ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap [ "name", Some "apple-touch-fullscreen"; "content", Some "yes" ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap
              [ "name", Some "apple-mobile-web-app-status-bar-style"
              ; "content", Some "black-translucent" ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap [ "name", Some "mobile-web-app-capable"; "content", Some "yes" ] ]
      ; Hvec
          [ Hstr "meta"; Hmap [ "content", title; "property", Some "og:title" ] ]
      ; Hvec
          [ Hstr "meta"; Hmap [ "content", Some "site"; "property", Some "og:type" ] ]
      ; (match url with
         | Some u ->
             Hvec [ Hstr "meta"; Hmap [ "content", Some u; "property", Some "og:url" ] ]
         | None -> Hstr "")
      ; Hvec
          [ Hstr "meta"; Hmap [ "content", Some icon; "property", Some "og:image" ] ]
      ; Hvec
          [ Hstr "meta"
          ; Hmap [ "content", description; "property", Some "og:description" ] ]
      ; Hvec [ Hstr "title"; Hstr (Option.value ~default:"" title) ]
      ; Hvec
          [ Hstr "meta"; Hmap [ "content", project; "property", Some "og:site_name" ] ]
      ; Hvec [ Hstr "meta"; Hmap [ "description", description ] ] ]
  in
  let body =
    Hvec
      [ Hstr "body"
      ; Hvec [ Hstr "div"; Hmap [ "id", Some "root" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hstr
              ("window.logseq_db="
               ^ json_string_of (escape_html transit_db)) ]
      ; Hvec
          [ Hstr "script"
          ; Hstr ("window.logseq_state=" ^ json_string_of app_state_str) ]
      ; Hvec
          [ Hstr "script"; Hmap [ "type", Some "text/javascript" ]
          ; Hstr
              "// Single Page Apps for GitHub Pages\n      // https://github.com/rafgraph/spa-github-pages\n      // Copyright (c) 2016 Rafael Pedicini, licensed under the MIT License\n      // ----------------------------------------------------------------------\n      // This script checks to see if a redirect is present in the query string\n      // and converts it back into the correct url and adds it to the\n      // browser's history using window.history.replaceState(...),\n      // which won't cause the browser to attempt to load the new url.\n      // When the single page app is loaded further down in this file,\n      // the correct url will be waiting in the browser's history for\n      // the single page app to route accordingly.\n      (function(l) {\n        if (l.search) {\n          var q = {};\n          l.search.slice(1).split('&').forEach(function(v) {\n            var a = v.split('=');\n            q[a[0]] = a.slice(1).join('=').replace(/~and~/g, '&');\n          });\n          if (q.p !== undefined) {\n            window.history.replaceState(null, null,\n              l.pathname.slice(0, -1) + (q.p || '') +\n              (q.q ? ('?' + q.q) : '') +\n              l.hash\n            );\n          }\n        }\n      }(window.location))" ]
      ; Hvec [ Hstr "script"; Hmap [ "src", Some "static/js/magic_portal.js" ] ]
      ; Hseq (List.map (fun filename ->
          Hvec [ Hstr "script"; Hmap [ "src", Some ("static/js/" ^ filename) ] ])
          [ "photoswipe.umd.min.js"
          ; "photoswipe-lightbox.umd.min.js"; "purify.js"
          ; "icon-data.js"; "emoji-data.js"; "marked.umd.js" ])
      ; Hvec [ Hstr "script"; Hmap [ "type", Some "module"; "src", Some "static/js/main.js" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hmap [ "defer", Some "true"; "src", Some "static/js/interact.min.js" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hmap [ "defer", Some "true"; "src", Some "static/js/highlight.min.js" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hmap [ "defer", Some "true"; "src", Some "static/js/katex.min.js" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hmap
              [ "defer", Some "true"; "type", Some "module"
              ; "src", Some "static/js/pdfjs/pdf.mjs" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hmap [ "defer", Some "true"; "type", Some "module"; "src", Some "static/js/pdfjs/pdf_viewer.mjs" ] ]
      ; Hvec
          [ Hstr "script"
          ; Hmap [ "defer", Some "true"; "src", Some "static/js/html2canvas.min.js" ] ]

      ; Hvec
          [ Hstr "script"
          ; Hmap [ "defer", Some "true"; "src", Some "static/js/custom.js" ] ] ]
  in
  "<!DOCTYPE html>\n" ^ html (Hseq [ head; body ])

(* ---------- standalone single-file export ----------

   Static rendering of the already privacy-filtered db: no scripts, no
   external runtime, pages as anchored sections. Page references inside
   block content serialize to "#/page/<encoded>" links (the Export_markup_impl
   fallback prefix when no graph-name option is set), so emitting the same
   encoded anchor as each section id makes internal navigation work over
   file:// without JavaScript. Asset references stay ../assets/<name>; the
   host embeds the public asset bytes before saving the file. *)

let escape_text (b : Buffer.t) (s : string) : unit =
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | c -> Buffer.add_char b c)
    s

let escape_attr (b : Buffer.t) (s : string) : unit =
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | c -> Buffer.add_char b c)
    s

(* System colors inside color-scheme adapt to light and dark mode without
   per-theme rules. *)
let standalone_css =
  ":root{color-scheme:light dark}body{font-family:-apple-system,BlinkMacSystemFont,\"Segoe UI\",Helvetica,Arial,sans-serif;line-height:1.65;max-width:44rem;margin:0 auto;padding:2rem 1.25rem}img,video{max-width:100%;height:auto}pre{overflow-x:auto;padding:.75rem 1rem}code{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.92em}blockquote{margin-inline-start:0;padding-inline-start:1rem;border-inline-start:3px solid ButtonBorder}.site-nav ul{list-style:none;padding-inline-start:0;columns:2}.site-nav li{break-inside:avoid}section{border-top:1px solid ButtonBorder;margin-top:1.5rem;padding-top:.5rem}a{text-decoration:none}a:hover{text-decoration:underline}"

let standalone_anchor (title : string) : string =
  "/page/" ^ Common_util.encode_uri_component title

(* Pages rendered as sections: entities with block/name, minus built-in
   pages other than the user-facing ones — the same selection rule as
   Export_file.get_all_page_content. The db is already privacy-filtered,
   so every page found here is public content. *)
let standalone_pages (db : db) : entity list =
  datoms db Avet ~a:"block/name" ()
  |> Seq.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
  |> List.of_seq
  |> List.filter (fun ent ->
       (not (Ldb.built_in ent))
       || List.mem
            (Option.value ~default:"" (Ldb.string_value ent "block/title"))
            Ldb.built_in_pages_names)
  |> List.stable_sort (fun (a : entity) (b : entity) ->
       compare
         (Option.value ~default:"" (Ldb.string_value a "block/name"))
         (Option.value ~default:"" (Ldb.string_value b "block/name")))

let render_standalone_page (db : db) (page : entity) : string =
  match Ldb.uuid_value page "block/uuid" with
  | None -> ""
  | Some uuid ->
      Worker_export.export_blocks_as_format db (Uuid uuid)
        Worker_export.Format_html (Map [Keyword "include-page-properties?", Bool true])
        (Map [Keyword "link-attachments?", Bool true])

(* Resolve UUID references and navigation against the same names. The
   disambiguated titles exist only in this immutable publishing snapshot. *)
let unique_page_titles db pages =
  let used = Hashtbl.create 32 in
  let titles = List.filter_map (fun (page : entity) ->
      Option.map (fun title -> page.id, title) (Ldb.string_value page "block/title")) pages in
  List.iter (fun (_, title) -> Hashtbl.replace used title 0) titles;
  let updates = List.filter_map (fun (id, title) ->
    let rec available n =
      let label = Printf.sprintf "%s (%d)" title n in
      if Hashtbl.mem used label then available (n + 1)
      else (Hashtbl.add used label 1; Hashtbl.replace used title n; label) in
    match Hashtbl.find used title with
    | 0 -> Hashtbl.replace used title 1; None
    | count -> Some (Add (Entity_id id, "block/title", String (available (count + 1))))) titles in
  if updates = [] then db else Datascript.db_with updates db

let standalone_document (db : db) ~(graph : string) : string =
  let pages = standalone_pages db in
  let db = unique_page_titles db pages in
  let aliases = Hashtbl.create 16 in
  let visible = Hashtbl.create 32 in
  List.iter (fun (page : entity) -> Hashtbl.add visible page.id ()) pages;
  let titled =
    List.filter_map (fun (page : entity) ->
      let page = Option.get (Ldb.ent_of_id db page.id) in
      match Ldb.string_value page "block/title" with
      | Some title when Unicode.trim title <> "" ->
          let anchor = standalone_anchor title in
          (match Ldb.get_alias_source_page db page.id with
           | Some source when Hashtbl.mem visible source.id && Ldb.get_children page = []
                              && Ldb.get_alias_source_page db source.id = None ->
               Hashtbl.add aliases source.id anchor;
               None
           | _ -> Some (page, title, anchor))
      | _ -> None) pages
  in
  let b = Buffer.create 8192 in
  Buffer.add_string b
    "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\"/>\n<meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'none'; object-src 'none'; base-uri 'none'; frame-src 'none'; form-action 'none'\"/>\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"/>\n<title>";
  escape_text b graph;
  Buffer.add_string b "</title>\n<style>";
  Buffer.add_string b standalone_css;
  Buffer.add_string b "</style>\n</head>\n<body>\n<header>\n<h1>";
  escape_text b graph;
  Buffer.add_string b "</h1>\n<nav class=\"site-nav\">\n<ul>\n";
  List.iter
    (fun (_, title, anchor) ->
      Buffer.add_string b "<li><a href=\"#";
      escape_attr b anchor;
      Buffer.add_string b "\">";
      escape_text b title;
      Buffer.add_string b "</a></li>\n")
    titled;
  Buffer.add_string b "</ul>\n</nav>\n</header>\n<main>\n";
  List.iter
    (fun ((page : entity), title, anchor) ->
      List.iter (fun alias ->
        Buffer.add_string b "<span id=\"";
        escape_attr b alias;
        Buffer.add_string b "\"></span>\n") (Hashtbl.find_all aliases page.id);
      Buffer.add_string b "<section id=\"";
      escape_attr b anchor;
      Buffer.add_string b "\">\n<h2><a href=\"#";
      escape_attr b anchor;
      Buffer.add_string b "\">";
      escape_text b title;
      Buffer.add_string b "</a></h2>\n";
      Buffer.add_string b (render_standalone_page db page);
      Buffer.add_string b "\n</section>\n")
    titled;
  Buffer.add_string b "</main>\n</body>\n</html>\n";
  Buffer.contents b

(* cljs build-html *)
let build_html (db : db) (options : value) : value =
  let m = Sqlite_build.bm_of_value options in
  let repo = opt_str m "repo" in
  let app_state = Sqlite_build.bm_get m "app-state" in
  let repo_config = Sqlite_build.bm_of_value (Sqlite_build.bm_get m "repo-config") in
  let html_options = Sqlite_build.bm_get m "html-options" in
  let dev = Sqlite_build.truthy (Sqlite_build.bm_get m "dev?") in
  let all_pages_public =
    match Sqlite_build.bm_get_opt repo_config "publishing/all-pages-public?" with
    | Some v -> Sqlite_build.truthy v
    | None -> Sqlite_build.truthy (Sqlite_build.bm_get repo_config "all-pages-public?")
  in
  let db', asset_filenames' =
    if all_pages_public then Publishing_db.clean_export db
    else Publishing_db.filter_only_public_pages_and_blocks db
  in
  let asset_filenames = List.filter (fun s -> s <> "") asset_filenames' in
  if dev then
    Printf.printf "Exporting %d of %d datoms and %d asset(s)...\n%!"
      (List.length (List.of_seq (datoms db' Eavt ())))
      (List.length (List.of_seq (datoms db Eavt ())))
      (List.length asset_filenames);
  let raw_html =
    if Sqlite_build.truthy (Sqlite_build.bm_get m "standalone?") then
      (* Single-file export for the UI download path — the transit shell
         and app state belong only to the interactive CLI site. *)
      let graph =
        match repo with
        | Some r -> Common_config.strip_leading_db_version_prefix r
        | None -> "Logseq"
      in
      standalone_document db' ~graph
    else
      let db_str =
        Transit_codec.to_string
          (Ds_wire.transit_of_serializable_db (Datascript.serializable db'))
      in
      (* cljs (assoc app-state :git/current-repo repo :config {repo repo-config}) *)
      let state =
        let m' = Sqlite_build.bm_of_value app_state in
        let m' =
          match repo with
          | Some r ->
              let m' =
                Sqlite_build.BM.put m' "git/current-repo" (String r)
              in
              Sqlite_build.BM.put m' "config"
                (Map [ String r, Sqlite_build.map_of_bm repo_config ])
          | None -> m'
        in
        Sqlite_build.map_of_bm m'
      in
      publishing_html db_str state html_options
  in
  Map
    [ Keyword "html", String raw_html
    ; Keyword "asset-filenames",
      Vector (List.map (fun s -> String s) asset_filenames) ]
