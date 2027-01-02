(ns logseq.common.graph-test
  (:require [logseq.test-text :refer [sample]]
            [logseq.common.graph :as common-graph]
            [cljs.test :refer [deftest is use-fixtures async]]
            ["fs" :as fs]
            ["path" :as node-path]))

(use-fixtures
  :each
  ;; Cleaning tmp/ before leaves last tmp/ after a test run for dev and debugging
  {:before
   #(async done
           (if (fs/existsSync "tmp")
             (fs/rm "tmp" #js {:recursive true} (fn [err]
                                                  (when err (js/console.log err))
                                                  (done)))
             (done)))})

(defn- create-logseq-graph
  "Creates a minimal mock graph"
  [dir]
  (fs/mkdirSync (node-path/join dir "logseq") #js {:recursive true})
  (fs/mkdirSync (node-path/join dir "journals"))
  (fs/mkdirSync (node-path/join dir "pages")))

(deftest get-files
  (create-logseq-graph (str "tmp/" (sample "test-graph")))
  ;; Create files that are recognized
  (fs/writeFileSync (str "tmp/" (sample "test-graph/pages/foo.md")) "")
  (fs/writeFileSync (str "tmp/" (sample "test-graph/journals/2023_05_09.md")) "")
  (fs/mkdirSync (node-path/join (str "tmp/" (sample "test-graph")) "mirror" "markdown-notes") #js {:recursive true})
  (fs/mkdirSync (node-path/join (str "tmp/" (sample "test-graph")) "mirror" "markdown2") #js {:recursive true})
  (fs/writeFileSync (str "tmp/" (sample "test-graph/mirror/markdown-notes/foo.md")) "")
  (fs/writeFileSync (str "tmp/" (sample "test-graph/mirror/markdown2/foo.md")) "")
  ;; Create files that are ignored
  (fs/mkdirSync (node-path/join (str "tmp/" (sample "test-graph")) "logseq" "bak"))
  (fs/mkdirSync (node-path/join (str "tmp/" (sample "test-graph")) "mirror" "markdown" "pages") #js {:recursive true})
  (fs/writeFileSync (str "tmp/" (sample "test-graph/logseq/bak/baz.md")) "")
  (fs/writeFileSync (str "tmp/" (sample "test-graph/logseq/.gitignore")) "")
  (fs/writeFileSync (str "tmp/" (sample "test-graph/mirror/markdown/pages/foo.md")) "")
  (is (= [(str "tmp/" (sample "test-graph/journals/2023_05_09.md"))
          (str "tmp/" (sample "test-graph/mirror/markdown-notes/foo.md"))
          (str "tmp/" (sample "test-graph/mirror/markdown2/foo.md"))
          (str "tmp/" (sample "test-graph/pages/foo.md"))]
         (common-graph/get-files (str "tmp/" (sample "test-graph"))))))

(deftest ignored-markdown-mirror-path-honors-directory-boundary-test
  (is (common-graph/ignored-path? (str "tmp/" (sample "test-graph")) (str "tmp/" (sample "test-graph/mirror/markdown"))))
  (is (common-graph/ignored-path? (str "tmp/" (sample "test-graph")) (str "tmp/" (sample "test-graph/mirror/markdown/pages/foo.md"))))
  (is (not (common-graph/ignored-path? (str "tmp/" (sample "test-graph")) (str "tmp/" (sample "test-graph/mirror/markdown-notes/foo.md")))))
  (is (not (common-graph/ignored-path? (str "tmp/" (sample "test-graph")) (str "tmp/" (sample "test-graph/mirror/markdown2/foo.md"))))))
