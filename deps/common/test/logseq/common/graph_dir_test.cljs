(ns logseq.common.graph-dir-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is testing]]
            [logseq.common.graph-dir :as graph-dir]))

(defn- encoded-sample [suffix]
  (str (.replaceAll (js/encodeURIComponent (sample "")) "%" "~") suffix))

(deftest repo->graph-dir-key-strips-db-prefix
  (testing "db-prefixed repo is mapped to prefix-free graph dir key"
    (is (= (sample "demo") (graph-dir/repo->graph-dir-key (str "logseq_db_" (sample "demo")))))))

(deftest repo->graph-dir-key-keeps-prefix-free-name
  (testing "prefix-free repo remains unchanged"
    (is (= (sample "demo") (graph-dir/repo->graph-dir-key (sample "demo"))))))

(deftest repo->encoded-graph-dir-name-encodes-special-characters
  (testing "db-prefixed repos resolve to the encoded on-disk graph dir name"
    (is (= (encoded-sample "foo~2Fbar")
           (graph-dir/repo->encoded-graph-dir-name (str "logseq_db_" (sample "foo/bar")))))
    (is (= (encoded-sample "space name")
           (graph-dir/repo->encoded-graph-dir-name (str "logseq_db_" (sample "space name")))))))

(deftest decode-graph-dir-name-decodes-only-canonical-encoded-names
  (testing "encoded graph dirs decode back to the logical graph dir key"
    (is (= (sample "foo/bar")
           (graph-dir/decode-graph-dir-name (sample "foo~2Fbar")))))
  (testing "legacy graph-dir encodings are not accepted"
    (is (nil? (graph-dir/decode-graph-dir-name (sample "foo++bar"))))
    (is (nil? (graph-dir/decode-graph-dir-name "a+3A+b")))))

(deftest decode-legacy-graph-dir-name-derives-only-legacy-compatible-names
  (testing "legacy token encoding decodes into graph name"
    (is (= (sample "foo/bar")
           (graph-dir/decode-legacy-graph-dir-name (sample "foo++bar"))))
    (is (= "a:b"
           (graph-dir/decode-legacy-graph-dir-name "a+3A+b"))))
  (testing "legacy uri-encoded names decode when valid"
    (is (= (sample "space name")
           (graph-dir/decode-legacy-graph-dir-name (sample "space%20name")))))
  (testing "invalid or canonical names are ignored"
    (is (nil? (graph-dir/decode-legacy-graph-dir-name (sample "foo~2Fbar"))))
    (is (nil? (graph-dir/decode-legacy-graph-dir-name "bad%ZZname")))))

(deftest graph-name-whitespace-boundaries
  (testing "logical names are trimmed before encoding and identity comparison"
    (doseq [repo [(str "  " (sample "demo  ")) (str "  logseq_db_" (sample "demo  ")) (str "logseq_db_ " (sample "demo "))]]
      (is (= (sample "demo") (graph-dir/repo->graph-dir-key repo)))
      (is (= (encoded-sample "demo") (graph-dir/repo->encoded-graph-dir-name repo)))
      (is (graph-dir/same-repo? (sample "demo") repo)))
    (is (= (encoded-sample "space name~2Fchild") (graph-dir/encode-graph-dir-name (str " \t" (sample "space name/child\n ")))))
    (is (nil? (graph-dir/repo->graph-dir-key "   "))))
  (testing "physical directories that change identity after trimming are ignored"
    (doseq [dir [" alpha " "   " "~20alpha" "alpha~20" "%20alpha" "alpha%20"]]
      (is (nil? (graph-dir/decode-graph-dir-name dir)) dir)))
  (testing "legacy diagnostic names are normalized"
    (is (= "old/name" (graph-dir/decode-legacy-graph-dir-name "%20old++name%20")))))
