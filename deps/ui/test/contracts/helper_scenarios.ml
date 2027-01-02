module U = Unicode_samples

(* Shared pure-helper behavior invariants — runs identically under
   byte/native (task_native_test) and melange (task_web_test), after
   Ui_services_scenarios has installed the fake service surface. *)

let check label condition = if not condition then failwith label

let eqs label a b =
  if a <> b then failwith (label ^ ": expected " ^ b ^ ", got " ^ a)

(* UTC civil-date conversions for the fake [time] service installed by
   the scenarios — keeps the assertions host-TZ-free *)
let days_from_civil y m d =
  let y = if m <= 2 then y - 1 else y in
  let era = (if y >= 0 then y else y - 399) / 400 in
  let yoe = y - (era * 400) in
  let mp = (m + 9) mod 12 in
  let doy = ((153 * mp) + 2) / 5 + d - 1 in
  let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
  (era * 146097) + doe - 719468

let civil_from_days z =
  let z = z + 719468 in
  let era = (if z >= 0 then z else z - 146096) / 146097 in
  let doe = z - (era * 146097) in
  let yoe = (doe - (doe / 1460) + (doe / 36524) - (doe / 146096)) / 365 in
  let y = yoe + (era * 400) in
  let doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100)) in
  let mp = ((5 * doy) + 2) / 153 in
  let d = doy - (((153 * mp) + 2) / 5) + 1 in
  let m = if mp < 10 then mp + 3 else mp - 9 in
  ((if m <= 2 then y + 1 else y), m, d)

let fake_time : Ui_services.time =
  let local_fields ms =
    let days = int_of_float (ms /. 86400000.) in
    let within = int_of_float (Float.rem ms 86400000.) in
    let wday = ((days + 4) mod 7 + 7) mod 7 in
    let y, m, d = civil_from_days days in
    { Ui_services.year = y
    ; month = m
    ; day = d
    ; wday
    ; hours = within / 3600000
    ; minutes = within mod 3600000 / 60000
    ; seconds = within mod 60000 / 1000
    ; ms = within mod 1000
    }
  in
  { now = (fun () -> 0.)
  ; local_fields
  ; of_fields =
      (fun f ->
        (* float math — the day*86400000 product overflows melange's
           32-bit int *)
        (float_of_int (days_from_civil f.year f.month f.day) *. 86400000.)
        +. float_of_int
             ((f.hours * 3600000) + (f.minutes * 60000) + (f.seconds * 1000)
             + f.ms))
  ; parse =
      (fun s ->
        match String.split_on_char '-' s with
        | [ ys; ms'; ds' ] -> (
            match
              (int_of_string_opt ys, int_of_string_opt ms', int_of_string_opt ds')
            with
            | Some y, Some m, Some d when m >= 1 && m <= 12 && d >= 1 && d <= 31
              -> Some (float_of_int (days_from_civil y m d) *. 86400000.)
            | _ -> None)
        | _ -> None)
  ; fmt_date =
      (fun ms ->
        let f = local_fields ms in
        let months =
          [| "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"; "Jul"; "Aug"; "Sep"
           ; "Oct"; "Nov"; "Dec" |]
        in
        Printf.sprintf "%s %d, %d" months.(f.month - 1) f.day f.year)
  }

let run () =
  let payload = String.make (Plugin_protocol.max_string_bytes - 7) 'a' ^ U.han_grin in
  let validate text = Plugin_protocol.validate_value (Json.String text) in
  check "plugin accepts Unicode at the UTF-8 byte limit" (validate payload = Ok ());
  check "plugin rejects one extra byte" (validate (payload ^ "x") = Error Resource_limit);
  check "plugin rejects a partial scalar"
    (validate (String.sub payload 0 (String.length payload - 1)) = Error Invalid_request);
  check "A January 0001 grid can label the previous Sunday"
    (Dates.weekday ~year:0 ~month:12 ~day:31 = 0);
  check "Year zero is a leap year with a Tuesday in the first cell of February"
    (Dates.weekday ~year:0 ~month:2 ~day:1 = 2 && Dates.days_in_month ~y:0 ~m:2 = 29);
  check "PageUp from January of year zero reaches the previous December"
    (Dates.calendar_navigate ~week_starts_on:1 ~year:0 ~month:1 ~day:31
       ~key:"PageUp" ~shift:false = (-1,12,31));
  List.iteri (fun week_starts_on (home,finish) ->
    for offset=0 to 6 do
      check "Week offsets rotate through all seven configured starts"
        (Dates.weekday_offset ~week_starts_on ((week_starts_on+offset) mod 7)=offset)
    done;
    let navigate key = Dates.calendar_navigate ~week_starts_on
      ~year:2024 ~month:3 ~day:1 ~key ~shift:false in
    check "Home follows the configured week across leap-day boundaries"
      (navigate "Home"=home);
    check "End follows the configured week across month boundaries"
      (navigate "End"=finish))
    [(2024,2,25),(2024,3,2);(2024,2,26),(2024,3,3);
     (2024,2,27),(2024,3,4);(2024,2,28),(2024,3,5);
     (2024,2,29),(2024,3,6);(2024,3,1),(2024,3,7);
     (2024,2,24),(2024,3,1)];
  List.iter (fun week_starts_on ->
    check "Invalid week starts are rejected"
      (try ignore (Dates.weekday_offset ~week_starts_on 0);false
       with Invalid_argument _ -> true)) [-1;7];
  (* ---- fuzzy ---- *)
  check "fuzzy nfkc fullwidth"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [ "full-width"; "x" ]
       {js|ＦＵＬＬ|js}
     = [ "full-width" ]);
  check "fuzzy accent fold nfc->nfd text"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [ (U.cafe_nfd ^ " menu"); "x" ]
       U.cafe_nfc
     = [ (U.cafe_nfd ^ " menu") ]);
  check "fuzzy accent fold nfd query"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [ (U.cafe_nfc ^ " menu"); "x" ]
       U.cafe_nfd
     = [ (U.cafe_nfc ^ " menu") ]);
  eqs "fuzzy lowercase dotted-i" (Fuzzy.lowercase "İ") U.Bytes.dotted_i;
  eqs "fuzzy lowercase sigma final" (Fuzzy.lowercase "ΑΣ") "ας";
  eqs "fuzzy clean_str unicode" (Fuzzy.clean_str "A[B]C é") "abcé";
  eqs "fuzzy search_normalize folds accent" (Fuzzy.search_normalize U.Bytes.cafe_nfc) "cafe";
  eqs "fuzzy search_normalize fullwidth" (Fuzzy.search_normalize "ＡＢＣ")
    "ABC";
  List.iter (fun (query, title) ->
    let result =
      try Some (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [title;"other"] query)
      with Invalid_argument _ -> None in
    check ("fuzzy search accepts host Unicode and preserves its title: " ^ query)
      (result = Some [title]))
    [ U.cafe_nfc, (U.cafe_nfd ^ " menu")
    ; U.cafe_nfd, (U.cafe_nfc ^ " menu")
    ; {js|ＦＵＬＬ|js}, "full-width"
    ; {js|中文|js}, U.chinese_cafe_grin
    ; U.technologist, (U.technologist ^ " notes")
    ; {js|İ|js}, (U.dotted_i ^ " notes")
    ; U.hebrew, (U.arabic ^ " " ^ U.hebrew)
    ; U.devanagari, (U.devanagari ^ " " ^ U.yosh)
    ; U.woman_technologist_medium, (U.woman_technologist_medium ^ " " ^ U.un_flag)
    ; {js|ΑΣ|js}, {js|ας notes|js} ];
  List.iter (fun (query, title) ->
    check "fuzzy search cannot assemble a character across UTF-8 boundaries"
      (Fuzzy.score query title = 0.))
    [ {js|甲|js}, {js|申串|js}; {js|😀|js}, U.face_pair ];
  check "fuzzy scores count characters consistently across scripts"
    (Fuzzy.score {js|😀|js} {js|a😀|js} = Fuzzy.score "a" "ba"
     && Fuzzy.score {js|中|js} {js|a中|js} = Fuzzy.score "a" "ba");

  (* ---- sprintf ---- *)
  eqs "sprintf basic" (Sprintf.sprintf "%s-%d" "a" 1) "a-1";
  eqs "sprintf width" (Sprintf.sprintf "%5d" 7) "    7";
  eqs "sprintf left" (Sprintf.sprintf "%-5d" 7) "7    ";
  eqs "sprintf zero-pad" (Sprintf.sprintf "%05d" 7) "00007";
  eqs "sprintf hex" (Sprintf.sprintf "%x" 255) "ff";
  eqs "sprintf float" (Sprintf.sprintf "%.2f" 3.14159) "3.14";
  eqs "sprintf pct" (Sprintf.sprintf "%%") "%";
  eqs "sprintf arg-width" (Sprintf.sprintf "%*d" 5 42) "   42";
  check "sprintf unsupported fails"
    (try ignore (Sprintf.sprintf "%t" (fun _ -> "")); false
     with Invalid_argument _ -> true);

  (* ---- dates ---- *)
  eqs "journal ymd" (Dates.journal_title_ymd ~y:2026 ~m:9 ~d:27)
    "Sep 27th, 2026";
  eqs "journal ymd 11th" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:11)
    "Mar 11th, 2026";
  eqs "journal ymd 21st" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:21)
    "Mar 21st, 2026";
  eqs "journal ymd 23rd" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:23)
    "Mar 23rd, 2026";
  check "journal parts roundtrip"
    (Dates.journal_title_parts "Sep 27th, 2026" = Some (27, 9, 2026));
  check "journal parts rejects bad month"
    (Dates.journal_title_parts "Foo 1st, 2026" = None);
  check "is_journal_title" (Dates.is_journal_title "Sep 27th, 2026");
  check "is_journal_title rejects" (not (Dates.is_journal_title "notes"));
  check "days_in_month leap"
    (Dates.days_in_month ~y:2024 ~m:2 = 29
     && Dates.days_in_month ~y:2025 ~m:2 = 28
     && Dates.days_in_month ~y:2026 ~m:4 = 30
     && Dates.days_in_month ~y:2026 ~m:12 = 31);

  (* ---- json ---- *)
  eqs "json stringify escapes" (Json.stringify (Json.String "a\"b\n\x01"))
    "\"a\\\"b\\n\\u0001\"";
  eqs "json stringify integral" (Json.stringify (Json.Number 42.)) "42";
  eqs "json stringify float" (Json.stringify (Json.Number 1.5)) "1.5";
  eqs "json stringify nonfinite"
    (Json.stringify (Json.Number Float.nan)) "null";
  eqs "json object order"
    (Json.stringify
       (Json.Object [ "b", Json.Number 1.; "a", Json.String "x" ]))
    "{\"b\":1,\"a\":\"x\"}";

  (* ---- sdk_convert ---- *)
  let wj w = Sdk_convert.wire_to_string w in
  let wmap kvs = Wire.Map (List.map (fun (k, v) -> (Wire.kw k, v)) kvs) in
  List.iter (fun text ->
    eqs "Unicode formatting" (Sprintf.sprintf "%s-%d" text 1) (text ^ "-1");
    eqs "Unicode JSON key and value"
      (Json.stringify (Json.Object [text, Json.String (text ^ "\n")]))
      ("{\"" ^ text ^ "\":\"" ^ text ^ "\\n\"}");
    eqs "Unicode title aliases"
      (wj (wmap ["block/uuid", Wire.String "u"; "block/title", Wire.String text]))
      ("{\"uuid\":\"u\",\"title\":\"" ^ text ^ "\",\"content\":\"" ^ text ^ "\",\"fullTitle\":\"" ^ text ^ "\"}"))
    [(U.e_nfc ^ " " ^ U.e_nfd ^ " " ^ U.yosh); (U.rtl_spaced ^ " " ^ U.thai); (U.jamo ^ " " ^ U.woman_technologist_medium ^ " " ^ U.un_flag)];
  eqs "json order + alias appended"
    (wj
       (wmap
          [ "block/uuid", Wire.String "u"; "block/title", Wire.String "T" ]))
    "{\"uuid\":\"u\",\"title\":\"T\",\"content\":\"T\",\"fullTitle\":\"T\"}";
  eqs "json existing content keeps slot"
    (wj
       (wmap
          [ "block/title", Wire.String "T"
          ; "block/uuid", Wire.String "u"
          ; "block/content", Wire.String "OLD" ]))
    "{\"title\":\"T\",\"uuid\":\"u\",\"content\":\"T\",\"fullTitle\":\"T\"}";
  eqs "json user fullTitle wins"
    (wj
       (wmap
          [ "block/uuid", Wire.String "u"
          ; "block/title", Wire.String "T"
          ; "block/fullTitle", Wire.String "mine" ]))
    "{\"uuid\":\"u\",\"title\":\"T\",\"fullTitle\":\"mine\",\"content\":\"T\"}";
  let j =
    Sdk_convert.result_json_of_wire
      (wmap
         [ "block/tags", Wire.Map [ Wire.kw "db/id", Wire.Int 7 ]
         ; "block/other", Wire.Map [ Wire.kw "db/id", Wire.Int 8 ]
         ; "logseq.property/x", Wire.Map [ Wire.kw "db/id", Wire.Int 9 ] ])
  in
  check "tags ref collapses"
    ((match Json.get "tags" j with Some v -> Json.as_number v = Some 7. | None -> false));
  check "qualified block-ns ref stays map"
    (match Json.get "other" j with
        Some o -> Json.get "id" o |> Option.map Json.as_number = Some (Some 8.)
      | None -> false);
  check "kept-ns ref collapses"
    ((match Json.get ":logseq.property/x" j with Some v -> Json.as_number v = Some 9. | None -> false));
  check "wire_of_json object->String keys"
    (match
       Sdk_convert.wire_of_json
         (Json.Object [ "a", Json.Number 1.; "b", Json.Bool true ])
     with
     | Wire.Map [ (Wire.String "a", Wire.Int 1); (Wire.String "b", Wire.Bool true) ]
       -> true
     | _ -> false);

  (* ---- icons ---- *)
  eqs "kebab camel" (Icons.kebab "arrowRight") "arrow-right";
  eqs "kebab space" (Icons.kebab "arrow right") "arrow-right";
  List.iter (fun name ->
    check ("application icons preserve the canonical registry asset: " ^ name)
      (Icons.name_ref name = `app name))
    ["check";"search";"plus";"dots";"chevron-right";"settings";
     "app-feature";"new-page";"h-auto";"rotating-arrow-down"];
  check "app name kebabed"
    (Icons.name_ref "arrowRightCircle" = `app "arrow-right-circle");
  check "is_filled" (Icons.is_filled "star-filled");
  check "is_filled neg" (not (Icons.is_filled "star"));
  eqs "svg children"
    (Icons.svg_of_children ~size:24. "x" [ ("path", [ ("d", "M0 0") ]) ])
    "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" \
     height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\" \
     stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" \
     stroke-linejoin=\"round\" class=\"tabler-icon tabler-icon-x\"><path \
     d=\"M0 0\"></path></svg>";
  eqs "data uri encodes svg"
    (Icons.data_uri_of_svg "<svg a=\"b\">")
    "data:image/svg+xml,%3Csvg%20a%3D%22b%22%3E";
  eqs "encode uri utf8 + unreserved"
    (Icons.encode_uri_component "é!~*'()") "%C3%A9!~*'()";

  (* ---- icon_tabler_data decode (fixture source) ---- *)
  Icon_tabler_data.install
    { get =
        (fun name ->
          if name = "good" || name = "puzzle" then
            Some (Icon_tabler_data.decode_children
              (Json.Array
                 [| Json.Array
                      [| Json.String "path"
                       ; Json.Object [ "d", Json.String "M0 0" ]
                      |]
                 |]))
          else Some (Icon_tabler_data.decode_children (Json.Array [| Json.Null |])))
    ; keys = (fun () -> [| "good"; "puzzle" |])
    };
  check "tabler decode"
    (Icon_tabler_data.tabler_children "good"
     = [ ("path", [ ("d", "M0 0") ]) ]);
  check "tabler decode drops malformed"
    (Icon_tabler_data.tabler_children "bad" = []);
  check "the application registry preserves its canonical puzzle asset"
    (Lui_protocol.String_map.find_opt "puzzle" (Icons.app_icons ())
     = Some (Icons.data_uri_of_svg (Icons.svg_of_children ~size:24. "puzzle"
         (Icon_tabler_data.tabler_children "puzzle"))));
  let resolve = Icons.resolve_app_icon () in
  check "on-demand canonical icons match the registry"
    (resolve "puzzle" = Some (Icons.Svg_data (false, Icon_tabler_data.tabler_children "puzzle")));
  check "missing icon requests remain absent" (resolve "missing" = None);
  let resolve = Icons.resolve_app_icon ~ext:(fun name ->
    if name = "puzzle" || name = "logseq-logo" then Some "extension-url" else None) () in
  check "extension icons override the canonical catalog" (resolve "puzzle" = Some (Icons.Uri "extension-url"));
  check "custom icons override extensions" (resolve "logseq-logo" <> Some (Icons.Uri "extension-url"));
  check "icon names populated" (Array.length (Icon_picker_names.items ()) > 1000);
  check "version app set" (String.length Version.app > 0)
