let () =
  let term = Option.get (Ghostty.create ~cols:32 ~rows:5) in
  Fun.protect ~finally:(fun () -> Ghostty.close term) (fun () ->
    let write s = Ghostty.write term (Bytes.of_string s) 0 (String.length s) in
    let frame () = Option.get (Ghostty.frame term) in
    write "\027[1;38;2;1;2;3mHi\027[0m";
    write "\xe4";
    write "\xb8\xad";
    let image = frame () in
    assert (image.cols = 32 && image.rows = 5);
    let cells = image.viewport_rows.(0).cells in
    assert (cells.(0).text = "H" && cells.(1).text = "i" && cells.(2).text = "中");
    assert (cells.(0).foreground = Some 0x010203);
    assert (cells.(0).flags land Ghostty.flag_bold <> 0);
    assert (image.cursor.x = 4 && image.cursor.blinking);
    write "\027[2 q";
    assert (not (frame ()).cursor.blinking);
    write "\027[0 q";
    assert (frame ()).cursor.blinking;
    Ghostty.select term (Ghostty.Range ((0, 0), (3, 0)));
    assert (Ghostty.selected term (1, 0));
    assert (Ghostty.selection_text term = Some "Hi中");
    Ghostty.select term Ghostty.Clear;
    assert (Ghostty.selection_text term = None);
    let theme dark fg bg =
      Ghostty.set_theme term ~dark ~fg ~bg ~ansi:[|0; 0xb32222|];
      let next = frame () in
      assert (next.default_foreground = fg && next.default_background = bg);
      assert (next.cursor_color = Some fg);
      assert (next.viewport_rows.(0).cells.(0).foreground = Some 0x010203);
      assert (next.cursor.x = 4)
    in
    theme false 0x242424 0xffffff;
    theme true 0xeeeeee 0x171717;
    write "\027[6n";
    assert (Ghostty.take_replies term = "\027[1;5R");
    let write_split text offset tail =
      write (String.sub text 0 offset);
      write (String.sub text offset (String.length text - offset) ^ tail) in
    (* Split immediately after the zero-width joiner. *)
    write_split Unicode_samples.woman_technologist 7 Unicode_samples.cn_flag;
    let image = frame () in
    let cells = image.viewport_rows.(0).cells in
    assert (cells.(4).text = Unicode_samples.woman_technologist && cells.(6).text = Unicode_samples.cn_flag && image.cursor.x = 8);
    let selection = Unicode_samples.terminal_selection in
    write_split selection 1 "";
    Ghostty.select term (Ghostty.Range ((8, 0), (12, 0)));
    assert (Ghostty.selection_text term = Some selection);
    Ghostty.select term Ghostty.Clear;
    write "\027[?2004h";
    assert (Ghostty.mode term 2004);
    Ghostty.resize term ~cols:40 ~rows:6 ~cell_width:8 ~cell_height:16;
    assert ((frame ()).cols = 40);
    (* A TUI opts into button tracking and SGR coordinates, then returns
       control to the shell. Positions are pane-local pixels. *)
    write "\027[?1002h\027[?1006h";
    assert (Ghostty.mouse_tracking term ~shift:false);
    assert (not (Ghostty.mouse_tracking term ~shift:true));
    let mouse action x = Ghostty.mouse term action Left Lui_window.Input.mods_none (x, 35) in
    assert (mouse Press 9 = "\027[<0;2;3M");
    assert (mouse Motion 17 = "\027[<32;3;3M");
    assert (mouse Release 17 = "\027[<0;3;3m");
    let wheel button = Ghostty.mouse term Press button Lui_window.Input.mods_none (9, 35) in
    assert (wheel Wheel_up = "\027[<64;2;3M");
    assert (wheel Wheel_down = "\027[<65;2;3M");
    for _ = 1 to 8 do write "\r\nline" done;
    Ghostty.scroll_delta term (-2);
    assert (not (Ghostty.mouse_tracking term ~shift:false));
    Ghostty.scroll_bottom term;
    assert (Ghostty.mouse_tracking term ~shift:false);
    write "\027[?1002l\027[?1006l";
    assert (not (Ghostty.mouse_tracking term ~shift:false));
    List.iter (fun line ->
      for _ = 1 to 10 do write ("\r\n" ^ line) done;
      Ghostty.scroll_delta term (-2);
      let scrolled = frame () in
      Ghostty.scroll_bottom term;
      assert (scrolled.scroll_offset < (frame ()).scroll_offset))
      ["line"; Unicode_samples.terminal_scroll])
