(ns logseq.graph-parser.extract-test
  (:require [logseq.test-text :as u :refer [sample]]
            [cljs.test :refer [deftest is are]]
            [datascript.core :as d]
            [logseq.graph-parser.extract :as extract]))

;; This is a copy of frontend.components.repo/multiplatform-reserved-chars for reserved chars testing
(def multiplatform-reserved-chars ":\\*\\?\"<>|\\#\\\\")

;; Stuffs should be parsable (don't crash) when users dump some random files
(deftest page-name-parsing-tests
  (is (= (str u/page-label "/" u/hebrew) (#'extract/tri-lb-title-parsing (str u/page-label "___" u/hebrew))))
  (is (string? (#'extract/tri-lb-title-parsing  "___-_-_-_---___----")))
  (is (string? (#'extract/tri-lb-title-parsing  "_____///____---___----")))
  (is (string? (#'extract/tri-lb-title-parsing  "/_/////---/_----")))
  (is (string? (#'extract/tri-lb-title-parsing  "/\\#*%lasdf\\//__--dsll_____----....-._0x2B")))
  (is (string? (#'extract/tri-lb-title-parsing  "/\\#*%l;;&&;&\\//__--dsll_____----....-._0x2B")))
  (is (string? (#'extract/tri-lb-title-parsing  multiplatform-reserved-chars)))
  (is (string? (#'extract/tri-lb-title-parsing  "dsa&amp&semi;l dsalfjk jkl"))))

(deftest uri-decoding-tests
  (is (= u/han-grin-nfd (#'extract/safe-url-decode "%E4%B8%AD%F0%9F%98%80e%CC%81")))
  (is (= (#'extract/safe-url-decode "%*-sd%%%saf%=lks") "%*-sd%%%saf%=lks")) ;; Contains %, but invalid
  (is (= (#'extract/safe-url-decode "%2FDownloads%2FCNN%3AIs%5CAll%3AYou%20Need.pdf") "/Downloads/CNN:Is\\All:You Need.pdf"))
  (is (= (#'extract/safe-url-decode "asldkflksdaf啦放假啦睡觉啦啊啥的都撒娇浪费；dla") "asldkflksdaf啦放假啦睡觉啦啊啥的都撒娇浪费；dla")))

(deftest page-name-sanitization-backward-tests
  (is (= (str u/han-grin "/" u/arabic) (#'extract/tri-lb-title-parsing (str u/han-grin "%2F" u/arabic))))
  (is (= "abc.def.ghi.jkl" (#'extract/tri-lb-title-parsing "abc.def.ghi.jkl")))
  (is (= "abc/def/ghi/jkl" (#'extract/tri-lb-title-parsing "abc%2Fdef%2Fghi%2Fjkl")))
  (is (= "abc%/def/ghi/jkl" (#'extract/tri-lb-title-parsing "abc%25%2Fdef%2Fghi%2Fjkl")))
  (is (= "abc%2——ef/ghi/jkl" (#'extract/tri-lb-title-parsing "abc%2——ef%2Fghi%2Fjkl")))
  (is (= "abc&amp;2Fghi/jkl" (#'extract/tri-lb-title-parsing "abc&amp;2Fghi%2Fjkl")))
  (is (= "abc&lt;2Fghi/jkl" (#'extract/tri-lb-title-parsing "abc&lt;2Fghi%2Fjkl")))
  (is (= "abc&percnt;2Fghi/jkl" (#'extract/tri-lb-title-parsing "abc&percnt;2Fghi%2Fjkl")))
  (is (= "abc&semi;&;2Fghi/jkl" (#'extract/tri-lb-title-parsing "abc&semi;&;2Fghi%2Fjkl")))
  ;; happens when importing some compatible files on *nix / macOS
  (is (= multiplatform-reserved-chars (#'extract/tri-lb-title-parsing multiplatform-reserved-chars))))

(deftest path-utils-tests
  (is (= (sample "asldk lakls ") (#'extract/path->file-body (str "/data/app/" (sample "asldk lakls .lsad")))))
  (is (= (sample "asldk lakls ") (#'extract/path->file-body (sample "asldk lakls .lsad"))))
  (is (= (sample "asldk lakls") (#'extract/path->file-body (sample "asldk lakls"))))
  (is (= (sample "asldk lakls") (#'extract/path->file-body (str "/data/app/" (sample "asldk lakls")))))
  (is (= (sample "asldk lakls") (#'extract/path->file-body (str "file://data/app/" (sample "asldk lakls.as")))))
  (is (= (str "中文" (sample "asldk lakls")) (#'extract/path->file-body (str "file://中文data/app/中文" (sample "asldk lakls.as"))))))

;; Bare minimum schema to test extract
(def file-schema
  {:block/uuid {:db/unique :db.unique/identity}
   :block/name {:db/unique :db.unique/identity}})

(defn- extract [file content & [options]]
  (extract/extract file
                   content
                   (merge {:block-pattern "-" :db (d/empty-db file-schema)
                           :verbose false}
                          options)))

(defn- extract-block-content
  [text]
  (let [{:keys [blocks]} (extract "a.md" text)]
    (mapv :block/title blocks)))

(defn- extract-title [file text]
  (-> (extract file text) :pages first :block/properties :title))

(deftest extract-blocks-for-headings
  (is (= ["a" "b" "c"]
         (extract-block-content
          "- a
  - b
    - c")))

  (is (= [(str "## " (sample "hello")) "world" "nice" "nice" "bingo" "world"]
         (extract-block-content (str "## " (sample "hello
    - world
      - nice
        - nice
      - bingo
      - world")))))

  (is (= ["# a" "## b" "### c" "#### d" "### e" "f" "g" "h" "i" "j"]
         (extract-block-content "# a
## b
### c
#### d
### e
- f
  - g
    - h
  - i
- j"))))

(deftest parse-page-title
  (is (= nil
         (extract-title "foo.org" "")))
  (is (= (sample "Howdy")
         (extract-title "foo.org" (str "#+title: " (sample "Howdy")))))
  (is (= (sample "Howdy")
         (extract-title "foo.org" (str "#+TITLE: " (sample "Howdy")))))
  (is (= (sample "Howdy")
         (extract-title "foo.org" (str "#+TiTlE: " (sample "Howdy")))))
  (is (= (sample "diagram/abcdef")
         (extract-title "foo.org" (str ":PROPERTIES:
:ID:       72289d9a-eb2f-427b-ad97-b605a4b8c59b
:END:
#+TITLE: " (sample "diagram/abcdef")))))
  (is (= (sample "diagram/abcdef")
         (extract-title "foo.org" (str ":PROPERTIES:
:ID:       72289d9a-eb2f-427b-ad97-b605a4b8c59b
:END:
#+title: " (sample "diagram/abcdef"))))))

(deftest extract-blocks-with-property-pages-config
  (are [extract-args expected-refs]
       (= expected-refs
          (->> (apply extract extract-args)
               :blocks
               (mapcat #(->> % :block/refs (map :block/name)))
               set))

    ["a.md" (str "foo:: [[" u/page-label "]]") {:user-config {:property-pages/enabled? false}}]
    #{u/page-label}

    ["a.md" "foo:: #bar\nbaz:: #bing" {:user-config {:property-pages/enabled? true}}]
    #{"bar" "bing" "foo" "baz"}

    ["a.md" "foo:: #bar\nbaz:: #bing" {:user-config {:property-pages/enabled? false}}]
    #{"bar" "bing"}))

(deftest test-regression-1902
  (is (= [(sample "line1") "line2" "line3" "line4"]
         (extract-block-content
          (str "- " (sample "line1
    - line2
      - line3
     - line4"))))))

(deftest extract-file-links-with-formatted-labels
  (is (= [u/page-label] (map :block/name (:block/refs (first (:blocks (extract "note.md" (str "- [**" u/page-label "**](a.md)"))))))))
  (doseq [content ["- [k](a.md)"
                   "- [~~k~~](a.md)"
                   "- [**k**](a.md)"
                   "- [*k*](a.md)"]]
    (let [{:keys [pages blocks]} (extract "note.md" content)
          ref-names (mapcat #(map :block/name (:block/refs %)) blocks)]
      (is (seq blocks)
          (str "imports block for " content))
      (is (seq pages)
          (str "imports pages for " content))
      (is (= ["k"] (vec ref-names))
          (str "plain page-ref for " content)))))