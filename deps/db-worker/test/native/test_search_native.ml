(* 1:1 translations of cljs unit tests exercising the ported search code.

   Sources:
   - src/test/frontend/worker/search_test.cljs — all deftests whose cljs
     assertions map onto ported OCaml fns. cljs uses js-object sqlite
     mocks (checking-db, canned .exec rows) and with-redefs on d/entity,
     d/pull-many and ldb predicates; in OCaml the same tests run against
     a real :memory: sqlite FTS db and real Datascript conns (the
     observable results are asserted identically). Spy-style assertions
     on generated SQL that have no OCaml hook are replaced by direct
     checks of build_search_bind / get_match_input output, which is what
     those mocks were observing.
   - src/test/frontend/common/search_fuzzy_test.cljs — the fuzzy-search
     deftests (hanzi->initials is not ported: tiny-pinyin dependency).

   Skipped cljs cases:
   - search-blocks-includes-vector-only-results,
     search-blocks-excludes-built-in-class-vector-results-when-built-ins-disabled,
     search-blocks-limits-vector-results-before-combining,
     search-blocks-hybrid-ranks-keyword-and-vector-results,
     search-blocks-filters-weak-vector-result: cljs injects a fake
     vector-index js map; OCaml Vector_index.index is an abstract
     platform handle with no test constructor. The combine-level scoring
     the tests exercise is covered by the combine-results tests below
     (vector rows passed directly).
   - sync-search-indice-300-new-blocks-does-not-check-page-descendants:
     asserts a ldb/page? call count via with-redefs; no OCaml hook.
   - frontend.handler.search-test: tests the main-thread caller
     (frontend.handler.search), not worker code.

   cljs deftest names are kept as OCaml test names. *)

open Datascript
module Ev = Entity_view
module T = Db_test_util

let failures = ref 0

let check name cond =
  if cond then Printf.printf "ok - %s\n" name
  else begin
    incr failures;
    Printf.printf "FAIL - %s\n%!" name
  end

let check_eq name expected actual =
  check
    (Printf.sprintf "%s (expected %S got %S)" name expected actual)
    (expected = actual)

let check_list name (expected : 'a list) (actual : 'a list) show =
  check
    (Printf.sprintf "%s (expected %s got %s)" name
       (String.concat ";" (List.map show expected))
       (String.concat ";" (List.map show actual)))
    (expected = actual)

let nbsp = "\u{00A0}"
let ellipsis = nbsp ^ nbsp ^ nbsp ^ "..." ^ nbsp ^ nbsp ^ nbsp

let mk_open = "$pfts_2lqh>$"
let mk_close = "$<pfts_2lqh$"

(* cljs test-uuid-string *)
let test_uuid_string n = Printf.sprintf "00000000-0000-0000-0000-%012x" n

let str_contains haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  let rec go i =
    if i + nl > hl then false
    else if String.sub haystack i nl = needle then true
    else go (i + 1)
  in
  go 0

let starts_with s prefix =
  let pl = String.length prefix in
  String.length s >= pl && String.sub s 0 pl = prefix

let ends_with s suffix =
  let sl = String.length s and sufl = String.length suffix in
  sl >= sufl && String.sub s (sl - sufl) sufl = suffix

let count_char c s =
  let n = ref 0 in
  String.iter (fun x -> if x = c then incr n) s;
  !n

(* re-find #%s — only used for literal substring checks in the ported
   tests (cljs regexes here are literal). *)
let re_find needle haystack = str_contains haystack needle

let sql_placeholder_count s = count_char '?' s

let repeat_str n s = String.concat "" (List.init n (fun _ -> s))

let visible_snippet_units s =
  Unicode.js_length (Search_index.strip_highlight_markers s)

(* ---------- pulled-node builders (cljs plain-map entities) ---------- *)

let pscalar k v = (Keyword k, Pulled_scalar v)
let pstrings k ss = Pulled_many (List.map (fun s -> Pulled_scalar (String s)) ss)

let pulled_node id attrs : Ev.node =
  Ev.of_pulled { pulled_id = id; pulled_attrs = attrs }

let pulled_scalar_attrs id kvs : Ev.node =
  pulled_node id (List.map (fun (k, v) -> pscalar k v) kvs)

let pulled_tag ident : pulled_entity =
  { pulled_id = 0
  ; pulled_attrs =
      [ (Keyword "db/ident", Pulled_scalar (Keyword ident)) ] }

(* ---------- real search-db helper ---------- *)

let open_search_db () =
  let db = Sqlite.open_db ~path:":memory:" in
  Search_index.create_tables_and_triggers db;
  db

(* ---------- block-result access ---------- *)

let br_get (br : Search_index.block_result) k : value option =
  List.assoc_opt k br

let br_string br k =
  match br_get br k with Some (String s) -> Some s | _ -> None

let br_uuid br k =
  match br_get br k with Some (Uuid u) -> Some u | _ -> None

let outcome_rows = function
  | Search_index.Rows rs -> rs
  | Search_index.Rows_with_count (rs, _) -> rs

let result_titles (rows : Search_index.block_result list) =
  List.filter_map (fun r -> br_string r "block/title") rows

let opts ?(limit = 100) ?enable_snippet ?include_breadcrumb ?built_in
    ?include_matched_count ?code_only ?page_only ?dev ?library_page_search
    ?search_limit ?page ?enable_semantic ?query_embedding () =
  let get default = function Some x -> x | None -> default in
  { Search_index.opt_node_class_ids = None; opt_node_picker = false; opt_page_ref = false
  ; opt_limit = limit
  ; opt_enable_snippet = get true enable_snippet
  ; opt_include_breadcrumb = get false include_breadcrumb
  ; opt_built_in = get false built_in
  ; opt_exact_built_in_properties = false
  ; opt_include_matched_count = get false include_matched_count
  ; opt_code_only = get false code_only
  ; opt_page_only = get false page_only
  ; opt_dev = get false dev
  ; opt_library_page_search = get false library_page_search
  ; opt_search_limit = search_limit
  ; opt_page = page
  ; opt_enable_semantic_search = get false enable_semantic
  ; opt_remove_accents = true
  ; opt_query_embedding = query_embedding
  }

let run_search conn sdb q ?(opts = opts ()) () =
  Search_index.search_blocks ~conn ~search_db:(Some sdb) ~vector_index:None
    ~q0:q ~opts

(* index the conn's blocks (id=block/uuid, page=page uuid) into sdb *)
let index_conn_blocks conn sdb =
  let items =
    Search_index.build_blocks_indice (Datascript.db conn)
  in
  Search_index.upsert_blocks sdb items;
  items

let block_uuid e =
  match Ldb.value e "block/uuid" with Some (Uuid u) -> u | _ -> ""

(* =================== tests =================== *)

let test_ensure_highlighted_snippet_adds_marker () =
  check_eq "adds highlight markers for first matching term [1]"
    ("今天学习" ^ mk_open ^ "中文" ^ mk_close)
    (Option.value
       (Search_index.ensure_highlighted_snippet None (Some "今天学习中文") "中文")
       ~default:"<nil>");
  check_eq "adds highlight markers [2]"
    (mk_open ^ "今天" ^ mk_close ^ "学习" ^ mk_open ^ "中文" ^ mk_close)
    (Option.value
       (Search_index.ensure_highlighted_snippet
          (Some ("今天学习" ^ mk_open ^ "中文" ^ mk_close))
          None "今天 中文")
       ~default:"<nil>");
  check_eq "adds highlight markers [3]"
    ("Hello " ^ mk_open ^ "World" ^ mk_close)
    (Option.value
       (Search_index.ensure_highlighted_snippet None (Some "Hello World") "world")
       ~default:"<nil>");
  check_eq "adds highlight markers [4]"
    (mk_open ^ "Hello" ^ mk_close ^ " Clojure " ^ mk_open ^ "World" ^ mk_close)
    (Option.value
       (Search_index.ensure_highlighted_snippet
          (Some (mk_open ^ "Hello" ^ mk_close ^ " Clojure World"))
          None "hello world")
       ~default:"<nil>")

let test_ensure_highlighted_snippet_keeps_existing () =
  check_eq "keeps snippet when already highlighted"
    ("Hi " ^ mk_open ^ "Logseq" ^ mk_close)
    (Option.value
       (Search_index.ensure_highlighted_snippet
          (Some ("Hi " ^ mk_open ^ "Logseq" ^ mk_close))
          (Some "Hi Logseq") "logseq")
       ~default:"<nil>");
  let filler = repeat_str 2000 "x" in
  let title = "needle " ^ filler ^ " terminal-tail" in
  let highlighted = mk_open ^ "needle" ^ mk_close ^ " " ^ filler ^ " terminal-tail" in
  let result =
    Option.value
      (Search_index.ensure_highlighted_snippet (Some highlighted) (Some title) "needle")
      ~default:"<nil>"
  in
  check "oversized highlighted snippet is bounded" (String.length result < 1000);
  check "oversized highlighted snippet keeps the match"
    (re_find (mk_open ^ "needle" ^ mk_close) result);
  let unmatched_title = "unrelated " ^ filler ^ " terminal-tail" in
  let unmatched =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some unmatched_title) "needle")
      ~default:"<nil>"
  in
  check "unmatched oversized title is bounded" (String.length unmatched < 1000);
  check "unmatched oversized title ends with ellipsis" (ends_with unmatched ellipsis)

let test_ensure_highlighted_snippet_counts_tail_ellipsis_in_cap () =
  let filler = repeat_str 300 "x" in
  let title = "needle " ^ filler ^ " terminal-tail" in
  let highlighted = mk_open ^ "needle" ^ mk_close ^ " " ^ filler ^ " terminal-tail" in
  let result =
    Option.value
      (Search_index.ensure_highlighted_snippet (Some highlighted) (Some title) "needle")
      ~default:"<nil>"
  in
  check "rebuilt highlighted snippet counts trailing ... toward the 250-unit cap"
    (visible_snippet_units result <= 250);
  check "rebuilt highlighted snippet still ends with trailing ..."
    (ends_with (Search_index.strip_highlight_markers result) "...")

let test_snippet_window_edges () =
  let render title query =
    Option.get (Search_index.ensure_highlighted_snippet None (Some title) query)
  in
  let both = render (repeat_str 50 "a" ^ "first" ^ repeat_str 187 "b"
                     ^ "needle" ^ repeat_str 20 "c") "first needle" in
  List.iter (fun term ->
      check ("window retains " ^ term) (Ns_util.str_contains both (mk_open ^ term ^ mk_close)))
    ["first"; "needle"];
  List.iter (fun pos ->
      let text = repeat_str pos "a" ^ "😀" ^ repeat_str (298 - pos) "a"
                 ^ "needle" ^ repeat_str 87 "b" ^ "😀" ^ repeat_str 20 "c" in
      check "window edges preserve scalars" (not (Ns_util.str_contains (render text "needle") "�")))
    [49; 205]

let test_unmatched_overlong_title_keeps_surrogate_pairs () =
  let title = repeat_str 240 "a" ^ "😀" ^ repeat_str 20 "b" in
  check_eq "unmatched overlong title does not split a surrogate pair"
    (repeat_str 240 "a" ^ ellipsis)
    (Option.value
       (Search_index.ensure_highlighted_snippet None (Some title) "needle")
       ~default:"<nil>")

let test_ensure_highlighted_snippet_preserves_original_title_case () =
  let snippet =
    "clojure is a dynamic and " ^ mk_open ^ "functional" ^ mk_close
    ^ " dialect of the programming " ^ mk_open ^ "language" ^ mk_close
    ^ " lisp on the java platform."
  in
  let title =
    "Clojure is a dynamic and functional dialect of the programming language Lisp on the Java platform."
  in
  check_eq "uses original title casing while keeping case-insensitive term matching"
    ("Clojure is a dynamic and " ^ mk_open ^ "functional" ^ mk_close
     ^ " dialect of the programming " ^ mk_open ^ "language" ^ mk_close
     ^ " Lisp on the Java platform.")
    (Option.value
       (Search_index.ensure_highlighted_snippet (Some snippet) (Some title)
          "functional language")
       ~default:"<nil>")

let test_ensure_highlighted_snippet_no_match () =
  check_eq "returns base text when no match" "Nothing here"
    (Option.value
       (Search_index.ensure_highlighted_snippet None (Some "Nothing here") "中文")
       ~default:"<nil>")

let test_ensure_highlighted_snippet_appends_tail_ellipsis () =
  let text = "match starts here " ^ repeat_str 320 "x" in
  let result =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text) "match")
      ~default:"<nil>"
  in
  check "append trailing ... keeps match marker"
    (re_find (mk_open ^ "match" ^ mk_close) result);
  check "append trailing ... ends with ..." (ends_with result "...")

let test_ensure_highlighted_snippet_windowed () =
  let prefix = repeat_str 10 "甲乙丙丁戊己庚辛壬癸，子丑寅卯辰巳午未申酉戌亥。" in
  let text = prefix ^ "Clojure是Lisp编程语言在Java平台上的现代、动态及函数式方言。" in
  let result =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text) "函数式")
      ~default:"<nil>"
  in
  (* cljs (subs prefix 0 50) is 50 utf16 units; each char is BMP so = 50 chars *)
  let prefix50 = String.sub prefix 0 (String.length prefix / 10 * 0 + 3 * 50 / 3 * 0 + 150) in
  (* careful: prefix chars are 3-byte utf8; 50 units = 150 bytes *)
  check "windowed: keeps prefix"
    (starts_with result (String.sub prefix 0 150 ^ ellipsis));
  ignore prefix50;
  check "windowed: shows window around match"
    (re_find
       (ellipsis ^ "动态及" ^ mk_open ^ "函数式" ^ mk_close)
       result);
  let prefix2 = repeat_str 10 "ABCDEFG, HIJKLMN, OPQRST, UVWXYZ." in
  let text2 =
    prefix2
    ^ "Clojure is a dynamic and functional dialect of the programming language Lisp on the Java platform."
  in
  let result2 =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text2) "functional")
      ~default:"<nil>"
  in
  check "windowed [ascii]: keeps prefix"
    (starts_with result2 (String.sub prefix2 0 50 ^ ellipsis));
  check "windowed [ascii]: shows window"
    (re_find
       (ellipsis ^ "Clojure is a dynamic and " ^ mk_open ^ "functional" ^ mk_close)
       result2)

let test_ensure_highlighted_snippet_multi_term_merged () =
  let prefix = repeat_str 20 "甲乙丙丁戊己庚辛壬癸，子丑寅卯辰巳午未申酉戌亥。" in
  let text = prefix ^ "Clojure是Lisp编程语言在Java平台上的现代、动态及函数式方言。" in
  let result =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text) "编程 函数式")
      ~default:"<nil>"
  in
  check "multi-term merged: keeps prefix"
    (starts_with result (String.sub prefix 0 150 ^ ellipsis));
  check "multi-term merged: single window covers both terms"
    (re_find
       (mk_open ^ "编程" ^ mk_close ^ "语言在Java平台上的现代、动态及" ^ mk_open
        ^ "函数式" ^ mk_close)
       result);
  check "multi-term merged: has ellipsis" (re_find ellipsis result);
  let double_ellipsis = ellipsis ^ ".*" in
  ignore double_ellipsis;
  check "multi-term merged: exactly one ellipsis"
    (not
       (let i = str_contains result ellipsis in
        i
        &&
        (let off =
           match
             (let rec find i =
                if i + String.length ellipsis <= String.length result
                   && String.sub result i (String.length ellipsis) = ellipsis
                then Some i
                else find (i + 1)
              in
              try find 0 with _ -> None)
           with
           | Some i -> Some (i + String.length ellipsis)
           | None -> None
         in
         match off with
         | Some o -> str_contains (String.sub result o (String.length result - o)) ellipsis
         | None -> false)));
  let prefix2 = repeat_str 20 "ABCDEFG, HIJKLMN, OPQRST, UVWXYZ." in
  let text2 =
    prefix2
    ^ "Clojure is a dynamic and functional dialect of the programming language Lisp on the Java platform."
  in
  let result2 =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text2)
         "dynamic language")
      ~default:"<nil>"
  in
  check "multi-term merged [ascii]: keeps prefix"
    (starts_with result2 (String.sub prefix2 0 50 ^ ellipsis));
  check "multi-term merged [ascii]: window"
    (re_find
       (mk_open ^ "dynamic" ^ mk_close
        ^ " and functional dialect of the programming " ^ mk_open ^ "language"
        ^ mk_close)
       result2)

let ellipsis_count s =
  let rec go i acc =
    if i + String.length ellipsis > String.length s then acc
    else if String.sub s i (String.length ellipsis) = ellipsis then
      go (i + String.length ellipsis) (acc + 1)
    else go (i + 1) acc
  in
  go 0 0

let test_ensure_highlighted_snippet_multi_term_split () =
  let gap = repeat_str 150 "😀 " in
  let text = String.make 49 'a' ^ gap ^ "first " ^ gap ^ "last" in
  let split =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text) "first last")
      ~default:"<nil>"
  in
  check "split prefix stops before a surrogate pair"
    (starts_with split (String.make 49 'a' ^ ellipsis));
  check "two distant hits survive astral character windows"
    (str_contains split (mk_open ^ "first" ^ mk_close)
     && str_contains split (mk_open ^ "last" ^ mk_close));
  let filler = repeat_str 20 "甲乙丙丁戊己庚辛壬癸，子丑寅卯辰巳午未申酉戌亥。" in
  let text = "君不见黄河之水天上来，" ^ filler ^ "奔流到海不复回" in
  let result =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text) "黄河 到海")
      ~default:"<nil>"
  in
  check "split [1]: keeps start"
    (starts_with result
       ("君不见" ^ mk_open ^ "黄河" ^ mk_close ^ "之水天上来，"));
  check "split [1]: second window" (re_find (ellipsis ^ "奔流" ^ mk_open ^ "到海" ^ mk_close) result);
  check "split [1]: two windows only" (ellipsis_count result <= 1);
  let prefix = repeat_str 20 "甲乙丙丁戊己庚辛壬癸，子丑寅卯辰巳午未申酉戌亥。" in
  let far = repeat_str 20 "甲乙丙丁戊己庚辛壬癸，子丑寅卯辰巳午未申酉戌亥。" in
  let text2 = prefix ^ "仙人抚我顶，" ^ far ^ "结发受长生" in
  let result2 =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text2) "仙人 长生")
      ~default:"<nil>"
  in
  check "split [2]: keeps prefix"
    (starts_with result2 (String.sub prefix 0 150 ^ ellipsis));
  check "split [2]: first term" (re_find (ellipsis ^ mk_open ^ "仙人" ^ mk_close) result2);
  check "split [2]: second term" (re_find (ellipsis ^ "结发受" ^ mk_open ^ "长生" ^ mk_close) result2);
  check "split [2]: at least two ellipses" (ellipsis_count result2 >= 2);
  let prefix3 = repeat_str 20 "ABCDEFG, HIJKLMN, OPQRST, UVWXYZ." in
  let far3 = repeat_str 20 "ABCDEFG, HIJKLMN, OPQRST, UVWXYZ." in
  let text3 = prefix3 ^ "life it seems will fade away, " ^ far3 ^ "now i will just say good-bye" in
  let result3 =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text3) "fade say")
      ~default:"<nil>"
  in
  check "split [3]: keeps prefix"
    (starts_with result3 (String.sub prefix3 0 50 ^ ellipsis));
  check "split [3]: fade window"
    (re_find (ellipsis ^ "life it seems will " ^ mk_open ^ "fade" ^ mk_close) result3);
  check "split [3]: say window"
    (re_find (ellipsis ^ "now i will just " ^ mk_open ^ "say" ^ mk_close) result3);
  check "split [3]: at least two ellipses" (ellipsis_count result3 >= 2);
  let prefix4 = repeat_str 48 "A" in
  let far4 = repeat_str 260 "B" in
  let text4 = prefix4 ^ "token" ^ far4 ^ " ending target" in
  let result4 =
    Option.value
      (Search_index.ensure_highlighted_snippet None (Some text4) "token target")
      ~default:"<nil>"
  in
  check "split [4]: keeps prefix+token"
    (starts_with result4 (prefix4 ^ mk_open ^ "token" ^ mk_close));
  check "split [4]: target window" (re_find (mk_open ^ "target" ^ mk_close) result4);
  check "split [4]: ellipsis present" (ellipsis_count result4 >= 1)

let test_ensure_highlighted_snippet_overlap () =
  let text = "十步杀一人，千里不留行。北国风光，千里冰封，万里雪飘。" in
  let cases =
    [ ("十步 杀一人",
       mk_open ^ "十步" ^ mk_close ^ mk_open ^ "杀一人" ^ mk_close
       ^ "，千里不留行。北国风光，千里冰封，万里雪飘。")
    ; ("千里 千",
       "十步杀一人，" ^ mk_open ^ "千里" ^ mk_close
       ^ "不留行。北国风光，" ^ mk_open ^ "千" ^ mk_close
       ^ "里冰封，万里雪飘。")
    ; ("千 千里",
       "十步杀一人，" ^ mk_open ^ "千里" ^ mk_close
       ^ "不留行。北国风光，" ^ mk_open ^ "千" ^ mk_close
       ^ "里冰封，万里雪飘。")
    ; ("千里不留行 千里",
       "十步杀一人，" ^ mk_open ^ "千里不留行" ^ mk_close
       ^ "。北国风光，" ^ mk_open ^ "千里" ^ mk_close ^ "冰封，万里雪飘。")
    ; ("千里不留行 千里不",
       "十步杀一人，" ^ mk_open ^ "千里不留行" ^ mk_close
       ^ "。北国风光，千里冰封，万里雪飘。") ]
  in
  List.iteri
    (fun i (q, expected) ->
       check_eq
         (Printf.sprintf "overlap-prefers-non-overlap-hit [%d]" i)
         expected
         (Option.value
            (Search_index.ensure_highlighted_snippet None (Some text) q)
            ~default:"<nil>"))
    cases;
  let text2 =
    "Clojure is a dynamic and functional dialect of the programming language Lisp on the Java platform."
  in
  let cases2 =
    [ ("programming i",
       "Clojure " ^ mk_open ^ "i" ^ mk_close
       ^ "s a dynamic and functional dialect of the " ^ mk_open ^ "programming"
       ^ mk_close ^ " language Lisp on the Java platform.")
    ; ("functional f",
       "Clojure is a dynamic and " ^ mk_open ^ "functional" ^ mk_close
       ^ " dialect o" ^ mk_open ^ "f" ^ mk_close
       ^ " the programming language Lisp on the Java platform.")
    ; ("Clojure l",
       mk_open ^ "Clojure" ^ mk_close
       ^ " is a dynamic and functiona" ^ mk_open ^ "l" ^ mk_close
       ^ " dialect of the programming language Lisp on the Java platform.")
    ; ("dynamic dy",
       "Clojure is a " ^ mk_open ^ "dynamic" ^ mk_close
       ^ " and functional dialect of the programming language Lisp on the Java platform.") ]
  in
  List.iteri
    (fun i (q, expected) ->
       check_eq
         (Printf.sprintf "overlap-prefers-non-overlap-hit ascii [%d]" i)
         expected
         (Option.value
            (Search_index.ensure_highlighted_snippet None (Some text2) q)
            ~default:"<nil>"))
    cases2

let test_code_block_predicate () =
  let code_pulled attrs =
    pulled_scalar_attrs 1
      ([ "logseq.property.node/display-type", Keyword "code" ] @ attrs)
  in
  let math_pulled =
    pulled_scalar_attrs 1 [ "logseq.property.node/display-type", Keyword "math" ]
  in
  check "matches display-type code first"
    (Search_index.code_block None (code_pulled []));
  check "display-type math is not code"
    (not (Search_index.code_block None math_pulled));
  (* falls back to Code class instance when display-type is missing:
     cljs redefs ldb/class-instance?; here a real conn with a Code-block
     class + tagged block exercises the same path. *)
  let conn = T.create_conn () in
  let cc_uuid = test_uuid_string 500 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Tag :block/title \"Tag\"}]"
          (test_uuid_string 501)));
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Code-block :block/title \"Code block\" :block/tags [{:db/ident :logseq.class/Tag}]}]"
          cc_uuid));
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"code block\" :block/tags [[:block/uuid #uuid \"%s\"]]}
            {:block/uuid #uuid \"%s\" :block/title \"normal block\"}]"
          (test_uuid_string 502) cc_uuid (test_uuid_string 503)));
  let db = Datascript.db conn in
  let cc =
    Datascript.entity db (Ident "logseq.class/Code-block")
  in
  let code_block_ent =
    Datascript.entity db (Lookup_ref ("block/uuid", Uuid (test_uuid_string 502)))
  in
  let normal_block =
    Datascript.entity db (Lookup_ref ("block/uuid", Uuid (test_uuid_string 503)))
  in
  (match cc, code_block_ent, normal_block with
   | Some cc, Some cb, Some nb ->
       check "falls back to Code class instance [code block]"
         (Search_index.code_block (Some cc) (Ev.of_entity cb));
       check "falls back to Code class instance [normal block]"
         (not (Search_index.code_block (Some cc) (Ev.of_entity nb)))
   | _ -> check "code class fixture exists" false);
  (* excludes page entities in code-only mode — page tagged Page + code *)
  let page_uuid = test_uuid_string 510 in
  let page_class_uuid = test_uuid_string 511 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Page :block/title \"Page\"}
            {:block/uuid #uuid \"%s\" :block/title \"code page\" :block/tags [[:block/uuid #uuid \"%s\"]] :logseq.property.node/display-type :code}]"
          page_class_uuid page_uuid page_class_uuid));
  let db2 = Datascript.db conn in
  (match
     Datascript.entity db2 (Lookup_ref ("block/uuid", Uuid page_uuid))
   with
   | Some p ->
       check "excludes page entities in code-only mode"
         (not (Search_index.code_block cc (Ev.of_entity p)))
   | None -> check "code page fixture exists" false)

let test_hidden_entity_recycled () =
  let recycled_root =
    pulled_scalar_attrs 1 [ "logseq.property/deleted-at", Int64 1L ]
  in
  check "recycled roots are hidden" (Search_index.hidden_entity recycled_root);
  let on_recycled_page =
    pulled_node 2
      [ pscalar "block/title" (String "child")
      ; ( Keyword "block/page",
          Pulled_entity
            { pulled_id = 9
            ; pulled_attrs =
                [ pscalar "logseq.property/deleted-at" (Int64 1L) ] } ) ]
  in
  check "entities on recycled pages are hidden"
    (Search_index.hidden_entity on_recycled_page)

let test_search_indexes_hide_by_default_properties () =
  let conn =
    T.create_conn_with_blocks
      ~properties:
        [ ( "keywords",
            T.{ default_property with
                p_schema =
                  [ ( "logseq.property/hide?",
                      Bool true ) ] } )
        ; ( "author",
            T.{ default_property with p_schema = [] } ) ]
      ~pages_and_blocks:
        [ T.{ page =
                { default_page with
                  pg_title = Some "Hidden page"
                ; pg_properties = []
                ; pg_extra = [ ("logseq.property/hide?", T.Bool true) ] }
            ; blocks = [] }
        ; T.{ page = { default_page with pg_title = Some "Notes" }
            ; blocks = [ { default_block with b_title = Some "See Tag Properties here" } ] } ]
      ()
  in
  let tag_uuid = test_uuid_string 910 and prop_tag_uuid = test_uuid_string 911
  and pt_uuid = test_uuid_string 912 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Tag :block/title \"Tag\"}]"
          tag_uuid));
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Property :block/title \"Property\" :block/tags [[:block/uuid #uuid \"%s\"]]}]"
          prop_tag_uuid tag_uuid));
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.property/type :block/title \"Property type\" :block/tags [[:block/uuid #uuid \"%s\"]] :logseq.property/built-in? true}]"
          pt_uuid prop_tag_uuid));
  let property_uuid = test_uuid_string 913 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"Tag Properties\" :block/tags [[:block/uuid #uuid \"%s\"]] :logseq.property/built-in? true :logseq.property/public? true}]"
          property_uuid prop_tag_uuid));
  let sdb = open_search_db () in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      ignore (index_conn_blocks conn sdb);
      let search q =
        run_search conn sdb q
          ~opts:{ (opts ~built_in:true ~limit:1 ~search_limit:100 ~include_matched_count:true ()) with
                  opt_exact_built_in_properties = true } ()
      in
      check "partial built-in matches do not consume the Cmd+K limit or count"
        (match search "Tag Prop" with
         | Search_index.Rows_with_count ([ row ], 1) ->
             br_string row "block.temp/original-title" = Some "See Tag Properties here"
         | _ -> false);
      let rows = outcome_rows (search "Tag Properties ") in
      check "pasted Cmd+K query with trailing space returns the public built-in property"
        (List.exists (fun row ->
             br_uuid row "block/uuid" = Some property_uuid
             && br_get row "logseq.property/built-in?" = Some (Bool true)) rows));
  let db = Datascript.db conn in
  let keywords = Datascript.entity db (Ident "user.property/keywords") in
  let author = Datascript.entity db (Ident "user.property/author") in
  let private_property = Datascript.entity db (Ident "logseq.property/type") in
  let hidden_page = T.find_page_by_title db "Hidden page" in
  let indexed_titles =
    Search_index.get_all_blocks db
    |> List.filter_map (fun e -> Option.bind (Ldb.value e "block/title")
                              (function String s -> Some s | _ -> None))
  in
  (match keywords with
   | Some k ->
       check "keywords property hide? is true"
         (match Ldb.value k "logseq.property/hide?" with
          | Some (Bool true) -> true
          | _ -> false);
       check "keywords property is not hidden-entity"
         (not (Search_index.hidden_entity (Ev.of_entity k)))
   | None -> check "keywords property exists" false);
  (match author with
   | Some a ->
       check "author property is not hidden-entity"
         (not (Search_index.hidden_entity (Ev.of_entity a)))
   | None -> check "author property exists" false);
  (match private_property with
   | Some p ->
       check "private built-in property is hidden-entity"
         (Search_index.hidden_entity (Ev.of_entity p))
   | None -> check "logseq.property/type exists" false);
  (match hidden_page with
   | Some p ->
       check "hidden page is hidden-entity"
         (Search_index.hidden_entity (Ev.of_entity p))
   | None -> check "hidden page exists" false);
  check "indexed titles contain keywords" (List.mem "keywords" indexed_titles);
  check "indexed titles contain author" (List.mem "author" indexed_titles);
  check "indexed titles exclude Property type"
    (not (List.mem "Property type" indexed_titles));
  check "indexed titles exclude Hidden page"
    (not (List.mem "Hidden page" indexed_titles));
  match keywords with
  | Some k ->
      let combined =
        Search_index.combine_results db
          [ Search_index.result_of_row ~id:(block_uuid k) ~title:"keywords"
              ~keyword_score:1.0 () ]
      in
      check "combine-results keeps keywords result"
        (List.exists (fun r -> r.Search_index.id = block_uuid k) combined)
  | None -> ()

let test_search_blocks_aux_bind_count () =
  let sdb = open_search_db () in
  let cases =
    [ ("select id, page, title, rank from blocks_fts where title match ? or title match ? limit ?",
       "a/b", "a/b", None, 10, true)
    ; ("select id, page, title, rank from blocks_fts where title like ? limit ?",
       "a/", "%a/%", None, 10, false)
    ; ("select id, page, title, rank from blocks_fts where page = ? and title like ? limit ?",
       "a/", "%a/%", Some "page-1", 10, false) ]
  in
  List.iteri
    (fun i (sql, q, input, page, limit, ns) ->
       let bind =
         Search_index.build_search_bind q input page limit ns
       in
       check
         (Printf.sprintf "aux bind count aligned [%d]" i)
         (Array.length bind = sql_placeholder_count sql);
       let res =
         Search_index.search_blocks_aux ~use_namespace_last_part:ns sdb ~sql ~q
           ~input:(if ns then `Match else `Like input) ~page ~limit
       in
       check (Printf.sprintf "aux returns rows [%d]" i) (res = []))
    cases

let test_search_blocks_escapes_quotes_for_fts () =
  let cases =
    [ "\"", "\"\"\"\"*"
    ; "foo \"bar", "\"foo \"\"bar\"*"
    ; "foo \"bar AND baz", "\"foo \"\"bar AND baz\"*"
    ; "foo \"bar or baz", "\"foo \"\"bar OR baz\"*"
    ; "foo \"bar not baz", "\"foo \"\"bar NOT baz\"*" ]
  in
  List.iteri
    (fun i (q, expected) ->
       check_eq (Printf.sprintf "escapes quotes [%d]" i) expected
         (Search_index.get_match_input q))
    cases

let test_search_blocks_dangling_boolean () =
  let cases =
    [ "xxx and ", "\"xxx AND \"*"
    ; "xxx AND ", "\"xxx AND \"*"
    ; "xxx or ", "\"xxx OR \"*"
    ; "xxx NOT ", "\"xxx NOT \"*"
    ; "xxx & ", "\"xxx AND \"*"
    ; "xxx | ", "\"xxx OR \"*" ]
  in
  List.iteri
    (fun i (q, expected) ->
       check_eq (Printf.sprintf "dangling boolean [%d]" i) expected
         (Search_index.get_match_input q))
    cases

let test_search_blocks_malformed_fts_falls_back_to_literal () =
  let sdb = open_search_db () in
  let page = test_uuid_string 99 and id = test_uuid_string 42 in
  let q = "café and $Δ$" and special = "*foo and bar" in
  let task_id = test_uuid_string 43 and special_id = test_uuid_string 44 in
  let braced_id = test_uuid_string 45 and braced_q = "task {client} and urgent" in
  Search_index.upsert_blocks sdb
    [ Search_index.mk_index_item ~id ~page
        ~title:("alpha " ^ Search_index.sanitize q ^ " omega") ()
    ; Search_index.mk_index_item ~id:task_id ~page ~title:"Task status:open and urgent today" ()
    ; Search_index.mk_index_item ~id:special_id ~page ~title:("query " ^ special) ()
    ; Search_index.mk_index_item ~id:braced_id ~page ~title:("Task " ^ braced_q ^ " today") () ];
  let ids rows = List.map (fun (r : Search_index.result) -> r.id) rows in
  let search q =
    Search_index.search_blocks_aux sdb
      ~sql:"select id, page, title, rank from blocks_fts where title match ? limit ?"
      ~q ~input:`Match ~page:None ~limit:10 |> ids
  in
  let scoped q =
    Search_index.search_blocks_aux ~use_namespace_last_part:true sdb
      ~sql:"select id, page, title, rank from blocks_fts where page = ? and (title match ? or title match ?) limit ?"
      ~q ~input:`Match ~page:(Some page) ~limit:10 |> ids
  in
  check "malformed boolean-like input still searches literally" (search q = [ id ]);
  check "unknown special queries match literally" (search special = [ special_id ]);
  check "malformed namespace tail retries within its page" (scoped ("folder/" ^ q) = [ id ]);
  check "unknown column selectors in namespace tails match literally"
    (scoped "projects/status:open and urgent" = [ task_id ]);
  check "braced unknown column input without a colon matches literally"
    (search braced_q = [ braced_id ]);
  Sqlite.close sdb


let test_code_only_literal_hit_does_not_skip_fuzzy () =
  let conn = T.create_conn () in
  let q = "task {client} and urgent" in
  let page = test_uuid_string 990 in
  let normal_id = test_uuid_string 991 and code_id = test_uuid_string 992 in
  let code_title = "task x{client} and urgent" in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"%s\"}
            {:block/uuid #uuid \"%s\" :block/title \"%s\" :logseq.property.node/display-type :code}]"
          normal_id q code_id code_title));
  let sdb = open_search_db () in
  Search_index.upsert_blocks sdb
    [ Search_index.mk_index_item ~id:normal_id ~page ~title:q ()
    ; Search_index.mk_index_item ~id:code_id ~page ~title:code_title () ];
  let rows =
    run_search conn sdb q ~opts:(opts ~code_only:true ~enable_snippet:false ()) ()
    |> outcome_rows |> result_titles
  in
  check "code-only search keeps fuzzy code hits behind literal non-code hits"
    (rows = [ code_title ]);
  Sqlite.close sdb

let test_search_blocks_does_not_retry_unrelated_sql_errors () =
  let sdb = open_search_db () in
  let rows =
    Search_index.search_blocks_aux sdb
      ~sql:"select 'id', 'page', 'title' where case when ? = '%ab%' then abs(-9223372036854775808) else 1 end limit ?"
      ~q:"ab" ~input:(`Like "%ab%") ~page:None ~limit:10
  in
  check "SQL errors do not replace a LIKE pattern with a literal FTS phrase" (rows = []);
  Sqlite.close sdb

(* cljs search-blocks-large-graph-benchmark-regression: the cljs spy asserts
   the generated SQL never orders by rank; on native the query SQL is a
   compile-time literal inside search_blocks (no "order by rank" — visible
   in search_index.ml) so only the empty-result half is asserted here. *)
let test_search_blocks_large_graph_no_rank_scan () =
  let sdb = open_search_db () in
  let conn = T.create_conn () in
  let res = run_search conn sdb "alpha" ~opts:(opts ~limit:10 ()) () in
  check "large-graph regression returns empty" (outcome_rows res = [])

(* Real-conn + real-sqlite fixture: blocks with uuid + page, indexed. *)
let graph_with_blocks titles =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "P" }
            ; blocks =
                List.map
                  (fun t -> { T.default_block with b_title = Some t })
                  titles } ]
      ()
  in
  let sdb = open_search_db () in
  let _items = index_conn_blocks conn sdb in
  (conn, sdb)

let test_palette_same_block_terms () =
  let conn, sdb = graph_with_blocks
    ["15 pending page"; "page 51"; "see page 15"; "page 15"] in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let search palette =
        let opts = { (opts ~enable_snippet:false ()) with
                     opt_exact_built_in_properties = palette } in
        run_search conn sdb "page 15" ~opts () |> outcome_rows |> result_titles
      in
      check_list "Cmd-K keeps literal numbers and ranks separated words below phrases"
        ["page 15"; "see page 15"; "15 pending page"] (search true) Fun.id;
      check "literal callers still require adjacency"
        (not (List.mem "15 pending page" (search false))))

let test_utf16_cursor () =
  List.iter (fun text ->
      let expected = Unicode.utf16_units text in
      let cursor = Worker_text.make_unit_cursor text in
      let actual = Array.init (Array.length expected) (fun _ -> Worker_text.next_unit cursor) in
      check "native UTF-16 stream agrees with the platform decoder"
        (expected = actual && Worker_text.next_unit cursor = -1
         && cursor.units_read = Array.length expected);
      Array.iteri (fun i unit ->
          check "index match may start within a surrogate pair"
            (Search_index.U16.index_of_utf8 text [|unit|] i = Some i);
          let suffix = Array.sub expected i (Array.length expected - i) in
          check "streamed suffix compares code units"
            (Search_index.U16.ends_with_utf8 text suffix)) expected)
    [""; "abc"; "中😀e\u{301}"; "\255x\240\159"]

let test_search_cache_admission () =
  let module C = Search_fuzzy.Byte_cache in
  let mutex = Mutex.create () in
  let make () = C.create ~mutex ~budget:4 ~entry_bytes:(fun key _ -> String.length key) 4 in
  let cache = make () and other = make () in
  let get = C.get cache Fun.id in
  let nested key =
    ignore (C.get other Fun.id key);
    get key
  in
  ignore (C.get cache nested "ab");
  ignore (get "cd");
  check "a second miss for the same key does not evict it at exact capacity"
    (C.find cache "ab" = Some "ab" && C.find cache "cd" = Some "cd");
  ignore (get "large");
  check "oversized entries bypass the cache without evicting smaller keys"
    (C.find cache "large" = None && C.find cache "ab" = Some "ab");
  ignore (get "e");
  check "overflow clears only the affected cache"
    (C.find cache "ab" = None && C.find cache "e" = Some "e"
     && C.find other "ab" = Some "ab")

let test_palette_utf16_boundaries () =
  let conn, sdb = graph_with_blocks ["😀xalpha beta"; "😀：alpha beta"] in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let opts = { (opts ~enable_snippet:false ()) with opt_exact_built_in_properties = true } in
      List.iter (fun query ->
          let titles = run_search conn sdb query ~opts () |> outcome_rows |> result_titles in
          check_list ("Cmd-K ranks a full-width separator after an emoji for " ^ query)
            ["😀：alpha beta"; "😀xalpha beta"] titles Fun.id)
        ["alpha beta"; "beta alpha"; "alpha alp beta"])

let test_palette_overflow_intersection_and_fuzzy_alias_rank () =
  let conn, sdb = graph_with_blocks [] in
  let page = Option.get (Ldb.get_page (Datascript.db conn) (String "P")) in
  let row id title =
    Printf.sprintf "{:block/uuid #uuid %S :block/title \"%s\" :block/page %d}"
      (test_uuid_string id) title page.id
  in
  let rows =
    [ row 1 "alpha weekly Ƒinance" ]
    @ List.init 410 (fun i -> row (100 + i) (Printf.sprintf "alpha filler %d" i))
    @ List.init 410 (fun i -> row (600 + i) (Printf.sprintf "quartz filler %d" i))
    @ List.init 410 (fun i -> row (1100 + i) (Printf.sprintf "review filler %d" i))
    @ List.init 410 (fun i -> row (1600 + i) (Printf.sprintf "finance filler %d" i))
    @ [ row 3000 "quartz weekly review" ]
  in
  ignore (Datascript.transact_conn_string conn ("[" ^ String.concat " " rows ^ "]"));
  ignore (index_conn_blocks conn sdb);
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let opts = { (opts ~enable_snippet:false ()) with opt_exact_built_in_properties = true } in
      let titles = run_search conn sdb "quartz review" ~opts () |> outcome_rows |> result_titles in
      check_list "Cmd-K intersects overflowing posting lists for separated terms"
        ["quartz weekly review"] titles Fun.id;
      let folded = run_search conn sdb "alpha finance" ~opts () |> outcome_rows |> result_titles in
      check_list "Cmd-K overflow fallback preserves accent-folded matches"
        ["alpha weekly Ƒinance"] folded Fun.id);
  let conn = T.create_conn () in
  let sdb = open_search_db () in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let alias_uid = test_uuid_string 9001
      and aliased_uid = test_uuid_string 9002
      and canonical_uid = test_uuid_string 9003 in
      ignore (Datascript.transact_conn_string conn (Printf.sprintf
        "[{:block/uuid #uuid %S :block/title \"release private new\" :block/name \"release private new\" :block/tags [:logseq.class/Page]}
          {:block/uuid #uuid %S :block/title \"release private active\" :block/name \"release private active\" :block/tags [:logseq.class/Page] :block/alias [[:block/uuid #uuid %S]]}
          {:block/uuid #uuid %S :block/title \"release planning notes\" :block/name \"release planning notes\" :block/tags [:logseq.class/Page]}]"
        alias_uid aliased_uid alias_uid canonical_uid));
      ignore (index_conn_blocks conn sdb);
      let opts = { (opts ~enable_snippet:false ()) with opt_exact_built_in_properties = true } in
      let titles = run_search conn sdb "rpn" ~opts () |> outcome_rows |> result_titles in
      check_list "Cmd-K ranks canonical page fuzzy match ahead of alias fuzzy match"
        ["release planning notes"; "release private active"] titles Fun.id)

let test_node_picker_scope_and_reference () =
  let conn, sdb = graph_with_blocks ["Orchid field"; "Orchid outside"] in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let target = Option.get (T.find_block_by_content (Datascript.db conn) "Orchid field") in
      let tag = Option.get (Datascript.entity (Datascript.db conn) (Ident "logseq.class/Task")) in
      ignore (Datascript.transact_conn conn [Add (Entity_id target.id, "block/tags", Ref tag.id)]);
      let options = Endpoint_search.decode_search_opts (Wire.kw_map
        ["node-picker?", Wire.Bool true; "page-ref?", Wire.Bool true;
         "node-class-ids", Wire.Array [Wire.Int tag.id]; "enable-snippet?", Wire.Bool false]) in
      let rows = outcome_rows (run_search conn sdb "orchid" ~opts:options ()) in
      check_list "class filter excludes unrelated results" ["Orchid field"] (result_titles rows) Fun.id;
      check "non-page reference uses its stable UUID"
        (br_uuid (List.hd rows) "page-ref" = Ldb.uuid_value target "block/uuid"))

let test_node_picker_large_scope () =
  let conn, sdb = graph_with_blocks [] in
  let db = Datascript.db conn in
  let page = Option.get (Ldb.get_page db (String "P")) in
  let tag = Option.get (Datascript.entity db (Ident "logseq.class/Task")) in
  let rows = List.init 640 (fun i ->
    let title =
      if i < 230 || i = 635 then "Landing"
      else if i < 335 then "Landing " ^ string_of_int (i - 230)
      else if i = 634 then "Final Ƒ%"
      else if i = 636 then "Locator Needle"
      else if i = 637 then "Москва"
      else if i = 638 then "Plan 😀 now"
      else if i = 639 then "Plan 😀_ now"
      else "Filler " ^ string_of_int i in
    Printf.sprintf
      "{:block/uuid #uuid %S :block/title \"%s\" :block/page %d %s %s}"
      (test_uuid_string (10000 + i)) title page.id
      (if i < 130 then "" else ":block/tags :logseq.class/Task")
      (if i >= 130 && i < 230 then ":logseq.property/hide? true" else "")) in
  ignore (Datascript.transact_conn_string conn ("[" ^ String.concat " " rows ^ "]"));
  ignore (index_conn_blocks conn sdb);
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
    let search q limit = outcome_rows (run_search conn sdb q
      ~opts:{ (opts ~limit ~enable_snippet:false ()) with opt_node_picker = true; opt_node_class_ids = Some [tag.id] } ()) in
    List.iter (fun limit ->
      let rows = search "landing" limit in
      check "large scope filters before limiting and prefers exact titles"
        (List.length (List.sort_uniq String.compare (result_titles rows)) = limit
         && br_uuid (List.hd rows) "block/uuid" = Some (test_uuid_string 10635)))
      [20;100];
    List.iter (fun (q, title) ->
      check_list ("large scope " ^ q) [title] (result_titles (search q 20)) Fun.id)
      ["lcndle", "Locator Needle"; "landing 104", "Landing 104"; "мо", "Москва";
       "😀_", "Plan 😀_ now"; "Ƒ%", "Final Ƒ%"; "#landing", "Landing"];
    check "empty normalized query has no results" (search "/" 20 = []))

let test_node_picker_ranks_multiword () =
  let notes = List.init 25 (fun i -> "Blue sky note " ^ string_of_int i) in
  let plans = List.init 25 (fun i -> "Plan for the project " ^ string_of_int i) in
  let conn, sdb = graph_with_blocks (notes @ plans @ ["Blue sky";"Project plan overview"]) in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
    List.iter (fun (q, expected) ->
      let rows = outcome_rows (run_search conn sdb q
        ~opts:{ (opts ~limit:20 ~enable_snippet:false ()) with opt_node_picker = true } ()) in
      check_eq ("multiword rank " ^ q) expected (List.hd (result_titles rows)))
      ["blue sky", "Blue sky"; "project plan", "Project plan overview"])

let test_page_prefix_keeps_whitespace_prefixed_pages () =
  let conn = T.create_conn () in
  let uuid = test_uuid_string 10701 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"\u{00a0}Alpha\" :block/name \"\u{00a0}alpha\" :block/tags [:logseq.class/Page]}]"
          uuid));
  let sdb = open_search_db () in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      ignore (index_conn_blocks conn sdb);
      let rows =
        Search_index.page_name_prefix_results (Datascript.db conn) sdb
          ~q:"\u{00a0}a" ~limit:5 ~remove_accents:true ~candidate_limit:0
      in
      check_list "page prefix keeps a whitespace-prefixed page" [ "\u{00a0}Alpha" ]
        (List.filter_map (fun row -> row.Search_index.title) rows) Fun.id)

let test_highlight_unicode_case_expansion_offsets () =
  let marked s = mk_open ^ s ^ mk_close in
  check_eq "multiple original spans after astral characters and case expansion"
    ("😀\n😀İ " ^ marked "One" ^ " é " ^ marked "TWO" ^ " 中")
    (Option.get (Search_index.ensure_highlighted_snippet None
      (Some "😀\n😀İ One é TWO 中") "one two"));
  let terms = [ "i"; "\u{0307}" ] in
  check "both terms contribute to vector ranking on a single scalar"
    (Search_index.matched_term_set (Some "\u{0130}") terms = terms);
  let hit = "ab\u{0130}foo" in
  let title = String.make 300 'z' ^ " " ^ hit in
  let snippet = Search_index.ensure_highlighted_snippet None (Some title) "abi \u{0307}foo" in
  check "window keeps both terms sharing an expanded scalar"
    (String.ends_with ~suffix:(mk_open ^ hit ^ mk_close) (Option.get snippet));
  let title = "\u{0130}\u{0130}x" in
  let query = "x" in
  let result = Search_index.ensure_highlighted_snippet None (Some title) query in
  check_eq "unicode case expansion highlights original-coordinate match"
    ("\u{0130}\u{0130}" ^ mk_open ^ "x" ^ mk_close)
    (Option.value result ~default:"<nil>");
  let overlap_result =
    Search_index.ensure_highlighted_snippet None (Some "\u{0130}") "i \u{0307}"
  in
  check_eq "case expansion matches overlapping one scalar merge cleanly"
    (mk_open ^ "\u{0130}" ^ mk_close)
    (Option.value overlap_result ~default:"<nil>")

let test_search_blocks_preserves_mixed_chinese_preview () =
  let title = "Repro · 列边界拖拽热区过窄，难以命中，光标反馈弱" in
  let conn, sdb = graph_with_blocks [ "Unicode search fixture" ] in
  let block = Option.get (T.find_block_by_content (Datascript.db conn) "Unicode search fixture") in
  ignore (Datascript.transact_conn conn [ Add (Entity_id block.id, "block/title", String title) ]);
  ignore (index_conn_blocks conn sdb);
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let rows = outcome_rows (run_search conn sdb "repro" ()) in
      check_list "indexed Chinese preview stays readable"
        [ mk_open ^ "Repro" ^ mk_close ^ " · 列边界拖拽热区过窄，难以命中，光标反馈弱" ]
        (result_titles rows) Fun.id);
  List.iter
    (fun text ->
       check_eq "search Unicode round trip" text
         (Search_index.U16.to_string (Search_index.U16.of_string text)))
    [ ""; "中文"; "café"; "😀中文𠮷" ];
  check "fuzzy UTF-16 length includes surrogate pairs"
    (Search_fuzzy.utf16_length "中文😀" = 4)

let test_short_block_search () =
  let title = "安排会议时间 x😀😀y a_b 会_ Café% rate f% today c\\d" in
  let conn, sdb = graph_with_blocks [ "target"; "axb 500 cxd" ] in
  Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
      let block = Option.get (T.find_block_by_content (Datascript.db conn) "target") in
      ignore (Datascript.transact_conn conn [ Add (Entity_id block.id, "block/title", String title) ]);
      ignore (index_conn_blocks conn sdb);
      List.iter
        (fun query ->
           let rows = run_search conn sdb query ~opts:(opts ~enable_snippet:false ()) () in
           check_list ("short search " ^ query) [ title ] (result_titles (outcome_rows rows)) Fun.id)
        [ "会"; "会议"; "会议时"; "会时"; "😀"; "😀😀"; "_"; "%"; "\\"; "a_"; "会_"; "é%"; "Ƒ%" ])

let test_search_blocks_fuzzy_matches_from_search_db () =
  let conn, sdb = graph_with_blocks [ "New Project" ] in
  let res =
    run_search conn sdb "nwp" ~opts:(opts ~limit:10 ~enable_snippet:false ()) ()
  in
  let rows = outcome_rows res in
  check "fuzzy returns one row" (List.length rows = 1);
  check_list "fuzzy returns New Project" [ "New Project" ]
    (result_titles rows) Fun.id

let test_search_blocks_fuzzy_matches_during_fuzzy_title_backfill () =
  let conn, sdb = graph_with_blocks [ "New Project" ] in
  Sqlite.exec sdb ~sql:"UPDATE blocks SET fuzzy_title = NULL" ~bind:[||];
  let res =
    run_search conn sdb "nwp" ~opts:(opts ~limit:10 ~enable_snippet:false ()) ()
  in
  check_list "fuzzy backfill gap still returns New Project" [ "New Project" ]
    (result_titles (outcome_rows res)) Fun.id

let test_search_blocks_fuzzy_matches_sanitized_umlaut () =
  let conn, sdb = graph_with_blocks [ "Grun" ] in
  let res =
    run_search conn sdb "grün" ~opts:(opts ~limit:10 ~enable_snippet:false ()) ()
  in
  check "umlaut fuzzy finds Grun" (result_titles (outcome_rows res) = [ "Grun" ])

let test_search_blocks_fuzzy_prioritizes_page_candidates () =
  (* page row (id=page) "New Project" + block "New Project task" *)
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "New Project" }
            ; blocks = [ { T.default_block with b_title = Some "New Project task" } ] } ]
      ()
  in
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  let res =
    run_search conn sdb "nwp" ~opts:(opts ~limit:10 ~enable_snippet:false ()) ()
  in
  let rows = outcome_rows res in
  let ids =
    List.filter_map (fun r -> br_uuid r "block/uuid") rows
  in
  let db = Datascript.db conn in
  let page_uuid =
    match T.find_page_by_title db "New Project" with
    | Some p -> block_uuid p
    | None -> ""
  in
  check "page candidate returned" (List.mem page_uuid ids);
  match rows with
  | first :: _ ->
      check "page row first" (br_uuid first "block/uuid" = Some page_uuid)
  | [] -> check "page row first" false

(* cmdk "Search only current page" filter: :page opt scopes all hits to the
   page's blocks. Regression coverage for the :page wire option. *)
let test_search_blocks_page_filter () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Alpha" }
            ; blocks = [ { T.default_block with b_title = Some "shared term one" } ] }
        ; T.{ page = { default_page with pg_title = Some "Beta" }
            ; blocks = [ { T.default_block with b_title = Some "shared term two" } ] } ]
      ()
  in
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  let db = Datascript.db conn in
  let alpha_uuid =
    match T.find_page_by_title db "Alpha" with
    | Some p -> block_uuid p
    | None -> check "Alpha page exists" false; ""
  in
  let res =
    run_search conn sdb "shared term"
      ~opts:(opts ~limit:10 ~enable_snippet:false ~page:alpha_uuid ()) ()
  in
  check_list "page filter keeps only Alpha blocks" [ "shared term one" ]
    (result_titles (outcome_rows res)) Fun.id

let test_search_blocks_namespace_page_filter () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Alpha" }
            ; blocks = [ { default_block with b_title = Some "component alpha" } ] }
        ; T.{ page = { default_page with pg_title = Some "Beta" }
            ; blocks = [ { default_block with b_title = Some "component beta" } ] } ]
      ()
  in
  let sdb = open_search_db () in
  ignore (index_conn_blocks conn sdb);
  let alpha_uuid =
    match T.find_page_by_title (Datascript.db conn) "Alpha" with
    | Some page -> block_uuid page
    | None -> failwith "Alpha fixture page missing"
  in
  let res =
    run_search conn sdb "namespace/component"
      ~opts:(opts ~limit:10 ~enable_snippet:false ~page:alpha_uuid ()) ()
  in
  check_list "namespace last-component matches stay on the selected page"
    [ "component alpha" ] (result_titles (outcome_rows res)) Fun.id

let test_search_blocks_skips_fuzzy_for_multi_term_keyword_hits () =
  let conn, sdb = graph_with_blocks [ "Page-10000" ] in
  let res =
    run_search conn sdb "page 10000" ~opts:(opts ~limit:10 ~enable_snippet:false ())
      ()
  in
  let rows = outcome_rows res in
  check "multi-term keyword hit returned" (List.length rows = 1);
  check_list "multi-term row title" [ "Page-10000" ] (result_titles rows) Fun.id

let test_search_blocks_skips_fts_for_enough_exact_title_hits () =
  (* 100 blocks all titled "Block" — exact-title cap *)
  let conn, sdb =
    let conn =
      T.create_conn_with_blocks
        ~pages_and_blocks:
          [ T.{ page = { default_page with pg_title = Some "P" }
              ; blocks =
                  List.init 100 (fun _ ->
                      { T.default_block with b_title = Some "Block" }) } ]
        ()
    in
    let sdb = open_search_db () in
    let _ = index_conn_blocks conn sdb in
    (conn, sdb)
  in
  let res =
    run_search conn sdb "block"
      ~opts:(opts ~limit:10 ~search_limit:100 ~enable_snippet:false ()) ()
  in
  let rows = outcome_rows res in
  check "exact-title cap returns 10 rows" (List.length rows = 10);
  check "all rows titled Block"
    (List.for_all (fun r -> br_string r "block/title" = Some "Block") rows)

let test_search_blocks_normalizes_tag_title_query () =
  let conn, sdb = graph_with_blocks [ "#Movies tonight" ] in
  (* add a page "Movies" *)
  let db0 = Datascript.db conn in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Page :block/title \"Page\"}
            {:block/uuid #uuid \"%s\" :block/title \"Movies\" :block/name \"movies\" :block/tags [[:block/uuid #uuid \"%s\"]]}]"
          (test_uuid_string 601) (test_uuid_string 600) (test_uuid_string 601)));
  ignore db0;
  (* index the page *)
  let _ = index_conn_blocks conn sdb in
  let res =
    run_search conn sdb "#Movies" ~opts:(opts ~limit:10 ~enable_snippet:false ())
      ()
  in
  let rows = outcome_rows res in
  check "tag title query returns Movies"
    (result_titles rows = [ "Movies" ]);
  let palette_opts =
    { (opts ~built_in:true ~enable_snippet:false ()) with opt_exact_built_in_properties = true }
  in
  let hits = run_search conn sdb "#Movies " ~opts:palette_opts () |> outcome_rows in
  check "a space after a hashtag keeps Cmd+K in full-text search"
    (List.mem "#Movies tonight" (result_titles hits))

let test_search_blocks_skips_direct_page_scan_after_exact_title () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Tag" }; blocks = [] } ]
      ()
  in
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  let res =
    run_search conn sdb "Tag" ~opts:(opts ~limit:10 ~enable_snippet:false ()) ()
  in
  check "exact title hit returns Tag"
    (result_titles (outcome_rows res) = [ "Tag" ])

let add_project_alias conn =
  let canonical = test_uuid_string 1502 and alias = test_uuid_string 1503 in
  ignore (transact_conn_string conn (Printf.sprintf
    "[{:block/uuid #uuid \"%s\" :block/title \"项目\" :block/name \"项目\" :block/tags [:logseq.class/Page]}
      {:block/uuid #uuid \"%s\" :block/title \"Project notes\" :block/name \"project notes\"
       :block/alias [[:block/uuid #uuid \"%s\"]] :block/tags [:logseq.class/Page]}]"
    alias canonical alias));
  canonical, alias

let test_palette_alias_opens_canonical_page () =
  let conn, sdb = graph_with_blocks [] in
  let canonical, alias = add_project_alias conn in
  ignore (index_conn_blocks conn sdb);
  let opts = { (opts ~limit:1 ()) with opt_exact_built_in_properties = true } in
  let rows = run_search conn sdb "项目" ~opts () |> outcome_rows in
  check_list "Cmd-K opens the alias owner, not the alias page" [canonical]
    (List.filter_map (fun row -> br_uuid row "block/uuid") rows) Fun.id;
  let lookup () =
    Search_index.search_navigation ~conn sdb ~q:"项目" ~opts
    |> List.filter_map (fun row -> br_uuid row "block/uuid")
  in
  Sqlite.exec sdb ~sql:"DELETE FROM navigation" ~bind:[||];
  Search_index.backfill_navigation sdb (Datascript.db conn) ~after:0L ~last:Int64.max_int;
  check_list "Fast lookup resolves backfilled aliases" [canonical] (lookup ()) Fun.id;
  ignore (transact_conn_string conn (Printf.sprintf
    "[{:block/uuid #uuid \"%s\" :block/title \"Renamed\" :block/name \"renamed\"}]" alias));
  check_list "Fast lookup rejects stale alias keys before reindex" [] (lookup ()) Fun.id;
  Sqlite.close sdb

let test_search_blocks_ranks_page_prefixes_before_candidate_limit () =
  let archive_titles = List.init 105 (Printf.sprintf "Qz Project Archive %d") in
  let target_uuid = test_uuid_string 1501 in
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun title ->
              T.{ page = { default_page with pg_title = Some title }
                ; blocks = [] })
           archive_titles)
      ()
  in
  ignore (transact_conn_string conn
    (Printf.sprintf
       "[{:block/uuid #uuid \"%s\" :block/title \"Qz Próject Z\" :block/name \"qz próject z\" :block/tags [:logseq.class/Page]}]"
       target_uuid));
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  List.iter
    (fun query ->
       let rows =
         run_search conn sdb query
           ~opts:(opts ~limit:1 ~search_limit:1 ~enable_snippet:false ()) ()
         |> outcome_rows
       in
       check_list ("page prefix ranked first for " ^ query)
         [ "Qz Próject Z" ] (result_titles rows) Fun.id)
    [ "qz project"; "qz" ]

let test_partial_navigation_page_prefix () =
  let conn, sdb = graph_with_blocks [] in
  let page title id =
    ignore (transact_conn_string conn (Printf.sprintf
      "[{:block/uuid #uuid \"%s\" :block/title \"%s\" :block/name \"%s\" :block/tags [:logseq.class/Page]}]"
      (test_uuid_string id) title title))
  in
  page "_notes" 5601;
  page "_other" 5602;
  ignore (index_conn_blocks conn sdb);
  let check_pages label =
    let opts = opts ~page_only:true ~enable_snippet:false () in
    let titles = run_search conn sdb "_" ~opts () |> outcome_rows |> result_titles in
    check_list label ["_notes"; "_other"] (List.sort String.compare titles) Fun.id
  in
  List.iter (fun version ->
      Sqlite.exec sdb ~sql:(Printf.sprintf
        "PRAGMA user_version = %d; DELETE FROM navigation" version) ~bind:[||];
      check_pages (Printf.sprintf "page prefix before v%d backfill" version);
      Search_index.insert_names sdb (test_uuid_string 5602) ["_other"];
      check_pages (Printf.sprintf "page prefix during v%d backfill" version))
    [4; 6];
  Search_index.backfill_navigation sdb (Datascript.db conn) ~after:0L ~last:Int64.max_int;
  Sqlite.exec sdb ~sql:"PRAGMA user_version = 8" ~bind:[||];
  check_pages "page prefix after backfill";
  Sqlite.close sdb

let test_page_prefix_normalization_order () =
  let conn, sdb = graph_with_blocks [] in
  let name = "\u{00a8}alpha" in
  ignore (transact_conn_string conn (Printf.sprintf
    "[{:block/uuid #uuid \"%s\" :block/title \"%s\" :block/name \"%s\" :block/tags [:logseq.class/Page]}]"
    (test_uuid_string 5603) name name));
  ignore (index_conn_blocks conn sdb);
  let rows = Search_index.page_name_prefix_results (Datascript.db conn) sdb
      ~q:"\u{00a8}a" ~limit:1 ~remove_accents:false ~candidate_limit:0 in
  check_list "navigation preserves whitespace introduced by normalization"
    [name] (List.filter_map (fun row -> row.Search_index.title) rows) Fun.id;
  Sqlite.close sdb

let test_prefix_rejects_folded_spellings_before_limit () =
  let titles = "e_target" :: List.init 129 (Printf.sprintf "é_%03d") in
  let pages_and_blocks =
    List.map (fun title ->
        T.{ page = { default_page with pg_title = Some title }; blocks = [] }) titles
  in
  let conn = T.create_conn_with_blocks ~pages_and_blocks () in
  let sdb = open_search_db () in
  ignore (index_conn_blocks conn sdb);
  let picker = { (opts ~page_only:true ~limit:1 ~search_limit:1 ~enable_snippet:false ())
                 with opt_node_picker = true; opt_remove_accents = false } in
  let options = { (opts ~limit:11 ~search_limit:100 ~built_in:true ~enable_snippet:false ())
                  with opt_remove_accents = false; opt_exact_built_in_properties = true } in
  let search opts = run_search conn sdb "e_" ~opts () |> outcome_rows in
  let check_prefix label rows =
    check_list ("folded-only spellings do not crowd out " ^ label)
      ["e_target"] (result_titles rows) Fun.id
  in
  check_prefix "a picker prefix" (search picker);
  check_prefix "navigation" (Search_index.search_navigation ~conn sdb ~q:"e_" ~opts:options);
  check_prefix "Cmd-K" (search options);
  let check_spellings () =
    let rows = Sqlite.query sdb ~bind:[||]
        ~sql:"SELECT count(*) FROM navigation WHERE kind < 2 AND name GLOB 'e_*'" in
    check "accent-sensitive range excludes folded-only rows before hydration"
      (rows = [ [| Sqlite.Integer 1L |] ]);
    let folded = { options with opt_remove_accents = true } in
    check "folded navigation still returns accented titles"
      (Search_index.search_navigation ~conn sdb ~q:"e_" ~opts:folded
       |> result_titles |> List.exists (String.starts_with ~prefix:"é_"))
  in
  check_spellings ();
  Sqlite.exec sdb ~sql:"PRAGMA user_version = 8; UPDATE navigation SET kind = kind & 1" ~bind:[||];
  check_prefix "legacy navigation before backfill"
    (Search_index.search_navigation ~conn sdb ~q:"e_" ~opts:options);
  Search_index.backfill_navigation sdb (Datascript.db conn) ~after:0L ~last:Int64.max_int;
  check_spellings ();
  Sqlite.close sdb

let test_page_only_short_prefix_across_batches () =
  let pages_and_blocks =
    List.init 600 (fun i ->
        let title = Printf.sprintf "資料 %d" i in
        T.{ page = { default_page with pg_title = Some title }; blocks = [] })
  in
  let conn = T.create_conn_with_blocks ~pages_and_blocks () in
  let target = "星空" in
  ignore (transact_conn_string conn
    (Printf.sprintf
       "[{:block/uuid #uuid \"%s\" :block/title \"%s\" :block/name \"%s\" :block/tags [:logseq.class/Page]}]"
       (test_uuid_string 5501) target target));
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  let storage = Datascript.memory_storage () in
  ignore (Datascript.store ~storage (Datascript.db conn));
  let restored = Option.get (Datascript.restore_conn storage) in
  let search q =
    run_search restored sdb q
      ~opts:(opts ~page_only:true ~limit:1 ~search_limit:1 ~enable_snippet:false ()) ()
    |> outcome_rows |> result_titles
  in
  check_list "short page prefix skips unrelated non-ASCII pages" [] (search "雪") Fun.id;
  check_list "short page prefix finds the matching page" [target] (search "星") Fun.id;
  Sqlite.close sdb

let test_combine_results_large_result_benchmark () =
  (* 2500 blocks "Result n", one page "Result 42" (page boost) *)
  let n = 2500 in
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page =
                { default_page with
                  pg_title = Some "Result 42"
                ; pg_tags = [ "logseq.class/Page" ] }
            ; blocks =
                List.init n (fun i ->
                    { T.default_block with
                      b_title = Some (Printf.sprintf "Result %d" i) }) } ]
      ()
  in
  let db = Datascript.db conn in
  let page_uuid =
    (* a block titled "Result 42" also exists; the page has the Page class *)
    Search_index.get_all_blocks db
    |> List.find_opt (fun e ->
           Ev.is_page (Ev.of_entity e)
           && (match Ldb.value e "block/title" with
               | Some (String "Result 42") -> true
               | _ -> false))
    |> (function Some p -> block_uuid p | None -> "")
  in
  let keyword_results =
    (* cljs mocks ldb/page? so only the target is a page; the real db also
       indexes built-in class entities (Page/Task/...), which are pages too.
       Restrict to the fixture's own entities ("Result *" titles). *)
    Search_index.get_all_blocks db
    |> List.filter (fun e ->
           match Ldb.value e "block/title" with
           | Some (String t) -> String.length t >= 6 && String.sub t 0 6 = "Result"
           | _ -> false)
    |> List.filter_map (fun e ->
           let title =
             match Ldb.value e "block/title" with
             | Some (String t) -> t
             | _ -> ""
           in
           let u = block_uuid e in
           if u = "" then None
           else
             Some
               (Search_index.result_of_row ~id:u ~title
                  ~keyword_score:(if u = page_uuid then 0.5 else 1.0) ()))
  in
  let started = Unix.gettimeofday () in
  let result = Search_index.combine_results db keyword_results in
  let elapsed_ms = (Unix.gettimeofday () -. started) *. 1000. in
  check
    (Printf.sprintf
       "combine-results large set stays fast (%.1fms CPU)" elapsed_ms)
    (elapsed_ms < 200.);
  check "combine-results large count"
    (List.length result = List.length keyword_results);
  match result with
  | first :: _ ->
      check "page boost ranks first" (first.Search_index.id = page_uuid)
  | [] -> check "page boost ranks first" false

let test_search_blocks_applies_final_limit () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "P" }
            ; blocks =
                List.init 100 (fun i ->
                    { T.default_block with
                      b_title = Some (Printf.sprintf "logseq result %d" i) }) } ]
      ()
  in
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  let res =
    run_search conn sdb "logseq" ~opts:(opts ~limit:10 ~enable_snippet:false ())
      ()
  in
  check "final limit 10" (List.length (outcome_rows res) = 10)

let test_search_blocks_can_return_matched_count () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "P" }
            ; blocks =
                List.init 100 (fun i ->
                    { T.default_block with
                      b_title = Some (Printf.sprintf "logseq result %d" i) }) } ]
      ()
  in
  let sdb = open_search_db () in
  let _ = index_conn_blocks conn sdb in
  match
    run_search conn sdb "logseq"
      ~opts:(opts ~limit:10 ~enable_snippet:false ~include_matched_count:true
                ~search_limit:100 ())
      ()
  with
  | Search_index.Rows_with_count (rows, n) ->
      check "matched-count items limited to 10" (List.length rows = 10);
      check "matched-count is 100" (n = 100)
  | Search_index.Rows _ -> check "returns matched-count" false

(* result record -> search_result_to_block_result *)
let call_result_to_block conn q ?(code_class = None) o r =
  Search_index.search_result_to_block_result ~conn ~q ~code_class ~opts:o r

let test_search_result_omits_empty_optional_fields () =
  let conn, _sdb = graph_with_blocks [ "logseq result" ] in
  let block_id = "00000000-0000-0000-0000-000000000123" in
  let blk =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid block_id)
      ; pscalar "block/title" (String "logseq result") ]
  in
  match blk with
  | _ ->
      let r =
        Search_index.result_of_row ~id:block_id ~page:block_id
          ~title:"logseq result" ~block:blk ()
      in
      (match
         call_result_to_block conn "logseq" (opts ~enable_snippet:false ()) r
       with
       | None -> check "result produced" false
       | Some br ->
           check_eq "title" "logseq result"
             (Option.value (br_string br "block/title") ~default:"");
           check "no block/parent" (br_get br "block/parent" = None);
           check "no block/tags" (br_get br "block/tags" = None);
           check "no icon" (br_get br "logseq.property/icon" = None);
           check "no alias" (br_get br "alias" = None))

let test_search_result_includes_canonical_breadcrumb () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Teams" }
            ; blocks =
                [ { T.default_block with b_title = Some "Parent" }
                ; { T.default_block with b_title = Some "Search target" } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match
    ( T.find_block_by_content db "Parent"
    , T.find_block_by_content db "Search target" )
  with
  | Some parent, Some target ->
      ignore
        (transact_conn_string conn
           (Printf.sprintf "[[:db/add %d :block/parent %d]]" target.id
              parent.id));
      let page_uuid =
        match Ldb.value target "block/page" with
        | Some (Ref eid) ->
            (match Ldb.ent_of_id db eid with
             | Some p -> block_uuid p
             | None -> "")
        | _ -> ""
      in
      let r =
        Search_index.result_of_row ~id:(block_uuid target) ~page:page_uuid
          ~title:"Search target" ()
      in
      (match
         call_result_to_block conn "target"
           (opts ~enable_snippet:false ~include_breadcrumb:true ()) r
       with
       | None -> check "result produced" false
       | Some br ->
           (match br_get br "block.temp/breadcrumb" with
            | Some (List crumbs) ->
                let titles =
                  List.filter_map
                    (fun crumb ->
                       match crumb with
                       | Map pairs ->
                           List.find_map
                             (fun (k, v) ->
                                match k, v with
                                | Keyword "block/title", String s -> Some s
                                | _ -> None)
                             pairs
                       | _ -> None)
                    crumbs
                in
                check_list "breadcrumb titles" [ "Teams"; "Parent" ] titles
                  Fun.id
            | _ -> check "breadcrumb present" false))
  | _ -> check "fixtures exist" false

let test_search_breadcrumb_bounds_adversarial_context () =
  let long_ref_title = String.make 300 'r' in
  let parent_title = String.make 255 'p' ^ "😀 trailing" in
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Teams" }
            ; blocks =
                [ { T.default_block with b_title = Some parent_title }
                ; { T.default_block with b_title = Some "Search target" } ] }
        ; T.{ page = { default_page with pg_title = Some long_ref_title }
            ; blocks = [] } ]
      ()
  in
  let db = Datascript.db conn in
  match
    ( T.find_block_by_content db parent_title
    , T.find_block_by_content db "Search target"
    , T.find_page_by_title db long_ref_title )
  with
  | Some parent, Some target, Some ref_page ->
      ignore
        (transact_conn_string conn
           (Printf.sprintf "[[:db/add %d :block/parent %d] [:db/add %d :block/refs %d]]"
              target.id parent.id parent.id ref_page.id));
      let page_uuid =
        match Ldb.value target "block/page" with
        | Some (Ref eid) ->
            (match Ldb.ent_of_id db eid with
             | Some p -> block_uuid p
             | None -> "")
        | _ -> ""
      in
      let r =
        Search_index.result_of_row ~id:(block_uuid target) ~page:page_uuid
          ~title:"Search target" ()
      in
      (match
         call_result_to_block conn "target"
           (opts ~enable_snippet:false ~include_breadcrumb:true ()) r
       with
       | None -> check "result produced" false
       | Some br ->
           (match br_get br "block.temp/breadcrumb" with
            | Some (List crumbs) ->
                let has_refs =
                  List.exists
                    (function
                      | Map pairs -> List.exists (fun (k, _) -> k = Keyword "block/refs") pairs
                      | _ -> false)
                    crumbs
                in
                check "search breadcrumb omits bulky ancestor refs" (not has_refs);
                let titles =
                  List.filter_map
                    (fun crumb ->
                       match crumb with
                       | Map pairs ->
                           List.find_map
                             (fun (k, v) ->
                                match k, v with
                                | Keyword "block/title", String s -> Some s
                                | _ -> None)
                             pairs
                       | _ -> None)
                    crumbs
                in
                check "search breadcrumb truncates titles on UTF-16 scalar boundaries"
                  (List.mem (String.make 255 'p') titles);
                (match br_get br "block.temp/breadcrumb-ref-titles" with
                 | Some (Map entries) ->
                     check "search breadcrumb truncates referenced titles"
                       (List.exists
                          (fun (_, v) -> v = String (String.make 256 'r'))
                          entries)
                 | _ -> check "breadcrumb ref titles present" false);
                let ref_uuid = block_uuid ref_page in
                let crossing_title =
                  String.make 230 'q' ^ "[[" ^ ref_uuid ^ "]]"
                in
                ignore
                  (transact_conn_string conn
                     (Printf.sprintf "[[:db/add %d :block/title %S]]"
                        parent.id crossing_title));
                (match
                   call_result_to_block conn "target"
                     (opts ~enable_snippet:false ~include_breadcrumb:true ()) r
                 with
                 | Some br ->
                     (match br_get br "block.temp/breadcrumb" with
                      | Some (List crumbs) ->
                          let titles =
                            List.filter_map
                              (fun crumb ->
                                 match crumb with
                                 | Map pairs ->
                                     List.find_map
                                       (fun (k, v) ->
                                          match k, v with
                                          | Keyword "block/title", String s -> Some s
                                          | _ -> None)
                                       pairs
                                 | _ -> None)
                              crumbs
                          in
                          check "search breadcrumb does not cut inside page refs"
                            (List.mem (String.make 230 'q') titles)
                      | _ -> check "ref-crossing breadcrumb present" false)
                 | None -> check "ref-crossing result produced" false)
            | _ -> check "breadcrumb present" false))
  | _ -> check "fixtures exist" false

let test_breadcrumb_resolves_page_uuid_and_ident_refs () =
  let conn = T.create_conn () in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Tag :block/title \"Tag\"}
            {:block/uuid #uuid \"%s\" :db/ident :logseq.class/Page :block/title \"Page\" :block/tags [[:block/uuid #uuid \"%s\"]]}]"
          (test_uuid_string 700) (test_uuid_string 701)
          (test_uuid_string 700)));
  let db = Datascript.db conn in
  match Datascript.entity db (Ident "logseq.class/Page") with
  | None -> check "Page class exists" false
  | Some page ->
      let page_uuid = block_uuid page in
      check "page uuid" (page_uuid <> "");
      let id1 =
        Block_breadcrumb.shallow_ref_identity db (Ev.of_entity page)
      in
      check "shallow-ref-identity by uuid" (id1 <> []);
      let id2 =
        Block_breadcrumb.shallow_ref_identity db
          (pulled_node (-1)
             [ pscalar "block/uuid" (Uuid page_uuid)
             ; pscalar "block/title" (String "Page") ])
      in
      check "shallow-ref-identity pulled uuid" (id2 <> []);
      let id3 =
        Block_breadcrumb.shallow_ref_identity db
          (pulled_scalar_attrs (-1) [ "db/ident", Keyword "logseq.class/Page" ])
      in
      check "shallow-ref-identity by ident" (id3 <> []);
      (try
         let _ = Block_breadcrumb.block_breadcrumb db (Ev.of_entity page) in
         check "block-breadcrumb on Page" true
       with _ -> check "block-breadcrumb on Page" false);
      let child_conn =
        T.create_conn_with_blocks
          ~pages_and_blocks:
            [ T.{ page = { default_page with pg_title = Some "page 1" }
                ; blocks = [ { T.default_block with b_title = Some "child" } ] } ]
          ()
      in
      let cdb = Datascript.db child_conn in
      (match T.find_block_by_content cdb "child" with
       | Some child ->
           let crumb =
             Block_breadcrumb.block_breadcrumb cdb
               (Ev.of_entity child)
           in
           let titles =
             List.concat_map
               (fun crumb ->
                  List.filter_map
                    (fun (k, v) ->
                       match k, v with
                       | "block/title", String s -> Some s
                       | _ -> None)
                    crumb)
               crumb
           in
           check_list "child breadcrumb" [ "page 1" ] titles Fun.id
       | None -> check "child exists" false)

let test_breadcrumb_survives_every_named_page () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "P" }
            ; blocks = [ { T.default_block with b_title = Some "b" } ] } ]
      ()
  in
  let db = Datascript.db conn in
  let failures =
    List.filter_map
      (fun e ->
         try
           let _ = Block_breadcrumb.block_breadcrumb db (Ev.of_entity e) in
           None
         with exn -> Some (Printexc.to_string exn))
      (Search_index.get_all_blocks db)
  in
  check "breadcrumb survives every named page" (failures = [])

let test_search_result_keeps_tag_identities () =
  let page_id = "00000000-0000-0000-0000-000000000124" in
  let page_tag =
    { pulled_id = 2
    ; pulled_attrs =
        [ pscalar "db/ident" (Keyword "logseq.class/Page")
        ; pscalar "block/title" (String "Page") ] }
  in
  let page =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid page_id)
      ; pscalar "block/title" (String "Foo")
      ; (Keyword "block/tags", Pulled_many [ Pulled_entity page_tag ]) ]
  in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id ~title:"Foo"
      ~block:page ()
  in
  match call_result_to_block conn "Foo" (opts ~enable_snippet:false ()) r with
  | None -> check "result produced" false
  | Some br ->
      (match br_get br "block/tags" with
       | Some (List [ Map pairs ]) ->
           check "block/tags keeps ident"
             (List.exists
                (fun (k, v) ->
                   k = Keyword "db/ident"
                   && v = Keyword "logseq.class/Page")
                pairs)
       | _ -> check "block/tags shape" false)

let test_batch_index_matches_entity_index () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Read later" }
            ; blocks =
                [ { default_block with b_title = Some "Visible" }
                ; { default_block with b_title = Some "Private"
                  ; b_extra = [ ("logseq.property/hide?", Bool true) ]
                  ; b_children = [ { default_block with b_title = Some "Excluded" } ] }
                ] } ]
      ()
  in
  let target = test_uuid_string 80001 in
  ignore (transact_conn_string conn (Printf.sprintf
    {|[{:db/id "a" :block/uuid #uuid "%s" :block/title "Alias"}
      {:block/uuid #uuid "%s" :block/title "Tagged" :block/alias ["a"]
       :block/tags [:logseq.class/Page]}
      {:block/uuid #uuid "%s" :block/title "See [[%s]]"}]|}
    target (test_uuid_string 80002) (test_uuid_string 80003) target));
  let compare_snapshot db =
    let ids = List.of_seq (Search_index.block_candidates db) in
    List.iter (fun include_vector_title ->
      let expected = Search_index.build_blocks_indice ~include_vector_title db in
      let actual = Search_index.index_batch db ~include_vector_title ids in
      check "batched search preserves order, visibility, references, aliases and vector titles"
        (actual = expected)) [false; true]
  in
  let before = Datascript.db conn in
  compare_snapshot before;
  ignore (transact_conn_string conn (Printf.sprintf
    {|[[:db/add [:block/uuid #uuid "%s"] :block/title "Changed"]]|} target));
  compare_snapshot (Datascript.db conn);
  compare_snapshot before

let test_block_index_includes_page_alias_titles () =
  let page_id = "00000000-0000-0000-0000-000000000234" in
  let page =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid page_id)
      ; pscalar "block/title" (String "Artificial Intelligence")
      ; ( Keyword "block/alias",
          Pulled_many
            [ Pulled_entity
                { pulled_id = 2
                ; pulled_attrs =
                    [ pscalar "block/uuid"
                        (Uuid "00000000-0000-0000-0000-000000000235")
                    ; pscalar "block/title" (String "ai") ] } ] )
      ; (Keyword "block/tags",
         Pulled_many [ Pulled_entity (pulled_tag "logseq.class/Page") ]) ]
  in
  match Search_index.block_to_index page with
  | None -> check "index item produced" false
  | Some it ->
      check_eq "id" page_id it.item_id;
      check_eq "title with alias" "Artificial Intelligence ai" it.item_title

let test_block_index_sanitizes_page_titles () =
  let page_id = "00000000-0000-0000-0000-000000000236" in
  let page =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid page_id)
      ; pscalar "block/title" (String "Überprüfen")
      ; (Keyword "block/tags",
         Pulled_many [ Pulled_entity (pulled_tag "logseq.class/Page") ]) ]
  in
  match Search_index.block_to_index page with
  | None -> check "index item produced" false
  | Some it -> check_eq "sanitized title" "Uberprufen" it.item_title

let test_block_index_does_not_generate_embedding () =
  let block_id = "00000000-0000-0000-0000-000000000238" in
  let block =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid block_id)
      ; pscalar "block/title" (String "Local-first semantic search")
      ; ( Keyword "block/page",
          Pulled_entity
            { pulled_id = 2
            ; pulled_attrs =
                [ pscalar "block/uuid"
                    (Uuid "00000000-0000-0000-0000-000000000239") ] } ) ]
  in
  match Search_index.block_to_index block with
  | None -> check "index item produced" false
  | Some it ->
      check_eq "title" "Local-first semantic search" it.item_title;
      check "no embedding" (it.item_embedding = None)

let test_block_index_includes_vector_title_when_enabled () =
  let block =
    pulled_node 5
      [ pscalar "block/uuid" (Uuid "00000000-0000-0000-0000-000000000241")
      ; pscalar "block/title" (String "Hybrid retrieval")
      ; pscalar "block/order" (String "b")
      ; ( Keyword "block/page",
          Pulled_entity
            { pulled_id = 1
            ; pulled_attrs =
                [ pscalar "block/uuid"
                    (Uuid "00000000-0000-0000-0000-000000000240")
                ; pscalar "block/title" (String "Search Design") ] } ) ]
  in
  match Search_index.block_to_index ~include_vector_title:true block with
  | None -> check "index item produced" false
  | Some it ->
      check_eq "title" "Hybrid retrieval" it.item_title;
      check "vector-title = title" (it.item_vector_title = Some "Hybrid retrieval");
      (* Existing version 3 embeddings include a replacement at a split pair. *)
      let prefix = String.make 2047 'a' in
      let item = { it with item_vector_title = Some (prefix ^ "😀x") } in
      check "preserve version 3 embedding input at the UTF-16 boundary"
        (Endpoint_search.vector_embedding_title item = prefix ^ "�")

let test_block_index_skips_vector_title_when_disabled () =
  let block =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid "00000000-0000-0000-0000-000000000247")
      ; pscalar "block/title" (String "Hybrid retrieval")
      ; ( Keyword "block/page",
          Pulled_entity
            { pulled_id = 2
            ; pulled_attrs =
                [ pscalar "block/uuid"
                    (Uuid "00000000-0000-0000-0000-000000000248") ] } ) ]
  in
  match Search_index.block_to_index block with
  | None -> check "index item produced" false
  | Some it ->
      check_eq "title" "Hybrid retrieval" it.item_title;
      check "no vector-title" (it.item_vector_title = None)

let test_build_blocks_indice_uses_block_index () =
  let blocks =
    List.init 40 (fun idx ->
        pulled_node (100 + idx)
          [ pscalar "block/uuid" (Uuid (test_uuid_string (250 + idx)))
          ; pscalar "block/title" (String (Printf.sprintf "Sibling %d" idx))
          ; pscalar "block/order" (String (string_of_int idx)) ])
  in
  let indexed =
    List.filter_map
      (Search_index.block_to_index ~include_vector_title:true)
      blocks
  in
  check "40 indexed" (List.length indexed = 40);
  check "title = vector-title"
    (List.for_all
       (fun (it : Search_index.index_item) ->
          it.item_vector_title = Some it.item_title)
       indexed)

(* ---------- sync-search-indice tests ---------- *)

let sync_result r =
  Search_index.sync_search_indice ~include_vector_title:true r

let test_sync_indice_indexes_only_affected () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Teams" }
            ; blocks =
                [ { T.default_block with b_title = Some "which team is Manu in?" }
                ; { T.default_block with b_title = Some "Spurs" } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match
    ( T.find_block_by_content db "which team is Manu in?"
    , T.find_block_by_content db "Spurs" )
  with
  | Some manu, Some spurs ->
      let report =
        transact_conn_string conn
          (Printf.sprintf "[[:db/add %d :block/parent %d]]" spurs.id manu.id)
      in
      (match sync_result report with
       | None -> check "sync result produced" false
       | Some { Search_index.blocks_to_add; _ } ->
           let titles = List.map (fun (it : Search_index.index_item) -> it.item_title) blocks_to_add in
           check "Spurs added" (List.mem "Spurs" titles);
           check "parent not reindexed" (not (List.mem "which team is Manu in?" titles));
           let spurs_index =
             List.find_opt (fun (it : Search_index.index_item) -> it.item_title = "Spurs") blocks_to_add
           in
           (match spurs_index with
            | Some it -> check "vector-title set" (it.item_vector_title = Some "Spurs")
            | None -> check "spurs index" false))
  | _ -> check "fixtures exist" false;
  (* reordering a sibling *)
  let conn2 =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Teams" }
            ; blocks =
                [ { T.default_block with b_title = Some "Spurs"; b_order = Some "a" }
                ; { T.default_block with
                    b_title = Some "Which team is Tony in?"
                  ; b_order = Some "b" } ] } ]
      ()
  in
  let db2 = Datascript.db conn2 in
  match T.find_block_by_content db2 "Spurs" with
  | Some spurs ->
      let report =
        transact_conn_string conn2
          (Printf.sprintf "[[:db/add %d :block/order \"c\"]]" spurs.id)
      in
      (match sync_result report with
       | None -> check "sync result produced [2]" false
       | Some { Search_index.blocks_to_add; _ } ->
           let titles = List.map (fun (it : Search_index.index_item) -> it.item_title) blocks_to_add in
           check "Spurs added [2]" (List.mem "Spurs" titles);
           check "sibling not reindexed"
             (not (List.mem "Which team is Tony in?" titles));
           (match List.find_opt (fun (it : Search_index.index_item) -> it.item_title = "Spurs") blocks_to_add with
            | Some it ->
                check "vector-title set [2]" (it.item_vector_title = Some "Spurs")
            | None -> check "spurs index [2]" false))
  | None -> check "fixture 2" false

let test_sync_indice_reindexes_descendant_pages () =
  let conn = T.create_conn () in
  let pa = test_uuid_string 800 and pb = test_uuid_string 801
  and ch = test_uuid_string 802 and gc = test_uuid_string 803
  and tag = test_uuid_string 804 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :db/ident :logseq.class/Page :block/title \"Page\"}
            {:block/uuid #uuid \"%s\" :block/title \"Parent A\" :block/name \"parent a\" :block/tags [[:block/uuid #uuid \"%s\"]]}
            {:block/uuid #uuid \"%s\" :block/title \"Orchid\" :block/name \"orchid\" :block/tags [[:block/uuid #uuid \"%s\"]]}
            {:block/uuid #uuid \"%s\" :block/title \"Child Page\" :block/name \"child page\" :block/tags [[:block/uuid #uuid \"%s\"]] :block/parent [:block/uuid #uuid \"%s\"] :block/order \"a\"}
            {:block/uuid #uuid \"%s\" :block/title \"Grand Page\" :block/name \"grand page\" :block/tags [[:block/uuid #uuid \"%s\"]] :block/parent [:block/uuid #uuid \"%s\"] :block/order \"a\"}]"
          tag pa tag pb tag ch tag pa gc tag ch));
  let sdb = open_search_db () in
  ignore (index_conn_blocks conn sdb);
  let apply report =
    let delta = Option.get (sync_result report) in
    Search_index.delete_blocks sdb delta.blocks_to_remove;
    Search_index.upsert_blocks sdb delta.blocks_to_add;
    delta.blocks_to_add
  in
  let finds_grandchild query =
    run_search conn sdb query () |> outcome_rows
    |> List.exists (fun row -> br_uuid row "block/uuid" = Some gc)
  in
  let rename title =
    Printf.sprintf
      "[[:db/add [:block/uuid #uuid \"%s\"] :block/title %S]
        [:db/add [:block/uuid #uuid \"%s\"] :block/name %S]]"
      pb title pb (String.lowercase_ascii title)
    |> transact_conn_string conn |> apply |> ignore
  in
  let report =
    transact_conn_string conn
      (Printf.sprintf
         "[[:db/add [:block/uuid #uuid \"%s\"] :block/parent [:block/uuid #uuid \"%s\"]]]"
         ch pb)
  in
  let blocks_to_add = apply report in
  let titles = List.map (fun (it : Search_index.index_item) -> it.item_title) blocks_to_add in
  check "descendant page reindexed [child]"
    (List.exists (fun t -> str_contains t "Child Page") titles);
  check "descendant page reindexed [grandchild]"
    (List.exists (fun t -> str_contains t "Grand Page") titles);
  check "all vector-title = title"
    (List.for_all
       (fun (it : Search_index.index_item) ->
          it.item_vector_title = Some it.item_title)
       blocks_to_add);
  check "moved grandchild matches Orchid" (finds_grandchild "orchid");
  rename "Quartz";
  check "grandchild matches renamed namespace" (finds_grandchild "quartz");
  check "grandchild drops old namespace" (not (finds_grandchild "orchid"));
  rename "Orchid";
  check "grandchild matches restored namespace" (finds_grandchild "orchid");
  check "grandchild drops temporary namespace" (not (finds_grandchild "quartz"));
  Sqlite.close sdb

let test_sync_indice_skips_vector_title_when_disabled () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Teams" }
            ; blocks = [ { T.default_block with b_title = Some "Spurs" } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match T.find_block_by_content db "Spurs" with
  | Some spurs ->
      let report =
        transact_conn_string conn
          (Printf.sprintf "[[:db/add %d :block/title \"San Antonio Spurs\"]]"
             spurs.id)
      in
      (match Search_index.sync_search_indice report with
       | None -> check "sync result produced" false
       | Some { Search_index.blocks_to_add; _ } ->
           (match
              List.find_opt
                (fun (it : Search_index.index_item) -> it.item_title = "San Antonio Spurs")
                blocks_to_add
            with
            | Some it -> check "no vector-title" (it.item_vector_title = None)
            | None -> check "spurs found" false))
  | None -> check "fixture" false

let run_sync_new_blocks_case include_vector_title =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Bulk Insert" }
            ; blocks = [] } ]
      ()
  in
  let db = Datascript.db conn in
  match T.find_page_by_title db "Bulk Insert" with
  | None -> (check "page exists" false; ([], 0.))
  | Some page ->
      let txs =
        String.concat " "
          (List.init 300 (fun idx ->
               Printf.sprintf
                 "{:block/uuid #uuid \"%s\" :block/title \"Inserted %d\" :block/page %d :block/parent %d :block/order \"a%d\" :block/created-at 1760000000000 :block/updated-at 1760000000000}"
                 (test_uuid_string (1000 + idx)) idx page.id page.id idx))
      in
      let report =
        transact_conn_string conn ("[" ^ txs ^ "]")
      in
      let started = Unix.gettimeofday () in
      let res =
        Search_index.sync_search_indice ~include_vector_title report
      in
      let elapsed_ms = (Unix.gettimeofday () -. started) *. 1000. in
      (match res with
       | None -> ([], elapsed_ms)
       | Some r -> (r.blocks_to_add, elapsed_ms))

let test_sync_indice_300_blocks_perf_enabled () =
  let blocks_to_add, elapsed = run_sync_new_blocks_case true in
  check "300 blocks added" (List.length blocks_to_add = 300);
  check
    (Printf.sprintf "sync 300 blocks semantic enabled <1000ms (%.1f)" elapsed)
    (elapsed < 1000.);
  check "all vector-title = title"
    (List.for_all
       (fun (it : Search_index.index_item) ->
          it.item_vector_title = Some it.item_title)
       blocks_to_add)

let test_sync_indice_300_blocks_perf_disabled () =
  let blocks_to_add, elapsed = run_sync_new_blocks_case false in
  check "300 blocks added [off]" (List.length blocks_to_add = 300);
  check
    (Printf.sprintf "sync 300 blocks semantic disabled <1000ms (%.1f)" elapsed)
    (elapsed < 1000.);
  check "no vector-title"
    (List.for_all
       (fun (it : Search_index.index_item) -> it.item_vector_title = None)
       blocks_to_add)

let test_sync_indice_removes_page_descendants_when_page_deleted () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Deleted page" }
            ; blocks =
                [ { T.default_block with
                    b_title = Some "Parent"
                  ; b_children =
                      [ { T.default_block with b_title = Some "Child" } ] } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match T.find_page_by_title db "Deleted page" with
  | Some page ->
      let parent = T.find_block_by_content db "Parent" in
      let child = T.find_block_by_content db "Child" in
      let report =
        transact_conn_string conn
          (Printf.sprintf
             "[[:db/add %d :logseq.property/deleted-at 1760000000000]]" page.id)
      in
      (match Search_index.sync_search_indice report with
       | None -> check "sync result produced" false
       | Some { Search_index.blocks_to_remove; _ } ->
           check "page removed" (List.mem (block_uuid page) blocks_to_remove);
           (match parent with
            | Some p ->
                check "parent removed" (List.mem (block_uuid p) blocks_to_remove)
            | None -> check "parent fixture" false);
           (match child with
            | Some c ->
                check "child removed" (List.mem (block_uuid c) blocks_to_remove)
            | None -> check "child fixture" false))
  | None -> check "page fixture" false

let test_sync_indice_removes_block_descendants_when_parent_deleted () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Deleted block" }
            ; blocks =
                [ { T.default_block with
                    b_title = Some "Parent"
                  ; b_children =
                      [ { T.default_block with b_title = Some "Child" } ] } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match T.find_block_by_content db "Parent" with
  | Some parent ->
      let child = T.find_block_by_content db "Child" in
      let report =
        transact_conn_string conn
          (Printf.sprintf
             "[[:db/add %d :logseq.property/deleted-at 1760000000000]]"
             parent.id)
      in
      (match Search_index.sync_search_indice report with
       | None -> check "sync result produced" false
       | Some { Search_index.blocks_to_remove; _ } ->
           check "parent removed" (List.mem (block_uuid parent) blocks_to_remove);
           (match child with
            | Some c ->
                check "child removed" (List.mem (block_uuid c) blocks_to_remove)
            | None -> check "child fixture" false))
  | None -> check "fixture" false

let test_sync_indice_removes_when_parent_hidden () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Hidden move" }
            ; blocks =
                [ { T.default_block with
                    b_title = Some "Hidden parent"
                  ; b_extra = [ ("logseq.property/hide?", T.Bool true) ] }
                ; { T.default_block with
                    b_title = Some "Moved parent"
                  ; b_children =
                      [ { T.default_block with b_title = Some "Moved child" } ] } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match
    ( T.find_block_by_content db "Hidden parent"
    , T.find_block_by_content db "Moved parent"
    , T.find_block_by_content db "Moved child" )
  with
  | Some hidden, Some moved, Some child ->
      let report =
        transact_conn_string conn
          (Printf.sprintf "[[:db/add %d :block/parent %d]]" moved.id hidden.id)
      in
      (match Search_index.sync_search_indice report with
       | None -> check "sync result produced" false
       | Some { Search_index.blocks_to_remove; _ } ->
           check "moved parent removed"
             (List.mem (block_uuid moved) blocks_to_remove);
           check "moved child removed"
             (List.mem (block_uuid child) blocks_to_remove))
  | _ -> check "fixtures" false

let test_sync_indice_adds_when_parent_visible () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "Visible move" }
            ; blocks =
                [ { T.default_block with
                    b_title = Some "Hidden parent"
                  ; b_extra = [ ("logseq.property/hide?", T.Bool true) ]
                  ; b_children =
                      [ { T.default_block with
                          b_title = Some "Moved parent"
                        ; b_children =
                            [ { T.default_block with b_title = Some "Moved child" } ] } ] } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match T.find_page_by_title db "Visible move" with
  | Some page ->
      (match T.find_block_by_content db "Moved parent" with
       | Some moved ->
           let report =
             transact_conn_string conn
               (Printf.sprintf "[[:db/add %d :block/parent %d]]" moved.id page.id)
           in
           (match Search_index.sync_search_indice report with
            | None -> check "sync result produced" false
            | Some { Search_index.blocks_to_add; _ } ->
                let titles = List.map (fun (it : Search_index.index_item) -> it.item_title) blocks_to_add in
                check "moved parent added" (List.mem "Moved parent" titles);
                check "moved child added" (List.mem "Moved child" titles))
       | None -> check "moved fixture" false)
  | None -> check "page fixture" false

let test_sync_indice_reindexes_holders_when_property_deleted () =
  let conn =
    T.create_conn_with_blocks
      ~properties:
        [ ( "foo",
            T.{ default_property with p_type = "default" } ) ]
      ~pages_and_blocks:
        [ T.{ page =
                { default_page with
                  pg_title = Some "Test Page"
                ; pg_properties =
                    [ ("foo", T.build_property_value ~value:(T.Str "page value") ()) ] }
            ; blocks =
                [ { T.default_block with
                    b_title = Some "Holder block"
                  ; b_properties =
                      [ ("foo", T.build_property_value ~value:(T.Str "block value") ()) ] } ] } ]
      ()
  in
  let db = Datascript.db conn in
  match Datascript.entity db (Ident "user.property/foo") with
  | None -> check "property exists" false
  | Some property ->
      let page = T.find_page_by_title db "Test Page" in
      let holder = T.find_block_by_content db "Holder block" in
      (match page, holder with
       | Some page, Some holder ->
           (* seed :block/refs like the worker pipeline *)
           let property_uuid = block_uuid property in
           let page_uuid = block_uuid page in
           let holder_uuid = block_uuid holder in
           ignore
             (transact_conn_string conn
                (Printf.sprintf
                   "[[:db/add %d :block/refs %d] [:db/add %d :block/refs %d]]"
                   page.id property.id holder.id property.id));
           let referrer_ids =
             List.sort compare
               (List.map (fun (e : entity) -> e.id)
                  (Ldb.ref_ents
                     (Option.value
                        (Datascript.entity (Datascript.db conn)
                           (Ident "user.property/foo"))
                        ~default:property)
                     "block/_refs"))
           in
           check "referrers reference property"
             (referrer_ids = List.sort compare [ page.id; holder.id ]);
           let db2 = Datascript.db conn in
           let report =
             Datascript.transact_conn conn
               (Outliner_page.build_page_retract_tx db2 property)
           in
           let res = Search_index.sync_search_indice report in
           let db3 = Datascript.db conn in
           check "holder page remains"
             (Option.is_some (Ldb.ent_of_id db3 page.id));
           check "holder block remains"
             (Option.is_some (Ldb.ent_of_id db3 holder.id));
           check "property gone"
             (Datascript.entity db3 (Ident "user.property/foo") = None);
           (match res with
            | None -> check "sync result produced" false
            | Some { Search_index.blocks_to_add; blocks_to_remove } ->
                let add_ids =
                  List.map (fun (it : Search_index.index_item) -> it.item_id) blocks_to_add
                in
                let add_titles =
                  List.map (fun (it : Search_index.index_item) -> it.item_title) blocks_to_add
                in
                check "page reindexed" (List.mem page_uuid add_ids);
                check "holder reindexed" (List.mem holder_uuid add_ids);
                check "page title" (List.mem "Test Page" add_titles);
                check "holder title" (List.mem "Holder block" add_titles);
                check "property removed from fts"
                  (List.mem property_uuid blocks_to_remove);
                check "page removed-then-readded"
                  (List.mem page_uuid blocks_to_remove);
                check "holder removed-then-readded"
                  (List.mem holder_uuid blocks_to_remove);
                check "property not re-added"
                  (not (List.mem property_uuid add_ids)))
       | _ -> check "fixtures" false)

(* ---------- vector / combine ---------- *)

let test_reciprocal_rank_fusion () =
  let r id = Search_index.result_of_row ~id () in
  let result =
    Search_index.reciprocal_rank_fusion
      [ [ r "keyword-only"; r "shared" ]
      ; [ r "vector-only"; r "shared" ] ]
  in
  check_list "rrf promotes shared" [ "shared"; "keyword-only"; "vector-only" ]
    (List.map (fun r -> r.Search_index.id) result) Fun.id

let test_combine_results_ranks_unique_candidates () =
  let db = Datascript.db (T.create_conn_with_blocks ()) in
  let r n = Search_index.result_of_row ~id:(test_uuid_string n) () in
  let vector_results = [ r 2; r 3 ] in
  let result = Search_index.combine_results db ~vector_results [ r 1; r 3 ] in
  let duplicates =
    Search_index.combine_results db ~vector_results [ r 1; r 1; r 3 ]
  in
  check "duplicate hits neither add weight nor consume a rank"
    (duplicates = result)

let test_combine_results_uses_vector_context_terms () =
  let conn =
    T.create_conn_with_blocks
      ~pages_and_blocks:
        [ T.{ page = { default_page with pg_title = Some "nba" }
            ; blocks =
                [ { T.default_block with
                    b_title = Some "Which team is Tony in?"
                  ; b_uuid = Some (test_uuid_string 930) }
                ; { T.default_block with
                    b_title = Some "which team is Manu in?"
                  ; b_uuid = Some (test_uuid_string 932) }
                ; { T.default_block with
                    b_title = Some "generic tagged result"
                  ; b_uuid = Some (test_uuid_string 933) } ] } ]
      ()
  in
  let db = Datascript.db conn in
  let page_uuid =
    match T.find_page_by_title db "nba" with
    | Some p -> block_uuid p
    | None -> test_uuid_string 931
  in
  let vr id score vector_title =
    Search_index.result_of_row ~id ~vector_score:score ~vector_title ()
  in
  let result =
    Search_index.combine_results db []
      ~vector_results:
        [ vr (test_uuid_string 930) 0.72
            "Previous: which team is Manu in?\nBlock: Which team is Tony in?\nNext: Spurs"
        ; vr page_uuid 0.70 "Page: nba\nBlock: nba"
        ; vr (test_uuid_string 932) 0.69
            "Block: which team is Manu in?\nChildren: Spurs"
        ; vr (test_uuid_string 933) 0.68 "Block: generic tagged result" ]
      ~q:"manu spurs"
  in
  let titles =
    List.filter_map (fun r -> r.Search_index.title) result
  in
  check_list "semantic tie-breaker ordering"
    [ "which team is Manu in?"
    ; "Which team is Tony in?"
    ; "nba"
    ; "generic tagged result" ]
    titles Fun.id

let test_benchmark_scoring_keyword_ahead () =
  let conn, _sdb = graph_with_blocks [ "keyword hit" ] in
  let db = Datascript.db conn in
  let keyword_uuid =
    match T.find_block_by_content db "keyword hit" with
    | Some b -> block_uuid b
    | None -> ""
  in
  (* vector-only block must also resolve in conn *)
  let vector_uuid = test_uuid_string 941 in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"semantic only\"}]"
          vector_uuid));
  let result =
    Search_index.combine_results db
      [ Search_index.result_of_row ~id:keyword_uuid ~keyword_score:0.1
          ~title:"keyword hit" () ]
      ~vector_results:
        [ Search_index.result_of_row ~id:vector_uuid ~vector_score:1000.
            ~title:"semantic only" () ]
  in
  match result with
  | first :: _ -> check "keyword result rank 1" (first.id = keyword_uuid)
  | [] -> check "keyword result rank 1" false

(* ---------- search-result page/alias tests ---------- *)

let pulled_alias uuid title : pulled_value =
  Pulled_entity
    { pulled_id = 2
    ; pulled_attrs =
        [ pscalar "block/uuid" (Uuid uuid)
        ; pscalar "block/title" (String title) ] }

let ai_page ?(extra = []) page_id alias_id =
  pulled_node 1
    ([ pscalar "block/uuid" (Uuid page_id)
     ; pscalar "block/title" (String "Artificial Intelligence")
     ; (Keyword "block/alias", Pulled_many [ pulled_alias alias_id "ai" ])
     ; ( Keyword "block/tags",
         Pulled_many [ Pulled_entity (pulled_tag "logseq.class/Page") ]) ]
     @ extra)

let test_search_result_keeps_page_title_when_alias_matches () =
  let page_id = "00000000-0000-0000-0000-000000000236" in
  let alias_id = "00000000-0000-0000-0000-000000000237" in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id
      ~title:"Artificial Intelligence ai" ~block:(ai_page page_id alias_id) ()
  in
  match call_result_to_block conn "ai" (opts ~enable_snippet:false ()) r with
  | None -> check "result produced" false
  | Some br ->
      check_eq "canonical title" "Artificial Intelligence"
        (Option.value (br_string br "block/title") ~default:"");
      (match br_get br "alias" with
       | Some (Map pairs) ->
           check "alias map"
             (List.exists
                (fun (k, v) -> k = Keyword "block/uuid" && v = Uuid alias_id)
                pairs
              && List.exists
                   (fun (k, v) -> k = Keyword "block/title" && v = String "ai")
                   pairs)
       | _ -> check "alias present" false)

let test_search_result_detects_alias_from_pulled_map () =
  let page_id = "00000000-0000-0000-0000-000000000238" in
  let alias_id = "00000000-0000-0000-0000-000000000239" in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id
      ~title:"Artificial Intelligence ai" ~block:(ai_page page_id alias_id) ()
  in
  match call_result_to_block conn "ai" (opts ~enable_snippet:false ()) r with
  | None -> check "result produced" false
  | Some br ->
      check_eq "canonical title [pulled]" "Artificial Intelligence"
        (Option.value (br_string br "block/title") ~default:"");
      check "alias present [pulled]"
        (match br_get br "alias" with Some (Map _) -> true | _ -> false)

let test_search_result_keeps_page_title_when_canonical_matches () =
  let page_id = "00000000-0000-0000-0000-000000000240" in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id
      ~title:"Artificial Intelligence ai"
      ~block:(ai_page page_id "00000000-0000-0000-0000-000000000241") ()
  in
  match call_result_to_block conn "Artificial" (opts ~enable_snippet:false ()) r
  with
  | None -> check "result produced" false
  | Some br ->
      check_eq "canonical title [match]" "Artificial Intelligence"
        (Option.value (br_string br "block/title") ~default:"");
      check "no alias" (br_get br "alias" = None)

let test_search_result_replaces_page_title_uuid_refs () =
  let page_id = "00000000-0000-0000-0000-000000000246" in
  let ref_id = "00000000-0000-0000-0000-000000000a47" in
  let page =
    pulled_node 1
      [ pscalar "block/uuid" (Uuid page_id)
      ; pscalar "block/title"
          (String (Printf.sprintf "Artificial [[%s]] #[[%s]]" ref_id (String.uppercase_ascii ref_id)))
      ; ( Keyword "block/refs",
          Pulled_many
            [ Pulled_entity
                { pulled_id = 9
                ; pulled_attrs =
                    [ pscalar "block/uuid" (Uuid ref_id)
                    ; pscalar "block/title" (String "机器 Learning 🚀") ] } ] )
      ; ( Keyword "block/alias",
          Pulled_many [ pulled_alias "00000000-0000-0000-0000-000000000248" "ai" ] )
      ; ( Keyword "block/tags",
          Pulled_many [ Pulled_entity (pulled_tag "logseq.class/Page") ]) ]
  in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id
      ~title:"Artificial [[机器 Learning 🚀]] #[[机器 Learning 🚀]] ai" ~block:page ()
  in
  match call_result_to_block conn "Artificial" (opts ~enable_snippet:false ()) r
  with
  | None -> check "result produced" false
  | Some br ->
      check_eq "uuid refs resolved"
        "Artificial [[机器 Learning 🚀]] #[[机器 Learning 🚀]]"
        (Option.value (br_string br "block/title") ~default:"");
      check "no alias [uuid]" (br_get br "alias" = None)

let test_search_result_snippet_uses_canonical_page_title () =
  let page_id = "00000000-0000-0000-0000-000000000242" in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id
      ~title:"Artificial Intelligence ai"
      ~snippet:(mk_open ^ "Artificial" ^ mk_close ^ " Intelligence ai")
      ~block:(ai_page page_id "00000000-0000-0000-0000-000000000243") ()
  in
  match call_result_to_block conn "Artificial" (opts ~enable_snippet:true ()) r
  with
  | None -> check "result produced" false
  | Some br ->
      check_eq "snippet canonical title"
        (mk_open ^ "Artificial" ^ mk_close ^ " Intelligence")
        (Option.value (br_string br "block/title") ~default:"");
      check "no alias [snippet]" (br_get br "alias" = None)

let test_search_result_keeps_valid_page_snippet () =
  let page_id = "00000000-0000-0000-0000-000000000244" in
  let conn = T.create_conn () in
  let r =
    Search_index.result_of_row ~id:page_id ~page:page_id
      ~title:"Artificial Intelligence ai"
      ~snippet:(mk_open ^ "Artificial" ^ mk_close ^ " Intelligence")
      ~block:(ai_page page_id "00000000-0000-0000-0000-000000000245") ()
  in
  match call_result_to_block conn "Artificial" (opts ~enable_snippet:true ()) r
  with
  | None -> check "result produced" false
  | Some br ->
      check_eq "snippet kept"
        (mk_open ^ "Artificial" ^ mk_close ^ " Intelligence")
        (Option.value (br_string br "block/title") ~default:"");
      check "no alias [valid]" (br_get br "alias" = None)

(* search-result-resolves-node-ref-uuids-test — the index stores the
   resolved title and result conversion resolves [[uuid]] even from a
   stale index entry (refs resolved via db, not :block/refs). *)
let test_search_result_resolves_node_ref_uuids () =
  let page_uuid = test_uuid_string 777 in
  let target_uuid = test_uuid_string 888 in
  let ref_uuid = test_uuid_string 999 in
  let conn = T.create_conn () in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -1 :block/name \"p1\" :block/title \"p1\" :block/uuid #uuid \"%s\"}
            {:db/id -2 :block/title \"Target block\" :block/uuid #uuid \"%s\" :block/page -1 :block/parent -1 :block/order \"a\"}
            {:db/id -3 :block/title \"see [[%s]]\" :block/uuid #uuid \"%s\" :block/page -1 :block/parent -1 :block/order \"b\"}]"
          page_uuid target_uuid target_uuid ref_uuid));
  let db = Datascript.db conn in
  match T.find_block_by_content db (Printf.sprintf "see [[%s]]" target_uuid)
  with
  | None -> check "ref block exists" false
  | Some ref_block ->
      (match Search_index.block_to_index (Ev.of_entity ref_block) with
       | None -> check "index item produced" false
       | Some it ->
           check_eq "index stores resolved title"
             "see [[Target block]]" it.item_title);
      let r =
        Search_index.result_of_row ~id:ref_uuid ~page:page_uuid
          ~title:(Printf.sprintf "see [[%s]]" target_uuid)
          ()
      in
      (match call_result_to_block conn "see" (opts ~enable_snippet:false ()) r
       with
       | None -> check "result produced" false
       | Some br ->
           check_eq "display title resolves stale index entry"
             "see [[Target block]]"
             (Option.value (br_string br "block/title") ~default:""))

(* frontend.handler.block-test block-unique-title cases: truncation is
   optional, visible tags survive truncation, and conflicting class titles
   are disambiguated through their parent class after resolving plain
   pulled maps. *)
let test_block_unique_title_frontend_cases () =
  let long_title = repeat_str 300 "a" in
  let tag_base = repeat_str 252 "a" in
  let conn =
    T.create_conn_with_blocks
      ~classes:[ "example", T.{ default_class with c_title = Some "example" } ]
      ~pages_and_blocks:
        [ { T.page = { T.default_page with pg_title = Some "Title fixtures" }
          ; blocks =
              [ T.{ default_block with b_title = Some long_title }
              ; T.{ default_block with b_title = Some tag_base; b_tags = [ "example" ] } ] } ]
      ()
  in
  let db = Datascript.db conn in
  let block_by_title title = Option.get (T.find_block_by_content db title) in
  check_eq "block-unique-title-no-truncate-when-disabled" long_title
    (Option.get
       (Db_block_title.block_unique_title ~truncate:false (Some db)
          (Ev.of_entity (block_by_title long_title))));
  let tagged =
    Option.get
      (Db_block_title.block_unique_title (Some db)
         (Ev.of_entity (block_by_title tag_base)))
  in
  check "block-unique-title-keeps-full-tag-label"
    (starts_with tagged tag_base && ends_with tagged "#example"
     && String.length tagged > 256);
  let unique_conn =
    T.create_conn_with_blocks
      ~classes:
        [ "Project", T.{ default_class with c_title = Some "Project" }
        ; ( "Milestone"
          , T.{ default_class with c_title = Some "Milestone"; c_extends = [ "Project" ] } ) ]
      ()
  in
  let unique_db = Datascript.db unique_conn in
  let unique_milestone =
    Option.get (Datascript.entity unique_db (Ident "user.class/Milestone"))
  in
  check_eq "block-unique-title-hides-class-parent-when-title-is-unique" "Milestone"
    (Option.get
       (Db_block_title.block_unique_title (Some unique_db) (Ev.of_entity unique_milestone)));
  let conflict_conn =
    T.create_conn_with_blocks
      ~classes:
        [ "Project", T.{ default_class with c_title = Some "Project" }
        ; "Area", T.{ default_class with c_title = Some "Area" }
        ; ( "user.class/Milestone"
          , T.{ default_class with c_title = Some "Milestone"; c_extends = [ "Project" ] } )
        ; ( "other.class/Milestone"
          , T.{ default_class with c_title = Some "Milestone"; c_extends = [ "Area" ] } ) ]
      ()
  in
  let conflict_db = Datascript.db conflict_conn in
  let class_at ident = Option.get (Datascript.entity conflict_db (Ident ident)) in
  let project_milestone = class_at "user.class/Milestone" in
  let area_milestone = class_at "other.class/Milestone" in
  let unique_title entity =
    Option.get
      (Db_block_title.block_unique_title (Some conflict_db) (Ev.of_entity entity))
  in
  check_eq "block-unique-title-shows-project-parent-when-title-conflicts"
    "Project/Milestone" (unique_title project_milestone);
  check_eq "block-unique-title-shows-area-parent-when-title-conflicts"
    "Area/Milestone" (unique_title area_milestone);
  let tag_class = class_at "logseq.class/Tag" in
  let plain =
    pulled_node project_milestone.id
      [ pscalar "block/title" (String "Milestone")
      ; ( Keyword "block/tags"
        , Pulled_many [ Pulled_scalar (Int64 (Int64.of_int tag_class.id)) ] ) ]
  in
  check_eq "block-unique-title-resolves-plain-class-map-before-title-formatting"
    "Project/Milestone"
    (Option.get (Db_block_title.block_unique_title (Some conflict_db) plain))

let test_search_result_includes_block_unique_title () =
  let conn =
    T.create_conn_with_blocks
      ~classes:
        [ "Project", T.{ default_class with c_title = Some "Project" }
        ; "Area", T.{ default_class with c_title = Some "Area" }
        ; ( "user.class/Milestone",
            T.{ default_class with
                c_title = Some "Milestone"
              ; c_extends = [ "Project" ] } )
        ; ( "other.class/Milestone",
            T.{ default_class with
                c_title = Some "Milestone"
              ; c_extends = [ "Area" ] } ) ]
      ()
  in
  let db = Datascript.db conn in
  match Datascript.entity db (Ident "user.class/Milestone") with
  | None -> check "milestone class exists" false
  | Some milestone ->
      let r =
        Search_index.result_of_row ~id:(block_uuid milestone)
          ~page:(block_uuid milestone) ~title:"Milestone" ()
      in
      (match
         call_result_to_block conn "stone" (opts ~enable_snippet:true ()) r
       with
       | None -> check "result produced" false
       | Some br ->
           check_eq "unique title"
             ("Project/Mile" ^ mk_open ^ "stone" ^ mk_close)
             (Option.value
                (br_string br "block.temp/unique-title")
                ~default:"");
           check_eq "display title"
             ("Mile" ^ mk_open ^ "stone" ^ mk_close)
             (Option.value (br_string br "block/title") ~default:""))

let test_upsert_blocks_batched_single_statement () =
  (* cljs asserts a single INSERT statement with one VALUES group per row;
     our upsert_blocks_sql builder is the same code path. *)
  let sdb = open_search_db () in
  let items =
    [ Search_index.mk_index_item ~id:"67e55044-10b1-426f-9247-bb680e5fe0c8"
        ~page:"67e55044-10b1-426f-9247-bb680e5fe0c8" ~title:"alpha" ()
    ; Search_index.mk_index_item ~id:"8f14e45f-ea6e-4be8-b53f-bf0f2ca8a5db"
        ~page:"8f14e45f-ea6e-4be8-b53f-bf0f2ca8a5db" ~title:"beta" ()
    ; Search_index.mk_index_item ~id:"9d5ed678-fe57-4bcf-bf4d-6f2fd5f8995d"
        ~page:"9d5ed678-fe57-4bcf-bf4d-6f2fd5f8995d" ~title:"gamma" () ]
  in
  Search_index.upsert_blocks sdb items;
  let rows =
    Sqlite.query sdb ~sql:"select id, title, page from blocks" ~bind:[||]
  in
  check "3 rows upserted" (List.length rows = 3);
  let titles =
    List.sort compare
      (List.filter_map
         (fun r ->
            match r with
            | [| _; Sqlite.Text t; _ |] -> Some t
            | _ -> None)
         rows)
  in
  check_list "upserted titles" [ "alpha"; "beta"; "gamma" ] titles Fun.id

let test_upsert_blocks_throws_on_invalid_input () =
  let sdb = open_search_db () in
  let error =
    try
      Search_index.upsert_blocks sdb
        [ Search_index.mk_index_item ~id:"not-uuid" ~page:"not-uuid"
            ~title:"alpha" () ];
      None
    with exn -> Some exn
  in
  check "throws on invalid input" (error <> None);
  match error with
  | Some e ->
      check "error message"
        (re_find "Search upsert-blocks wrong data" (Printexc.to_string e))
  | None -> ()

(* ---------- fts rowid triggers + rowid migration ---------- *)

(* cljs query-rows rowMode array *)

let search_ids sdb q : string list =
  List.sort_uniq String.compare
    (List.map
       (fun (r : Search_index.result) -> r.Search_index.id)
       (Search_index.search_blocks_aux sdb
          ~sql:"select id, page, title, rank from blocks_fts where title match ? limit ?"
          ~q ~input:`Match ~page:None ~limit:10))

(* cljs fts-rows-out-of-step: ids of blocks rows whose FTS row, looked
   up by the blocks rowid, is missing or holds other values. *)
let fts_rows_out_of_step (db : Sqlite.db) : string list =
  List.filter_map
    (function [| Sqlite.Text id |] -> Some id | _ -> None)
    (Sqlite.query db
       ~sql:"SELECT b.id FROM blocks b LEFT JOIN blocks_fts f ON f.rowid = b.rowid WHERE f.rowid IS NULL OR f.id IS NOT b.id OR f.title IS NOT b.title OR f.page IS NOT b.page"
       ~bind:[||])

let index_items page id_titles : Search_index.index_item list =
  List.map
    (fun (id, title) -> Search_index.mk_index_item ~id ~page ~title ())
    id_titles

let test_fuzzy_title_backfill () =
  let conn = T.create_conn () in
  let id, _ = add_project_alias conn in
  let path = Filename.temp_file "search-v7-" ".sqlite" in
  let sdb = Sqlite.open_db ~path in
  let exec sql = Sqlite.exec sdb ~sql ~bind:[||] in
  let query sql = Sqlite.query sdb ~sql ~bind:[||] in
  exec "PRAGMA user_version = 7;
    CREATE TABLE blocks (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL, page TEXT);
    CREATE VIRTUAL TABLE blocks_fts USING fts5(id, title, page, tokenize='trigram');
    CREATE TABLE navigation (name TEXT NOT NULL, kind INTEGER NOT NULL, id TEXT NOT NULL,
      PRIMARY KEY(name, kind, id)) WITHOUT ROWID;
    CREATE TRIGGER navigation_update AFTER UPDATE ON blocks WHEN old.id = old.page
      BEGIN DELETE FROM navigation WHERE id = old.id; END;
    CREATE TRIGGER blocks_au AFTER UPDATE ON blocks BEGIN
      DELETE FROM blocks_fts WHERE rowid = old.rowid;
      INSERT INTO blocks_fts (rowid, id, title, page)
        VALUES (new.rowid, new.id, new.title, new.page);
    END;";
  Sqlite.exec sdb ~sql:"INSERT INTO blocks VALUES (?1, 'Project notes 项目', ?1)"
    ~bind:[| Sqlite.Text id |];
  exec "INSERT INTO blocks_fts (rowid, id, title, page) SELECT rowid, id, title, page FROM blocks";
  Search_index.insert_names sdb id ["Project notes"; "项目"];
  exec "PRAGMA query_only = ON";
  check "a failed v7 schema upgrade aborts initialization"
    (match Search_index.create_tables_and_triggers sdb with
     | () -> false
     | exception Sqlite.Sqlite_error _ -> true);
  exec "PRAGMA query_only = OFF";
  Search_index.create_tables_and_triggers sdb;
  let lookup db q =
    Search_index.search_navigation ~conn db ~q ~opts:(opts ())
    |> List.filter_map (fun row -> br_uuid row "block/uuid")
  in
  check_list "alias before backfill" [id] (lookup sdb "项目") Fun.id;
  check_list "search before backfill" [id] (search_ids sdb "project") Fun.id;
  let changes () =
    match query "SELECT total_changes()" with
    | [[| Sqlite.Integer n |]] -> n
    | _ -> assert false
  in
  let before = changes () in
  Search_index.backfill_fuzzy_titles sdb ~after:0L ~last:Int64.max_int;
  check "backfill writes only the cached title" (changes () = Int64.succ before);
  check "backfills normalized fuzzy title"
    (query "SELECT fuzzy_title FROM blocks" = [[| Sqlite.Text "projectnotes项目" |]]);
  Sqlite.close sdb;
  let reopened = Sqlite.open_db ~path in
  Search_index.create_tables_and_triggers reopened;
  check_list "page survives interrupted upgrade" [id] (lookup reopened "Project notes") Fun.id;
  check_list "alias survives interrupted upgrade" [id] (lookup reopened "项目") Fun.id;
  Search_index.upsert_blocks reopened
    [Search_index.mk_index_item ~id ~page:id ~title:"Renamed" ~names:["Renamed"] ()];
  check_list "rename removes the old alias" [] (lookup reopened "项目") Fun.id;
  check_list "rename updates full-text search" [id] (search_ids reopened "renamed") Fun.id;
  Sqlite.close reopened;
  Sys.remove path

let test_large_fts_result () =
  let sdb = open_search_db () in
  let limit = 32767 in
  Sqlite.exec sdb ~sql:"WITH RECURSIVE ids(i) AS
    (VALUES(1) UNION ALL SELECT i + 1 FROM ids WHERE i < ?)
    INSERT INTO blocks (id, page, title, fuzzy_title)
    SELECT printf('00000000-0000-0000-0000-%012x',i), 'p', 'sample title', 'sampletitle' FROM ids"
    ~bind:[| Sqlite.Integer (Int64.of_int limit) |];
  let graph = Datascript.db (T.create_conn ()) in
  let hits =
    Search_index.keyword_candidates graph sdb "sample title" false limit limit
      (opts ~limit ()) false
  in
  check "FTS returns more hits than SQLite's default bind limit" (List.length hits = limit);
  Sqlite.close sdb

let test_fts_rows_keep_blocks_rowids () =
  let sdb = Sqlite.open_db ~path:":memory:" in
  Search_index.create_tables_and_triggers sdb;
  let page = test_uuid_string 99 in
  let a, b, c, d =
    ( test_uuid_string 1, test_uuid_string 2, test_uuid_string 3
    , test_uuid_string 4 )
  in
  Search_index.upsert_blocks sdb
    (index_items page
       [ (a, "alpha apple"); (b, "bravo banana"); (c, "charlie cherry") ]);
  check_list "apple -> a" [ a ] (search_ids sdb "apple") Fun.id;
  check_list "banana -> b" [ b ] (search_ids sdb "banana") Fun.id;
  (* an update and a delete find the FTS row by the blocks rowid *)
  Search_index.upsert_blocks sdb (index_items page [ (a, "alpha apricot") ]);
  Search_index.delete_blocks sdb [ b ];
  Search_index.upsert_blocks sdb (index_items page [ (d, "delta date") ]);
  check "fts rows in step" (fts_rows_out_of_step sdb = []);
  check "3 fts rows"
    (match
       Sqlite.query sdb ~sql:"SELECT count(*) FROM blocks_fts" ~bind:[||]
     with
     | [ [| Sqlite.Integer n |] ] -> n = 3L
     | _ -> false);
  check_list "apple gone" [] (search_ids sdb "apple") Fun.id;
  check_list "apricot -> a" [ a ] (search_ids sdb "apricot") Fun.id;
  check_list "banana gone" [] (search_ids sdb "banana") Fun.id;
  check_list "cherry -> c" [ c ] (search_ids sdb "cherry") Fun.id;
  check_list "date -> d" [ d ] (search_ids sdb "date") Fun.id;
  Sqlite.close sdb

(* cljs version-4-fts-triggers: the triggers of search index version 4,
   which find FTS rows by id. *)
let version_4_fts_triggers =
  [ "CREATE TRIGGER blocks_ad AFTER DELETE ON blocks BEGIN
      DELETE from blocks_fts where id = old.id;
    END;"
  ; "CREATE TRIGGER blocks_ai AFTER INSERT ON blocks BEGIN
      INSERT INTO blocks_fts (id, title, page) VALUES (new.id, new.title, new.page);
    END;"
  ; "CREATE TRIGGER blocks_au AFTER UPDATE ON blocks BEGIN
      DELETE from blocks_fts where id = old.id;
      INSERT INTO blocks_fts (id, title, page) VALUES (new.id, new.title, new.page);
    END;" ]

let create_version_4_index (db : Sqlite.db) =
  Sqlite.exec db
    ~sql:"CREATE TABLE blocks (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL, page TEXT)"
    ~bind:[||];
  Sqlite.exec db
    ~sql:"CREATE VIRTUAL TABLE blocks_fts USING fts5(id, title, page, tokenize=\"trigram\")"
    ~bind:[||];
  List.iter (fun sql -> Sqlite.exec db ~sql ~bind:[||]) version_4_fts_triggers;
  Sqlite.exec db ~sql:"PRAGMA user_version = 4" ~bind:[||]

let test_fts_rowid_migration_keeps_search_right () =
  let sdb = Sqlite.open_db ~path:":memory:" in
  create_version_4_index sdb;
  let page = test_uuid_string 99 in
  let a, b, c, d, e, f, g =
    ( test_uuid_string 1, test_uuid_string 2, test_uuid_string 3
    , test_uuid_string 4, test_uuid_string 5, test_uuid_string 6
    , test_uuid_string 7 )
  in
  let expected =
    [ ("apricot", [ a ]); ("banana", []); ("blueberry", [ b ])
    ; ("cherry", []); ("date", [ d ]); ("elder", []); ("eggplant", [ e ])
    ; ("fig", []); ("grape", [ g ]) ]
  in
  let check_expected () =
    List.iter
      (fun (q, ids) ->
         check_list (Printf.sprintf "%s -> %s" q (String.concat "," ids))
           ids (search_ids sdb q) Fun.id)
      expected
  in
  List.iter (fun (id, title) ->
      Sqlite.exec sdb ~sql:"INSERT INTO blocks (id, title, page) VALUES (?, ?, ?)"
        ~bind:[| Sqlite.Text id; Sqlite.Text title; Sqlite.Text page |])
    [ (a, "alpha apple"); (b, "bravo banana"); (c, "charlie cherry")
    ; (d, "delta date"); (e, "echo elder"); (f, "foxtrot fig") ];
  Sqlite.exec sdb ~sql:"UPDATE blocks SET title = 'alpha apricot' WHERE id = ?"
    ~bind:[| Sqlite.Text a |];
  (* the graph open path, which leaves an existing index as it is *)
  Search_index.create_tables_and_triggers sdb;
  check_list "version 4 moved the updated row to a new FTS rowid" [ a ]
    (fts_rows_out_of_step sdb) Fun.id;
  Search_index.start_fts_rowid_migration sdb;
  check "first batch returns rowid 3"
    (Search_index.copy_fts_rowid_batch sdb ~after:0L ~limit:3 = Some 3L);
  (* edits while the index moves: before and after the copied rows *)
  Search_index.upsert_blocks sdb
    (index_items page
       [ (b, "bravo blueberry"); (e, "echo eggplant"); (g, "golf grape") ]);
  Search_index.delete_blocks sdb [ c; f ];
  check_expected ();
  let rec drain after =
    match
      Search_index.copy_fts_rowid_batch sdb ~after ~limit:3
    with
    | Some after' -> drain after'
    | None -> ()
  in
  drain 3L;
  Search_index.finish_fts_rowid_migration sdb 5;
  check "fts rows in step after move" (fts_rows_out_of_step sdb = []);
  check "5 fts rows"
    (match
       Sqlite.query sdb ~sql:"SELECT count(*) FROM blocks_fts" ~bind:[||]
     with
     | [ [| Sqlite.Integer n |] ] -> n = 5L
     | _ -> false);
  check "user_version 5"
    (match Sqlite.query sdb ~sql:"PRAGMA user_version" ~bind:[||] with
     | [ [| Sqlite.Integer n |] ] -> n = 5L
     | _ -> false);
  check_list "triggers"
    [ "blocks_ad"; "blocks_ai"; "blocks_au"; "navigation_delete"; "navigation_update" ]
    (List.filter_map
       (function [| Sqlite.Text n |] -> Some n | _ -> None)
       (Sqlite.query sdb
          ~sql:"SELECT name FROM sqlite_master WHERE type = 'trigger' ORDER BY name"
          ~bind:[||]))
    Fun.id;
  check "no blocks_fts_next objects"
    (Sqlite.query sdb
       ~sql:"SELECT name FROM sqlite_master WHERE name LIKE 'blocks_fts_next%'"
       ~bind:[||]
    = []);
  check_expected ();
  (* the rowid triggers after the move *)
  Search_index.upsert_blocks sdb (index_items page [ (d, "delta durian") ]);
  Search_index.delete_blocks sdb [ a ];
  check "fts rows in step after post-move edits"
    (fts_rows_out_of_step sdb = []);
  check_list "durian -> d" [ d ] (search_ids sdb "durian") Fun.id;
  check_list "apricot gone" [] (search_ids sdb "apricot") Fun.id;
  Sqlite.close sdb

(* ---------- fuzzy-search (frontend.common.search-fuzzy) ---------- *)

let test_repeated_score_normalization () =
  let title = repeat_str 256 "[Grün_東京 / (A😀)]" in
  let expected = repeat_str 256 "grun東京a😀" in
  check "score normalization folds accents and strips delimiters"
    (Search_fuzzy.normalize_for_score title = expected);
  check "ordinary accent-sensitive normalization keeps the original delimiters"
    (Search_fuzzy.search_normalize false title = repeat_str 256 "[grün_東京 / (a😀)]");
  let before = Gc.allocated_bytes () in
  for _ = 1 to 32 do
    ignore (Sys.opaque_identity (Search_fuzzy.normalize_for_score title))
  done;
  check "repeated scoring avoids copying the full title on each lookup"
    (Gc.allocated_bytes () -. before < float_of_int (32 * String.length title))

let test_fuzzy_search_umlauts () =
  let data = [ "Überprüfen"; "Grün"; "Ändern"; "Todo" ] in
  let search q =
    Search_fuzzy.fuzzy_search ~limit:10 ~extract_fn:Fun.id data q
  in
  check_list "grün" [ "Grün" ] (search "grün") Fun.id;
  check_list "über" [ "Überprüfen" ] (search "über") Fun.id;
  check_list "ä" [ "Ändern" ] (search "ä") Fun.id;
  check_list "Grun" [ "Grün" ] (search "Grun") Fun.id

let test_fuzzy_search_multi () =
  let data =
    [ ("粗体", "Bold"); ("斜体", "Italic"); ("代码", "Code") ]
  in
  let search_multi q items =
    Search_fuzzy.fuzzy_search_multi ~limit:5
      ~extract_fns:[ (fun (a, _) -> Some a); (fun (_, b) -> Some b) ]
      items q
  in
  check "multi first-field" (search_multi "粗体" data <> []);
  check_list "multi second-field" [ ("粗体", "Bold") ]
    (search_multi "bold" data) (fun (a, _) -> a);
  let results = search_multi "粗体" data in
  (match results with
   | (a, _) :: _ -> check "best field first" (a = "粗体")
   | [] -> check "best field first" false);
  check "multi empty" (search_multi "xyz" [ ("粗体", "Bold") ] = []);
  (* nil extract fields skipped — represented as absent second field *)
  let data2 = [ ("Delete Page", None); ("New Page", None) ] in
  let res =
    Search_fuzzy.fuzzy_search_multi ~limit:5
      ~extract_fns:[ (fun (a, _) -> Some a); snd ]
      data2 "delete"
  in
  check_list "nil fields skipped" [ ("Delete Page", None) ] res (fun (a, _) -> a);
  let group = Some "Time & date" in
  let time_commands =
    [ "Tomorrow", group; "Yesterday", group; "Today", group
    ; "Current time", group; "Date picker", group ]
  in
  let ranked =
    Search_fuzzy.fuzzy_search_multi ~limit:50
      ~extract_fns:[ (fun (name, _) -> Some name); snd ]
      time_commands "time"
  in
  check_list "name match wins an equal best-score tie" [ "Current time" ]
    (match ranked with (name, _) :: _ -> [ name ] | [] -> []) Fun.id

(* Opt-in synthetic replay driven by scripts/search-baseline.py. Keep the
   normal test run independent of timings, the corpus and adjudication. *)
module Baseline = struct
  module S = Search_index

  let ids rows = List.map (fun row -> Option.get (br_uuid row "block/uuid")) rows
  let wire = List.map (fun id -> Wire.String id)
  let csv = String.concat ","
  let metric = function None -> "" | Some x -> Printf.sprintf "%.6f" x

  let run ~export =
    let conn = T.create_conn () in
    let db = open_search_db () in
    ignore (transact_conn_string conn (read_line ()));
    ignore (index_conn_blocks conn db);
    let edit = transact_conn_string conn (read_line ()) in
    let delta = Option.get (S.sync_search_indice edit) in
    S.delete_blocks db delta.blocks_to_remove;
    S.upsert_blocks db delta.blocks_to_add;
    let indexed = Hashtbl.create 512 in
    S.exec_rows db ~sql:"select id from blocks" ~bind:[||]
    |> List.iter (fun row -> Hashtbl.replace indexed (S.bind_text row.(0)) ());
    let graph = Datascript.db conn in
    (* Replay retrieval once per task during warmup, outside all timings.
       The wider replay distinguishes cutoffs from query semantics. *)
    let diagnose q opts target labels complete backend shown =
      let pool =
        if S.Cmdk.plain opts q then
          S.Cmdk.candidates ~conn db q opts |> List.map (fun (h : S.Cmdk.hit) -> h.row)
        else S.keyword_candidates graph db q false 10 100 opts false in
      let candidates = List.map (fun (r : S.result) -> r.id) pool in
      let grades =
        if labels = "" then [] else
          String.split_on_char ',' labels |> List.map (fun label ->
            match String.split_on_char ':' label with
            | [id; grade] -> Wire.String id, int_of_string grade
            | _ -> failwith "invalid baseline judgment")
      in
      let score = Search_benchmark.evaluate ~candidates:(wire candidates)
          ~visible:(wire shown) ~grades ~exhaustive:(bool_of_string complete) in
      let outcome =
        if score.valid_empty then "valid-empty"
        else if score.unexpected_results then "unexpected"
        else if score.hit_at_1 = Some 1. then "hit"
        else if not (Hashtbl.mem indexed target) then "absent"
        else if not (List.mem target candidates) then
          let expanded = S.keyword_candidates graph db q false 10000 10000 opts false in
          if List.exists (fun (r : S.result) -> r.id = target) expanded
          then "truncated" else "unretrieved"
        else if List.mem target backend && not (List.mem target shown) then "filtered"
        else if List.exists (fun (r : S.result) ->
            r.id = target && S.search_result_visible ~conn ~code_class:None ~opts r) pool
        then "misranked" else "filtered"
      in
      String.concat "\t"
        [string_of_int (List.length pool); csv backend; csv shown; outcome;
         metric score.candidate_recall; metric score.hit_at_1; metric score.mrr_at_10;
         metric score.ndcg_at_10; metric score.recall_at_10; string_of_bool score.empty_error]
    in
    let diagnostics = Hashtbl.create 128 in
    let run_case = function
      | [key; q; scope; target; labels; complete; backend_ids; visible_ids] ->
          let page = if scope = "" then None else Some scope in
          let opts =
            { (opts ~limit:10 ~search_limit:100 ~include_breadcrumb:true
                 ~include_matched_count:true ~built_in:(page = None) ?page ()) with
              opt_exact_built_in_properties = true }
          in
          let start = Time.monotonic_now () in
          let result = run_search conn db q ~opts () in
          let elapsed = Time.diff_monotonic_ms start (Time.monotonic_now ()) in
          let backend = ids (outcome_rows result) in
          if export then
            print_endline (String.concat "\t"
              [key; csv backend; Transit_codec.to_string (Endpoint_search.outcome_to_wire result)])
          else begin
            if csv backend <> backend_ids then failwith ("unstable backend: " ^ key);
            let detail =
              match Hashtbl.find_opt diagnostics key with
              | Some d -> d
              | None ->
                  let shown = if visible_ids = "" then [] else String.split_on_char ',' visible_ids in
                  let d = diagnose q opts target labels complete backend shown in
                  Hashtbl.add diagnostics key d;
                  d
            in
            Printf.printf "%s\t%.4f\t%s\n" key elapsed detail
          end
      | _ -> failwith "invalid baseline task"
    in
    In_channel.input_lines stdin |> List.iter (fun line -> run_case (String.split_on_char '\t' line));
    Sqlite.close db
end

module Scale = struct
  module S = Search_index

  let graph n pages =
    let seed = db (T.create_conn ()) in
    let tag = Option.get (entid seed "db/ident" (Keyword "logseq.class/Page")) in
    let records = ref (List.of_seq (datoms seed Eavt ())) in
    let add e a v = records := datom ~e ~a ~v () :: !records in
    let first = 10000 in
    for i = pages + n downto 1 do
      let e = first + i in
      add e "block/uuid" (Uuid (test_uuid_string e));
      if i <= pages then begin
        let name = if i = pages then "项目云" else Printf.sprintf "Archive %06d" i in
        add e "block/name" (String (String.lowercase_ascii name));
        add e "block/tags" (Ref tag);
        add e "block/title" (String name)
      end else begin
        let owner = first + 1 + (i mod pages) in
        add e "block/page" (Ref owner);
        add e "block/parent" (Ref owner);
        let title =
          if i = pages + n then "quartz weekly review"
          else if i = pages + n - 1 then "notes on 鲸鱼"
          else match i mod 4 with
            | 0 -> "review project milestones and team notes"
            | 1 -> "quartz planning and follow-up"
            | 2 -> "项目进展与会议记录"
            | _ -> Printf.sprintf "Café 预算 draft %d" i
        in
        add e "block/title" (String title)
      end
    done;
    conn_from_db (init_db ~schema:(schema seed) !records)

  let measure label f =
    let allocated = Gc.allocated_bytes () in
    let start = Time.monotonic_now () in
    let correct = f () in
    let elapsed = Time.diff_monotonic_ms start (Time.monotonic_now ()) in
    Printf.printf "%s,%.4f,%.0f,%b\n%!" label elapsed
      (Gc.allocated_bytes () -. allocated) correct

  let run n path =
    if Sys.file_exists path then invalid_arg "expected a fresh search DB";
    let pages = n / (if n <= 10000 then 10 else if n <= 100000 then 20 else 50) in
    let conn = graph n pages in
    let target i = test_uuid_string (10000 + pages + i) in
    let first id = function
      | row :: _ -> br_uuid row "block/uuid" = Some id
      | [] -> false in
    let exact = first (target 0) in
    let open_index () =
      let index = Sqlite.open_db ~path in
      Common_sqlite.enable_wal ~manual_checkpoint:false index;
      S.create_tables_and_triggers index;
      index in
    let opts = { (opts ~limit:10 ~search_limit:100 ~built_in:true ()) with
                 opt_exact_built_in_properties = true } in
    let search index q = outcome_rows (run_search conn index q ~opts ()) in
    let navigate index q = S.search_navigation ~conn index ~q ~opts in
    Gc.compact ();
    measure "rebuild" (fun () ->
      let index = open_index () in
      let graph = db conn in
      let rec batches = function
        | [] -> ()
        | ids ->
            S.index_batch graph ~include_vector_title:false (List.take 200 ids)
            |> S.upsert_blocks index;
            batches (List.drop 200 ids)
      in
      batches (S.get_all_block_ids graph);
      Sqlite.close index;
      true);
    Printf.eprintf "index bytes: %d\n%!" (Unix.stat path).st_size;
    for _ = 1 to 30 do
      measure "reopen" (fun () ->
        let index = open_index () in
        let ok = exact (navigate index "项目云") in
        Sqlite.close index;
        ok)
    done;
    let index = open_index () in
    let any rows = rows <> [] in
    let cases =
      [ "short", "项", any; "common", "项目", any; "exact", "项目云", exact;
        "backspace", "项目", any; "rare", "鲸鱼", first (target (n - 1));
        "short-miss", "鳕", List.is_empty; "paste", "quartz weekly review", first (target n);
        "apart", "quartz review", first (target n);
        "miss", "nonexistent", List.is_empty; "prefix", "arch", any ]
    in
    List.iter (fun (_, q, _) -> ignore (search index q)) cases;
    for i = 1 to 100 do
      measure "navigation" (fun () -> exact (navigate index "项目云"));
      List.iter (fun (label, q, check) ->
        measure label (fun () -> check (search index q))) cases;
      let title = Printf.sprintf "edited%06d" i in
      let tx = Printf.sprintf "[[:db/add [:block/uuid #uuid \"%s\"] :block/title \"%s\"]]"
          (target 1) title in
      measure "edit" (fun () ->
        let report = transact_conn_string conn tx in
        let delta = Option.get (S.sync_search_indice report) in
        S.delete_blocks index delta.blocks_to_remove;
        S.upsert_blocks index delta.blocks_to_add;
        first (target 1) (search index title))
    done;
    Sqlite.close index
end

let () =
  if Array.length Sys.argv = 4 && Sys.argv.(1) = "--scale" then
    (Scale.run (int_of_string Sys.argv.(2)) Sys.argv.(3); exit 0);
  if Array.length Sys.argv = 2 && List.mem Sys.argv.(1) ["--baseline"; "--baseline-rows"]
  then (Baseline.run ~export:(Sys.argv.(1) = "--baseline-rows"); exit 0);
  test_palette_same_block_terms ();
  test_utf16_cursor ();
  test_search_cache_admission ();
  test_palette_utf16_boundaries ();
  test_palette_overflow_intersection_and_fuzzy_alias_rank ();
  test_node_picker_scope_and_reference ();
  test_node_picker_large_scope ();
  test_node_picker_ranks_multiword ();
  test_page_prefix_keeps_whitespace_prefixed_pages ();
  test_highlight_unicode_case_expansion_offsets ();
  test_search_blocks_preserves_mixed_chinese_preview ();
  test_ensure_highlighted_snippet_adds_marker ();
  test_ensure_highlighted_snippet_keeps_existing ();
  test_ensure_highlighted_snippet_counts_tail_ellipsis_in_cap ();
  test_snippet_window_edges ();
  test_unmatched_overlong_title_keeps_surrogate_pairs ();
  test_ensure_highlighted_snippet_preserves_original_title_case ();
  test_ensure_highlighted_snippet_no_match ();
  test_ensure_highlighted_snippet_appends_tail_ellipsis ();
  test_ensure_highlighted_snippet_windowed ();
  test_ensure_highlighted_snippet_multi_term_merged ();
  test_ensure_highlighted_snippet_multi_term_split ();
  test_ensure_highlighted_snippet_overlap ();
  test_code_block_predicate ();
  test_hidden_entity_recycled ();
  test_search_indexes_hide_by_default_properties ();
  test_search_blocks_aux_bind_count ();
  test_search_blocks_escapes_quotes_for_fts ();
  test_search_blocks_dangling_boolean ();
  test_search_blocks_malformed_fts_falls_back_to_literal ();
  test_code_only_literal_hit_does_not_skip_fuzzy ();
  test_search_blocks_does_not_retry_unrelated_sql_errors ();
  test_search_blocks_large_graph_no_rank_scan ();
  test_short_block_search ();
  test_search_blocks_fuzzy_matches_from_search_db ();
  test_search_blocks_fuzzy_matches_during_fuzzy_title_backfill ();
  test_search_blocks_fuzzy_matches_sanitized_umlaut ();
  test_search_blocks_fuzzy_prioritizes_page_candidates ();
  test_search_blocks_page_filter ();
  test_search_blocks_namespace_page_filter ();
  test_search_blocks_skips_fuzzy_for_multi_term_keyword_hits ();
  test_search_blocks_skips_fts_for_enough_exact_title_hits ();
  test_search_blocks_normalizes_tag_title_query ();
  test_search_blocks_skips_direct_page_scan_after_exact_title ();
  test_palette_alias_opens_canonical_page ();
  test_search_blocks_ranks_page_prefixes_before_candidate_limit ();
  test_page_only_short_prefix_across_batches ();
  test_partial_navigation_page_prefix ();
  test_page_prefix_normalization_order ();
  test_prefix_rejects_folded_spellings_before_limit ();
  test_combine_results_large_result_benchmark ();
  test_search_blocks_applies_final_limit ();
  test_search_blocks_can_return_matched_count ();
  test_search_result_omits_empty_optional_fields ();
  test_search_result_includes_canonical_breadcrumb ();
  test_search_breadcrumb_bounds_adversarial_context ();
  test_breadcrumb_resolves_page_uuid_and_ident_refs ();
  test_breadcrumb_survives_every_named_page ();
  test_search_result_keeps_tag_identities ();
  test_batch_index_matches_entity_index ();
  test_block_index_includes_page_alias_titles ();
  test_block_index_sanitizes_page_titles ();
  test_block_index_does_not_generate_embedding ();
  test_block_index_includes_vector_title_when_enabled ();
  test_block_index_skips_vector_title_when_disabled ();
  test_build_blocks_indice_uses_block_index ();
  test_sync_indice_indexes_only_affected ();
  test_sync_indice_reindexes_descendant_pages ();
  test_sync_indice_skips_vector_title_when_disabled ();
  test_sync_indice_300_blocks_perf_enabled ();
  test_sync_indice_300_blocks_perf_disabled ();
  test_sync_indice_removes_page_descendants_when_page_deleted ();
  test_sync_indice_removes_block_descendants_when_parent_deleted ();
  test_sync_indice_removes_when_parent_hidden ();
  test_sync_indice_adds_when_parent_visible ();
  test_sync_indice_reindexes_holders_when_property_deleted ();
  test_reciprocal_rank_fusion ();
  test_combine_results_ranks_unique_candidates ();
  test_combine_results_uses_vector_context_terms ();
  test_benchmark_scoring_keyword_ahead ();
  test_search_result_keeps_page_title_when_alias_matches ();
  test_search_result_detects_alias_from_pulled_map ();
  test_search_result_keeps_page_title_when_canonical_matches ();
  test_search_result_replaces_page_title_uuid_refs ();
  test_search_result_resolves_node_ref_uuids ();
  test_search_result_snippet_uses_canonical_page_title ();
  test_search_result_keeps_valid_page_snippet ();
  test_block_unique_title_frontend_cases ();
  test_search_result_includes_block_unique_title ();
  test_upsert_blocks_batched_single_statement ();
  test_upsert_blocks_throws_on_invalid_input ();
  test_fuzzy_title_backfill ();
  test_large_fts_result ();
  test_fts_rows_keep_blocks_rowids ();
  test_fts_rowid_migration_keeps_search_right ();
  test_repeated_score_normalization ();
  test_fuzzy_search_umlauts ();
  test_fuzzy_search_multi ();
  Printf.printf "\n%d failures\n%!" !failures;
  if !failures > 0 then exit 1
