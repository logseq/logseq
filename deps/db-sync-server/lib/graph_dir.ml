let db_version_prefix = "logseq_db_"

let starts_with value prefix =
  String.length value >= String.length prefix
  && String.sub value 0 (String.length prefix) = prefix

let strip_leading_db_version_prefix value =
  let trimmed = String.trim value in
  if starts_with trimmed db_version_prefix then
    String.sub trimmed (String.length db_version_prefix) (String.length trimmed - String.length db_version_prefix)
  else trimmed

let hex_digit value = "0123456789ABCDEF".[value land 0xf]

let percent_encode input =
  let is_unescaped = function
    | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '!' | '~' | '*' | '\'' | '(' | ')' -> true
    | _ -> false
  in
  let output = Buffer.create (String.length input) in
  String.iter
    (fun char ->
      if is_unescaped char then Buffer.add_char output char
      else begin
        let byte = Char.code char in
        Buffer.add_char output '%';
        Buffer.add_char output (hex_digit (byte lsr 4));
        Buffer.add_char output (hex_digit byte)
      end)
    input;
  Buffer.contents output

let replace_all value needle replacement =
  let needle_length = String.length needle in
  if needle_length = 0 then value
  else begin
    let output = Buffer.create (String.length value) in
    let rec loop index =
      if index >= String.length value then ()
      else if index + needle_length <= String.length value && String.sub value index needle_length = needle then begin
        Buffer.add_string output replacement;
        loop (index + needle_length)
      end else begin
        Buffer.add_char output value.[index];
        loop (index + 1)
      end
    in
    loop 0;
    Buffer.contents output
  end

let encode_graph_dir_name graph_name =
  graph_name
  |> String.trim
  |> percent_encode
  |> fun encoded ->
  encoded
  |> fun value -> replace_all value "%20" " "
  |> fun value -> replace_all value "~" "%7E"
  |> fun value -> replace_all value "%" "~"

let repo_to_encoded_graph_dir_name repo =
  repo |> strip_leading_db_version_prefix |> encode_graph_dir_name
