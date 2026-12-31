open Cli_install

let counter = ref 0

let rec remove path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_DIR; _ } ->
      Array.iter (fun name -> remove (Filename.concat path name)) (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error _ -> ()

let with_temp_dir f =
  incr counter;
  let root =
    Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "logseq-cli-install-test-%d-%d" (Unix.getpid ()) !counter)
  in
  Unix.mkdir root 0o700;
  Fun.protect ~finally:(fun () -> remove root) (fun () -> f root)

let write_file path content =
  let rec mkdir path =
    match Unix.stat path with
    | _ -> ()
    | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
        mkdir (Filename.dirname path);
        Unix.mkdir path 0o755
  in
  mkdir (Filename.dirname path);
  Out_channel.with_open_bin path (fun channel -> Out_channel.output_string channel content)

let read_file path = In_channel.with_open_bin path In_channel.input_all

let make_bundle root ?entry () =
  let cli_dir = Filename.concat root "Logseq Native O'Brien.app/Contents/Resources/cli" in
  write_file (Filename.concat cli_dir "logseq-cli.js")
    (Option.value entry ~default:"// cli\n");
  write_file (Filename.concat cli_dir "db-worker-node.js") "// worker\n";
  write_file (Filename.concat cli_dir "db-worker-node-assets.json") "{\"assets\":[]}\n";
  cli_dir

let make_home root =
  let home = Filename.concat root "home with space" in
  Unix.mkdir home 0o755;
  home

let names directory =
  if Sys.file_exists directory then Array.to_list (Sys.readdir directory) |> List.sort compare
  else []

let executable path = (Unix.lstat path).Unix.st_perm land 0o111 <> 0

let test_install_repeat_and_execute () =
  with_temp_dir (fun root ->
      let entry =
        "process.stdout.write(process.argv[1] + \"\\n\" + process.argv.slice(2).join(\"\\n\") + \"\\n\");\n"
      in
      let cli_dir = make_bundle root ~entry () in
      let home = make_home root in
      let env = { home = Some home; cli_dir } in
      let target = launcher_path Macos ~home in
      assert (install ~platform:Macos env = `Installed "~/.local/bin/logseq");
      let content = read_file target in
      assert (content = launcher_contents Macos ~entry:(Unix.realpath (Filename.concat cli_dir "logseq-cli.js")));
      assert (executable target);
      let before = Unix.lstat target in
      assert (install ~platform:Macos env = `Installed "~/.local/bin/logseq");
      let after = Unix.lstat target in
      assert (before.Unix.st_ino = after.Unix.st_ino && before.Unix.st_mtime = after.Unix.st_mtime);
      assert (names (Filename.dirname target) = [ "logseq" ]);
      let args = [ "with space"; "O'Brien"; "quote\"double"; "UTF-8 中😀" ] in
      let channel = Unix.open_process_args_in target (Array.of_list (target :: args)) in
      let output = In_channel.input_all channel in
      assert (Unix.close_process_in channel = Unix.WEXITED 0);
      assert (output = Unix.realpath (Filename.concat cli_dir "logseq-cli.js") ^ "\n" ^ String.concat "\n" args ^ "\n"))

let test_platforms_and_windows_wrapper () =
  assert (launcher_name Macos = "logseq" && launcher_name Linux = "logseq-cli" && launcher_name Windows = "logseq.cmd");
  assert (display_path Macos = "~/.local/bin/logseq");
  assert (display_path Linux = "~/.local/bin/logseq-cli");
  assert (display_path Windows = "%USERPROFILE%\\.local\\bin\\logseq.cmd");
  assert (launcher_path Linux ~home:"/home/Ada" = "/home/Ada/.local/bin/logseq-cli");
  let entry = "C:\\Users\\O'Brien Smith\\Logseq Native\\100%\\logseq-cli.js" in
  assert (launcher_contents Windows ~entry =
          "@rem logseq-cli-install managed launcher\r\n@node \"C:\\Users\\O'Brien Smith\\Logseq Native\\100%%\\logseq-cli.js\" %*\r\n");
  with_temp_dir (fun root ->
      let cli_dir = make_bundle root () in
      let home = make_home root in
      let target = launcher_path Linux ~home in
      assert (install ~platform:Linux { home = Some home; cli_dir } = `Installed "~/.local/bin/logseq-cli");
      assert (names (Filename.concat (Filename.concat home ".local") "bin") = [ "logseq-cli" ]);
      assert (read_file target = launcher_contents Linux ~entry:(Unix.realpath (Filename.concat cli_dir "logseq-cli.js"))))

let test_existing_paths_are_never_replaced () =
  with_temp_dir (fun root ->
      let cli_dir = make_bundle root () in
      let home = make_home root in
      let env = { home = Some home; cli_dir } in
      let target = launcher_path Macos ~home in
      let bin = Filename.dirname target in
      let check_conflict () =
        let before = Unix.lstat target in
        assert (install ~platform:Macos env = `Conflict "~/.local/bin/logseq");
        let after = Unix.lstat target in
        assert (before.Unix.st_ino = after.Unix.st_ino && before.Unix.st_kind = after.Unix.st_kind);
        assert (names bin = [ "logseq" ])
      in
      let managed_prefix = "#!/bin/sh\n# logseq-cli-install managed launcher\n" in
      write_file target (managed_prefix ^ "exec echo replaced\n");
      Unix.chmod target 0o755;
      check_conflict ();
      assert (read_file target = managed_prefix ^ "exec echo replaced\n");
      Unix.unlink target;
      Unix.symlink "/nonexistent/logseq" target;
      check_conflict ();
      assert (Unix.readlink target = "/nonexistent/logseq");
      Unix.unlink target;
      Unix.symlink (Unix.realpath (Filename.concat cli_dir "logseq-cli.js")) target;
      check_conflict ();
      Unix.unlink target;
      let expected = launcher_contents Macos ~entry:(Unix.realpath (Filename.concat cli_dir "logseq-cli.js")) in
      write_file target expected;
      Unix.chmod target 0o644;
      check_conflict ();
      Unix.chmod target 0o755;
      let before = Unix.lstat target in
      assert (install ~platform:Macos env = `Installed "~/.local/bin/logseq");
      assert ((Unix.lstat target).Unix.st_ino = before.Unix.st_ino);
      assert (read_file target = expected))

let test_missing_bundle_and_write_failure () =
  with_temp_dir (fun root ->
      let home = make_home root in
      let env cli_dir = { home = Some home; cli_dir } in
      let bin = Filename.concat (Filename.concat home ".local") "bin" in
      assert (install ~platform:Macos (env "") = `Bundle_missing);
      let cli_dir = make_bundle root () in
      Unix.unlink (Filename.concat cli_dir "db-worker-node.js");
      assert (install ~platform:Macos (env cli_dir) = `Bundle_missing);
      assert (not (Sys.file_exists bin));
      let cli_dir = make_bundle root () in
      Unix.unlink (Filename.concat cli_dir "db-worker-node-assets.json");
      assert (install ~platform:Macos (env cli_dir) = `Bundle_missing);
      assert (not (Sys.file_exists bin));
      let cli_dir = make_bundle root () in
      write_file (Filename.concat home ".local") "not a directory";
      assert (install ~platform:Macos (env cli_dir) = `Write_failed "~/.local/bin/logseq");
      assert (install ~platform:Macos { home = None; cli_dir } = `Write_failed "~/.local/bin/logseq");
      assert (install ~platform:Macos { home = Some ""; cli_dir } = `Write_failed "~/.local/bin/logseq"))

let test_app_translocation_guard () =
  with_temp_dir (fun root ->
      let home = make_home root in
      let transient =
        Filename.concat root
          "AppTranslocation/not-a-uuid/d/nested/AppTranslocation/aBcDeFaB-cDeF-4AbC-8dEf-AbCdEfAbCdEf/d"
      in
      let cli_dir = make_bundle transient () in
      assert (install ~platform:Macos { home = Some home; cli_dir } = `App_translocated);
      assert (names home = []);
      let lookalike =
        Filename.concat root
          "Stable/AppTranslocation/11111111-2222-4333-8444-55555555555/d"
      in
      let cli_dir = make_bundle lookalike () in
      assert (install ~platform:Macos { home = Some home; cli_dir } = `Installed "~/.local/bin/logseq");
      let target = launcher_path Macos ~home in
      assert (names (Filename.dirname target) = [ "logseq" ]);
      assert (read_file target = launcher_contents Macos ~entry:(Unix.realpath (Filename.concat cli_dir "logseq-cli.js"))))

let () =
  test_install_repeat_and_execute ();
  test_platforms_and_windows_wrapper ();
  test_existing_paths_are_never_replaced ();
  test_missing_bundle_and_write_failure ();
  test_app_translocation_guard ();
  print_endline "cli_install_test: all cases passed"
