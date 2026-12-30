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
    ; ("<p>𠮷 é<br>עברית العربية</p><p>가</p>", Some "𠮷 é\nעברית العربية\n\n가")
    ; ("<ul><li>🇺🇳<ul><li>नमस्ते</li></ul></li></ul>", Some "- 🇺🇳\n\t- नमस्ते")
    ; ("<a href='https://example.com'>👩🏽‍💻中</a>", Some "[👩🏽‍💻中](https://example.com)")
    ; ("<strong>é</strong> <em>ไทย</em> <code>✈️</code>", Some "**é** *ไทย* `✈️`")
    ; ("<pre><code>𠮷\n  עברית</code></pre>", Some "```\n𠮷\n  עברית\n```")
    ; ("<table><tr><th>가</th></tr><tr><td>𠮷|👩🏽‍💻</td></tr></table>",
       Some "| 가 |\n| ---- |\n| 𠮷\\|👩🏽‍💻 |")
    ]
