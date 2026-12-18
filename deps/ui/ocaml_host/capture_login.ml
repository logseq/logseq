(* Only the installed app's default profile owns a login item. Development
   builds and disposable profiles keep their listener in the current session. *)
type t = { label : string; plist : string; key : string; contents : string }

let domain () = "gui/" ^ string_of_int (Unix.getuid ())

let create ~listener ~editor ~name ~directory =
  let home = Unix.getenv "HOME" in
  let applications = ["/Applications"; Filename.concat home "Applications"] in
  let installed = List.exists (fun root ->
    listener = Filename.concat root "LogseqNative.app/Contents/Helpers/LogseqCapture") applications in
  if not installed || List.exists (fun key -> Sys.getenv_opt key <> None)
       ["LOGSEQ_UI_STATE_DIR"; "LOGSEQ_ROOT_DIR"; "LOGSEQ_GRAPHS_DIR"; "LOGSEQ_NATIVE_TEST_DIR"]
  then None
  else
    let label = name in
    let plist = Filename.concat home ("Library/LaunchAgents/" ^ label ^ ".plist") in
    let key = Filename.concat directory "quick-capture.chord" in
    let arguments = [listener; name; editor; key]
      |> List.map (fun value -> "<string>" ^ Daemon_client.xml_escape value ^ "</string>")
      |> String.concat "\n" in
    let contents = Printf.sprintf {|<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
<key>Label</key><string>%s</string>
<key>ProgramArguments</key><array>%s</array>
<key>EnvironmentVariables</key><dict>
<key>HOME</key><string>%s</string>
<key>LOGSEQ_NO_LOGIN_DAEMON</key><string>1</string>
</dict>
<key>AbandonProcessGroup</key><true/>
<key>KeepAlive</key><dict><key>PathState</key><dict>
<key>%s</key><true/>
</dict></dict>
<key>ThrottleInterval</key><integer>1</integer>
</dict>
</plist>
|} label arguments (Daemon_client.xml_escape home) (Daemon_client.xml_escape listener) in
    Some {label; plist; key; contents}

let launchctl args =
  let pid = Host_requests.spawn_native_window "/bin/launchctl" args in
  snd (Unix.waitpid [] pid) = Unix.WEXITED 0

let service job = domain () ^ "/" ^ job.label
let loaded job = launchctl ["print"; service job]

let stop job =
  if loaded job && not (launchctl ["bootout"; service job]) then
    failwith "Could not unload the Quick Capture listener"

let disable job =
  if Sys.file_exists job.plist then begin
    stop job;
    Sys.remove job.plist
  end;
  if Sys.file_exists job.key then Sys.remove job.key

let write_if_changed file contents =
  if not (Sys.file_exists file && In_channel.with_open_bin file In_channel.input_all = contents)
  then Platform_native.write_atomic_file file "capture-" contents

(* Persist only the last accepted chord. Recording temporarily releases
   it in the live listener and must never clear the next login's binding. *)
let remember job code = write_if_changed job.key (string_of_int code)

let start job code =
  if Sys.file_exists job.plist && In_channel.with_open_bin job.plist In_channel.input_all <> job.contents
  then stop job;
  if not (Sys.file_exists job.key) then remember job code;
  write_if_changed job.plist job.contents;
  if not (loaded job || launchctl ["bootstrap"; domain (); job.plist]) then
    failwith "Could not load the Quick Capture listener"
