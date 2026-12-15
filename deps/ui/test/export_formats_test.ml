(* Pure serializer contract tests for page export formatting. *)

open Test_check

let indent_unit = "\t"

let opml_body content =
  Export_formats.opml ~title:"untitled" ~indent_unit content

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
    (opml_body blank_code_content)

let run () = test_structured_block_parity ()
