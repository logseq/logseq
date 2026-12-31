module U = Unicode_samples

let () =
  List.iter
    (fun (html, expected) ->
      let actual = Html_to_md.convert html in
      if actual <> expected then
        failwith
          (Printf.sprintf "HTML paste %S: expected %S, got %S" html
             (Option.value expected ~default:"<none>")
             (Option.value actual ~default:"<none>")))
    [ ("", None)
    ; ("<p>A</p><p>B</p>", Some "A\n\nB")
    ; ("<ul><li>A<ul><li>Nested</li></ul></li><li>B</li></ul>",
       Some "- A\n\t- Nested\n- B")
    ; ("<ol><li>First</li><li>Second</li></ol>", Some "- First\n- Second")
    ; ("<ul>\n  <li>A</li>\n  <li>B</li>\n</ul>", Some "- A\n- B")
    ; ("<p><a href='https://example.com/?a=1&amp;b=2'>Link</a></p>",
       Some "[Link](https://example.com/?a=1&b=2)")
    ; ("<div>A<br>B &amp; &#x4e2d; &#39;C&#39;</div>", Some "A\nB & 中 'C'")
    ; ("<meta charset='windows-1252'><p>中&nbsp;文</p>", Some "中 文")
    ; ("<script>hidden()</script><style>p{}</style><p>Visible</p>", Some "Visible")
    ; ("<p><strong>Bold</strong> <em>italic</em> <code>x</code></p>",
       Some "**Bold** *italic* `x`")
    ; ("<pre><code>a\n  b</code></pre>", Some "```\na\n  b\n```")
    ; ("<pre><code>```md\n````\ntext</code></pre>",
       Some "`````\n```md\n````\ntext\n`````")
    ; ("<table><thead><tr><th>H1</th><th>H2</th></tr></thead><tbody><tr><td>A1</td><td></td></tr><tr><td>#A2</td><td>B2</td></tr></tbody></table>",
       Some "| H1 | H2 |\n| ---- | ---- |\n| A1 |  |\n| #A2 | B2 |")
    ; ("<table><tr><td>A</td><td>B</td></tr><tr><td>C</td><td>D</td></tr></table>",
       Some "|  |  |\n| ---- | ---- |\n| A | B |\n| C | D |")
    ; ("<table><tr><th>H1</th><th>H2</th></tr><tr><td>C</td><td>D</td></tr></table>",
       Some "| H1 | H2 |\n| ---- | ---- |\n| C | D |")
    ; ("<table><tr><th scope=\"row\">A</th><td>B</td></tr><tr><th scope=\"row\">C</th><td>D</td></tr></table>",
       Some "|  |  |\n| ---- | ---- |\n| A | B |\n| C | D |")
    ; ("<table>\n  <tr><td>A<br>B</td><td>x|y</td></tr>\n  <tr><td><p>New</p><p>York</p></td><td></td></tr>\n</table>",
       Some "|  |  |\n| ---- | ---- |\n| A B | x\\|y |\n| New York |  |")
    ; ("<table><tr><td>A</td><td>B</td><td>C</td></tr><tr><td colspan=\"2\" rowspan=\"2\">D</td><td>E</td></tr><tr><td>F</td></tr></table>",
       Some "|  |  |  |\n| ---- | ---- | ---- |\n| A | B | C |\n| D |  | E |\n|  |  | F |")
    ; ("<p>A<p>B", Some "A\n\nB")
    ; (("<p>" ^ U.yosh ^ " " ^ U.e_nfd ^ "<br>" ^ U.rtl_spaced ^ "</p><p>" ^ U.jamo ^ "</p>"), Some (U.yosh ^ " " ^ U.e_nfd ^ "\n" ^ U.rtl_spaced ^ "\n\n" ^ U.jamo))
    ; (("<ul><li>" ^ U.un_flag ^ "<ul><li>" ^ U.devanagari ^ "</li></ul></li></ul>"), Some ("- " ^ U.un_flag ^ "\n\t- " ^ U.devanagari))
    ; (("<a href='https://example.com'>" ^ U.woman_technologist_medium ^ U.han ^ "</a>"), Some ("[" ^ U.woman_technologist_medium ^ U.han ^ "](https://example.com)"))
    ; (("<strong>" ^ U.e_nfd ^ "</strong> <em>" ^ U.thai ^ "</em> <code>" ^ U.airplane ^ "</code>"), Some ("**" ^ U.e_nfd ^ "** *" ^ U.thai ^ "* `" ^ U.airplane ^ "`"))
    ; (("<pre><code>" ^ U.yosh ^ "\n  " ^ U.hebrew ^ "</code></pre>"), Some ("```\n" ^ U.yosh ^ "\n  " ^ U.hebrew ^ "\n```"))
    ; (("<table><tr><th>" ^ U.jamo ^ "</th></tr><tr><td>" ^ U.yosh ^ "|" ^ U.woman_technologist_medium ^ "</td></tr></table>"),
       Some ("| " ^ U.jamo ^ " |\n| ---- |\n| " ^ U.yosh ^ "\\|" ^ U.woman_technologist_medium ^ " |"))
    ]
