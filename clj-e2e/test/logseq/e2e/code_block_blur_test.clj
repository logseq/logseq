(ns logseq.e2e.code-block-blur-test
  (:require
   [clojure.string :as string]
   [clojure.test :refer [deftest is testing use-fixtures]]
   [logseq.e2e.api :refer [ls-api-call!]]
   [logseq.e2e.block :as b]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.util :as util]
   [wally.main :as w]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(defn- content [uuid]
  (get (ls-api-call! :editor.getBlock uuid) "content"))

(deftest editing-a-code-block-then-clicking-another-block-test
  (testing "the code edit is saved into its own block, and the clicked block keeps its text"
    (b/new-block "other block")
    (let [other-uuid (get (ls-api-call! :editor.getCurrentBlock) "uuid")]
      (b/new-block "Text")
      (let [code-uuid (get (ls-api-call! :editor.getCurrentBlock) "uuid")]
        (util/exit-edit)
        (ls-api-call! :editor.updateBlock code-uuid "Text\n```python\nprint(1)\n```")
        (w/wait-for ".ls-block .CodeMirror")
        (w/click (.first (w/-query ".ls-block pre.CodeMirror-line")))
        (util/press-seq "x = 2\n")
        (b/jump-to-block "other block")
        (util/wait-timeout 1000)
        (is (= "other block" (content other-uuid)))
        (is (string/includes? (content code-uuid) "x = 2"))
        (is (string/starts-with? (content code-uuid) "Text\n```python\n"))
        (util/exit-edit)
        (util/wait-timeout 500)
        (is (= "other block" (content other-uuid)))))))
