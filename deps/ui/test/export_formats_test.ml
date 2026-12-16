(* Pure serializer contract tests for page export formatting. *)

open Test_check

let indent_unit = "\t"

let opml_body content =
  Export_formats.opml ~title:"untitled" ~indent_unit content

let opml_body_with_removals removals content =
  Export_formats.opml ~title:"untitled" ~indent_unit ~removals content

let html_body content = Export_formats.html ~indent_unit content

let opml_wrapper body =
  "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>untitled</title>\n  </head>\n  <body>\n"
  ^ body ^ "  </body>\n</opml>"

let test_structured_block_parity () =
  let quote_content = "- > line one\n  > line two" in
  eqs "markdown quote OPML"
    (opml_wrapper "    <outline text=\" line one line two \"/>\n")
    (opml_body quote_content);
  eqs "markdown quote HTML"
    "<ul>\n  <li>\n    <blockquote>\n      <p>line one<br/>line two<br/></p>\n    </blockquote>\n  </li>\n</ul>"
    (html_body quote_content);

  let table_content = "- | a | b |\n  |---|---|\n  | 1 | 2 |" in
  eqs "pipe table OPML keeps table content out"
    (opml_wrapper "    <outline text=\"\"/>\n")
    (opml_body table_content);

  let raw_html_content = "- <u>inline html</u> end" in
  eqs "leading raw HTML block OPML keeps only trailing text"
    (opml_wrapper "    <outline text=\" end\"/>\n")
    (opml_body raw_html_content);
  eqs "leading raw HTML block HTML keeps trailing paragraph"
    "<ul>\n  <li>\n    <p> end</p>\n  </li>\n</ul>"
    (html_body raw_html_content);

  let inline_html_content = "- before <u>inline html</u> after" in
  eqs "inline raw HTML remains literal in OPML"
    (opml_wrapper "    <outline text=\"before &lt;u&gt;inline html&lt;/u&gt; after\"/>\n")
    (opml_body inline_html_content);
  eqs "inline raw HTML is removed inline in HTML"
    "<ul>\n  <li>before  after</li>\n</ul>"
    (html_body inline_html_content);

  let code_content = "- ```clojure\n  (println \"hi\")\n  (+ 1 2)\n  ```" in
  eqs "fenced code OPML preserves master line-break whitespace"
    (opml_wrapper "    <outline text=\"  (println &quot;hi&quot;)     (+ 1 2)  \"/>\n")
    (opml_body code_content);

  let blank_code_content =
    "- ```clojure\n  (println \"hi\")\n  \n  (+ 1 2)\n  ```"
  in
  eqs "fenced code OPML preserves blank source-line whitespace"
    (opml_wrapper "    <outline text=\"  (println &quot;hi&quot;)          (+ 1 2)  \"/>\n")
    (opml_body blank_code_content);

  let pipe_text_content = "- |alpha" in
  eqs "single leading pipe remains plain text in OPML"
    (opml_wrapper "    <outline text=\"|alpha\"/>\n")
    (opml_body pipe_text_content);
  eqs "single leading pipe remains plain text in HTML"
    "<ul>\n  <li>|alpha</li>\n</ul>"
    (html_body pipe_text_content);

  let lazy_quote_content = "- > first\n  continuation" in
  eqs "lazy quote continuation remains quoted in OPML"
    (opml_wrapper "    <outline text=\" first continuation \"/>\n")
    (opml_body lazy_quote_content);
  eqs "lazy quote continuation remains quoted in HTML"
    "<ul>\n  <li>\n    <blockquote>\n      <p>first<br/>continuation<br/></p>\n    </blockquote>\n  </li>\n</ul>"
    (html_body lazy_quote_content);

  let single_column_separator_content = "- | a\n  |---\n  | 1" in
  eqs "single-column table separator is omitted in OPML"
    (opml_wrapper "    <outline text=\"| a  | 1\"/>\n")
    (opml_body single_column_separator_content);
  eqs "single-column table separator forms an empty table in HTML"
    "<ul>\n  <li>| a<table style=\"width:100%\"><tr/></table><p>  | 1</p></li>\n</ul>"
    (html_body single_column_separator_content);

  let tag_removals =
    { Export_formats.no_removals with Export_formats.remove_tags = true }
  in
  eqs "tag removal preserves trailing text space in OPML"
    (opml_wrapper "    <outline text=\"A \"/>\n")
    (opml_body_with_removals tag_removals "- A #tag");

  let quote_heading_content = "- > quote\n  # Heading\n  after" in
  eqs "quote ends before a following Markdown heading in HTML"
    "<ul>\n  <li>\n    <blockquote>\n      <p>quote<br/></p>\n    </blockquote>\n    <p>Heading<br/>  after</p>\n  </li>\n</ul>"
    (html_body quote_heading_content)

let run () = test_structured_block_parity ()
