(* Canonical markup tag list for the raw-element extension family,
   shared by the web (`lui-dom-<tag>`) and native (`logseq-<tag>`)
   schema registrations so the two cannot drift — the schemas
   themselves differ per platform (native declares the typed
   layout/paint properties its pipelines read), but the tag coverage
   is one list. Native appends its widget tags (em-emoji, pdf). *)
let markup_tags =
  [ "div"; "span"; "a"; "button"; "textarea"; "input"; "img"; "main"
  ; "header"; "h1"; "h2"; "h3"; "h4"; "h5"; "h6"; "p"; "ul"; "ol"; "li"
  ; "nav"; "section"; "strong"; "em"; "code"; "pre"; "label"; "form"
  ; "select"; "option"; "video"; "audio"; "iframe"; "small"; "kbd"
  ; "table"; "thead"; "tbody"; "tr"; "td"; "th"; "br"; "hr"; "canvas"
  ; "article"; "aside"; "footer"; "details"; "summary"; "u"; "mark"; "b"
  ; "i"; "del"; "ins"; "sub"; "blockquote"
    (* SVG (tabler icons render circle/rect/line/polyline/polygon/g/…
       alongside svg/path) *)
  ; "svg"; "path"; "circle"; "rect"; "line"; "polyline"; "polygon"; "g"
  ; "defs"; "use"; "ellipse"; "tspan"; "sup" ]
