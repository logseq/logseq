(ns ^:node-only logseq.graph-parser.exporter-bench
  "Speed benchmark for importing the docs graph, moved out of
  logseq.graph-parser.exporter-test, which keeps the import's checks. Run by
  `bb benchmark`. `pnpm test` never runs it: its test runner only takes
  `-test` namespaces under test/."
  (:require [cljs.test :refer [is]]
            [logseq.db.test.helper :as db-test]
            [logseq.graph-parser.exporter-test :as exporter-test]
            [logseq.graph-parser.test.docs-graph-helper :as docs-graph-helper]
            [logseq.graph-parser.test.helper :as test-helper :include-macros true :refer [deftest-async]]
            [logseq.outliner.db-pipeline :as db-pipeline]
            [promesa.core :as p]))

(deftest-async ^:benchmark export-docs-graph-with-convert-all-tags
  (p/let [file-graph-dir "test/resources/docs-0.10.12"
          _ (docs-graph-helper/clone-docs-repo-if-not-exists file-graph-dir "v0.10.12")
          start-time (cljs.core/system-time)
          conn (db-test/create-conn)
          _ (db-pipeline/add-listener conn)
          _ (#'exporter-test/import-file-graph-to-db file-graph-dir conn {:convert-all-tags? true})
          end-time (cljs.core/system-time)]
    ;; Add multiplicative factor for CI as it runs about twice as slow
    (let [max-time (-> 25 (* (if js/process.env.CI 2 1)))
          seconds (-> end-time (- start-time) (/ 1000))]
      (println (str "BENCHMARK import the docs graph, converting all tags: " (.toFixed seconds 2)
                    " s (limit " max-time " s)"))
      (is (< seconds max-time)
          (str "Importing large graph takes less than " max-time "s")))))
