(ns frontend.handler.db-based.editor-test
  (:require [cljs.test :refer [are async deftest is testing]]
            [datascript.core :as d]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.handler.db-based.editor :as db-editor-handler]
            [frontend.handler.property :as property-handler]
            [frontend.state :as state]
            [frontend.worker.handler.block :as block-handler]
            [frontend.worker.pipeline :as worker-pipeline]
            [logseq.db :as ldb]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]
            [promesa.core :as p]))

(deftest wrap-parse-block-standalone-fenced-code-test
  (are [title expected] (= expected
                           (select-keys
                            (db-editor-handler/wrap-parse-block {:block/title title})
                            [:block/title
                             :logseq.property.node/display-type
                             :logseq.property.code/lang]))
    "```\nSELECT value\nFROM records\n```"
    {:block/title "SELECT value\nFROM records"
     :logseq.property.node/display-type :code}

    "```sql\nSELECT value\nFROM records\n```"
    {:block/title "SELECT value\nFROM records"
     :logseq.property.node/display-type :code
     :logseq.property.code/lang "sql"}

    " \n```text\nindented\n```\n "
    {:block/title "indented"
     :logseq.property.node/display-type :code
     :logseq.property.code/lang "text"}))

(deftest wrap-parse-block-standalone-display-math-test
  (is (= {:block/title "E = mc^2"
          :logseq.property.node/display-type :math}
         (select-keys
          (db-editor-handler/wrap-parse-block {:block/title " \n$$\n  E = mc^2  \n$$\n "})
          [:block/title :logseq.property.node/display-type]))))

(deftest wrap-parse-block-math-block-saved-with-its-dollars-test
  (testing "a math block saved again with the editor's $$E=mc^2$$ keeps the formula alone"
    (is (= {:block/title "E=mc^2"
            :logseq.property.node/display-type :math}
           (select-keys
            (db-editor-handler/wrap-parse-block {:block/title "$$E=mc^2$$"
                                                 :logseq.property.node/display-type :math})
            [:block/title :logseq.property.node/display-type]))))
  (testing "a math block's formula without dollars is kept as is"
    (is (= "E=mc^2"
           (:block/title (db-editor-handler/wrap-parse-block {:block/title "E=mc^2"
                                                              :logseq.property.node/display-type :math})))))
  (testing "a code block keeps $$ text"
    (is (= "$$x$$"
           (:block/title (db-editor-handler/wrap-parse-block {:block/title "$$x$$"
                                                              :logseq.property.node/display-type :code}))))))

(deftest wrap-parse-block-markdown-heading-test
  (testing "normal blocks save markdown heading syntax as heading property"
    (is (= {:block/title "Heading"
            :logseq.property/heading 1}
           (select-keys (db-editor-handler/wrap-parse-block
                         {:block/title "# Heading"})
                        [:block/title :logseq.property/heading]))))

  (testing "raw display-type blocks preserve leading hash text"
    (doseq [display-type [:code :math]]
      (is (= {:block/title "# shell comment"
              :logseq.property.node/display-type display-type}
             (select-keys (db-editor-handler/wrap-parse-block
                           {:block/title "# shell comment"
                            :logseq.property.node/display-type display-type})
                          [:block/title
                           :logseq.property/heading
                           :logseq.property.node/display-type]))
          (str "Preserves content for " display-type)))))

(deftest wrap-parse-block-text-that-parses-to-other-properties-test
  (testing "an Org property drawer typed in a block is saved as text"
    (let [title ":PROPERTIES:\n:x: 1\n:END:"]
      (is (= {:block/title title}
             (select-keys (db-editor-handler/wrap-parse-block {:block/title title})
                          [:block/title :logseq.property/heading])))))
  (testing "seven hashes are not a heading"
    (is (= {:block/title "####### seven"}
           (select-keys (db-editor-handler/wrap-parse-block {:block/title "####### seven"})
                        [:block/title :logseq.property/heading])))))

(deftest wrap-parse-block-markdown-hashtag-link-test
  (testing "markdown link targets cached from hashtag autocomplete are saved as refs"
    (let [tag-uuid #uuid "5c6cd067-c602-4955-96b8-74b62e08113c"
          tag-page {:db/id 12
                    :block/title "Tag1"
                    :block/name "tag1"
                    :block/uuid tag-uuid
                    :block/tags [{:db/ident :logseq.class/Tag}]}]
      (with-redefs [state/get-state (fn [k]
                                      (case k
                                        :editor/block-refs #{tag-page}
                                        nil))]
        (let [result (db-editor-handler/wrap-parse-block
                      {:block/title "alias [Tag Number One](#Tag1)"})]
          (is (= (str "alias [Tag Number One](#[[" tag-uuid "]])")
                 (:block/title result)))
          (is (= [tag-uuid] (map :block/uuid (:block/refs result)))))))))

(deftest save-block-with-autocompleted-page-ref-test
  (testing "a page chosen in autocomplete is saved as a reference and isn't rewritten"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Source"}
                  :blocks [{:block/title "first"}]}
                 {:page {:block/title "Target"}}])
          block (db-test/find-block-by-content @conn "first")
          target (ldb/get-page @conn "Target")
          page-class (d/entity @conn :logseq.class/Page)
          entity-datoms (fn [entity]
                          (mapv (juxt :a :v) (d/datoms @conn :eavt (:db/id entity))))
          ;; same block map that the editor receives from the worker
          chosen-page (:block (block-handler/get-block-and-children
                               @conn (:block/uuid target) {:children? false}))
          ;; The worker may commit a rename while the editor holds the snapshot.
          _ (d/transact! conn [{:db/id (:db/id target)
                                :block/title "Renamed"
                                :block/name "renamed"}])
          target-before (entity-datoms target)
          page-class-before (entity-datoms page-class)
          pipeline-before @ldb/*transact-pipeline-fn]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (let [parsed (with-redefs [state/get-state (fn [k]
                                                     (when (= :editor/block-refs k)
                                                       #{chosen-page}))]
                       (db-editor-handler/wrap-parse-block
                        {:db/id (:db/id block)
                         :block/uuid (:block/uuid block)
                         :block/title "[[Target]]"}))]
          (outliner-core/save-block! conn parsed)
          (is (= [(:db/id target)]
                 (map :db/id (:block/refs (d/entity @conn (:db/id block))))))
          (is (= target-before (entity-datoms target)))
          (is (= page-class-before (entity-datoms page-class))))
        (finally
          (reset! ldb/*transact-pipeline-fn pipeline-before))))))

(deftest block-reference-preserves-target-page-ref-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Source"}
                :blocks [{:block/title "first"} {:block/title "second"}]}
               {:page {:block/title "LabTarget"}}])
        target (db-test/find-block-by-content @conn "first")
        second-block (db-test/find-block-by-content @conn "second")
        page (ldb/get-page @conn "LabTarget")
        parse (fn [id title]
                (db-editor-handler/wrap-parse-block {:block/uuid id :block/title title}))
        refs (fn [id] (map :db/id (:block/refs (d/entity @conn [:block/uuid id]))))
        pipeline-before @ldb/*transact-pipeline-fn]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (outliner-core/save-block! conn (parse (:block/uuid target) "[[LabTarget]]"))
      (is (= [(:db/id page)] (refs (:block/uuid target))))
      (doseq [insert? [false true]]
        (let [id (if insert? (random-uuid) (:block/uuid second-block))
              block (parse id (str "[[" (:block/uuid target) "]]"))]
          (if insert?
            (outliner-core/insert-blocks! conn [block] target {:sibling? true :keep-uuid? true})
            (outliner-core/save-block! conn block))
          (is (= [(:db/id target)] (refs id)))
          (is (= (str "[[" (:block/uuid page) "]]")
                 (:block/raw-title (d/entity @conn (:db/id target)))))
          (is (= [(:db/id page)] (refs (:block/uuid target))))))
      (finally
        (reset! ldb/*transact-pipeline-fn pipeline-before)))))

(deftest wrap-parse-block-preserves-multiple-block-refs-test
  (testing "multiple block refs are preserved without renderer DB validation"
    (let [block-uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
          ref-uuid-a #uuid "11111111-1111-1111-1111-111111111111"
          ref-uuid-b #uuid "22222222-2222-2222-2222-222222222222"]
      (with-redefs [state/get-state (constantly [])
                    ]
        (let [result (db-editor-handler/wrap-parse-block
                      {:block/uuid block-uuid
                       :block/title (str "((" ref-uuid-a ")) ((" ref-uuid-b "))")})]
          (is (= #{[:block/uuid ref-uuid-a]
                   [:block/uuid ref-uuid-b]}
                 (set (:block/refs result))))
          (is (= 2 (count (:block/refs result)))))))))

(deftest wrap-parse-block-uses-passed-block-without-current-block-rehydration-test
  (testing "passed block data is enough for display-type normalization and cached refs"
    (let [block-uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
          cached-ref-uuid #uuid "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
          block {:db/id 1
                 :block/uuid block-uuid
                 :block/title "# shell comment"
                 :logseq.property.node/display-type :code
                 :block/refs [{:db/id 2
                               :block/uuid cached-ref-uuid
                               :block/title "Cached Ref"}]}]
      (with-redefs [state/get-state (constantly [])]
        (let [result (db-editor-handler/wrap-parse-block block)]
          (is (= "# shell comment" (:block/title result)))
          (is (= :code (:logseq.property.node/display-type result)))
          (is (= [cached-ref-uuid]
                 (map :block/uuid (:block/refs result)))))))))

(deftest wrap-parse-block-preserves-cached-map-refs-without-renderer-db-test
  (let [block-uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        cached-ref-uuid #uuid "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        cached-ref {:db/id 2
                    :block/uuid cached-ref-uuid
                    :block/title "Cached Ref"}]
    (with-redefs [state/get-state (fn [k]
                                    (case k
                                      :editor/block-refs #{(assoc cached-ref :block/properties {:block/tags #{4}})}
                                      nil))]
      (let [result (db-editor-handler/wrap-parse-block
                    {:block/uuid block-uuid
                     :block/title "[[Cached Ref]]"})]
        (is (not (contains? (first (:block/refs result)) :block/properties)))
        (is (= (str "[[" cached-ref-uuid "]]")
               (:block/title result)))
        (is (= [cached-ref-uuid]
               (map :block/uuid (:block/refs result))))))))

(deftest wrap-parse-block-skips-page-refs-on-query-property-values-test
  (let [destructuring "(for [[t]] [:span t])"
        slash-destructuring "(for [[a b] xs] [:span (/ a b)])]]"
        page-ref-titles (fn [block]
                          (into #{} (keep :block/title) (:block/refs block)))]
    (testing "ordinary prose still extracts page refs from Clojure-like [[destructuring]]"
      (is (contains? (page-ref-titles
                      (db-editor-handler/wrap-parse-block {:block/title destructuring}))
                     "t")))

    (testing "query value blocks keep query/view code and do not extract page refs"
      (doseq [title [destructuring slash-destructuring]]
        (let [result (db-editor-handler/wrap-parse-block
                      {:block/title title
                       :logseq.property/created-from-property {:db/ident :logseq.property/query}})]
          (is (= title (:block/title result)))
          (is (empty? (page-ref-titles result)))
          (is (not-any? #(when (string? %) (re-find #"/" %))
                        (page-ref-titles result))))))

    (testing "existing page filters are rewritten to UUID refs"
      (let [home-uuid #uuid "cccccccc-cccc-cccc-cccc-cccccccccccc"
            result (db-editor-handler/wrap-parse-block
                    {:block/title "(and [[Home]] \"follow up\")"
                     :logseq.property/created-from-property {:db/ident :logseq.property/query}
                     :block/refs [{:block/uuid home-uuid :block/title "Home"}]})]
        (is (= (str "(and [[" home-uuid "]] \"follow up\")")
               (:block/title result)))
        (is (= #{home-uuid} (into #{} (map :block/uuid) (:block/refs result))))))))

(deftest save-file-transacts-through-worker-test
  (async done
    (let [calls (atom [])
          previous-state (state/get-state)
          previous-worker @state/*db-worker]
      (state/swap-state! assoc :git/current-repo "test")
      (reset! state/*db-worker
              (fn [method-k & args]
                (when (contains? #{:thread-api/pull :thread-api/transact} method-k)
                  (swap! calls conj (into [method-k] args)))
                (p/resolved nil)))
      (p/with-redefs [db/transact!
                      (fn [& _]
                        (throw (js/Error. "renderer DB transact should not be used")))]
        (-> (db-editor-handler/save-file! "pages/a.md" "content")
            (p/then
             (fn []
               (let [[pull-call transact-call] @calls
                     [pull-api pull-repo _pull-attrs pull-lookup] pull-call
                     [api repo tx-data tx-meta context] transact-call
                     file-tx (first tx-data)]
                 (is (= :thread-api/pull pull-api))
                 (is (= "test" pull-repo))
                 (is (= [:file/path "pages/a.md"] pull-lookup))
                 (is (= :thread-api/transact api))
                 (is (= "test" repo))
                 (is (= "pages/a.md" (:file/path file-tx)))
                 (is (= "content" (:file/content file-tx)))
                 (is (instance? js/Date (:file/created-at file-tx)))
                 (is (instance? js/Date (:file/last-modified-at file-tx)))
                 ;; new file entity must have a :block/uuid to be valid
                 (is (uuid? (:block/uuid file-tx)))
                 (is (nil? tx-meta))
                 (is (nil? context)))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally
             (fn []
               (reset! state/*db-worker previous-worker)
               (state/replace-state! previous-state)
               (done))))))))

(deftest save-file-omits-uuid-for-existing-file-entity-test
  (async done
    (let [calls (atom [])
          previous-state (state/get-state)
          previous-worker @state/*db-worker]
      (state/swap-state! assoc :git/current-repo "test")
      (reset! state/*db-worker
              (fn [method-k & args]
                (when (contains? #{:thread-api/pull :thread-api/transact} method-k)
                  (swap! calls conj (into [method-k] args)))
                (p/resolved (when (= method-k :thread-api/pull)
                              {:db/id 1}))))
      (-> (db-editor-handler/save-file! "pages/a.md" "content")
          (p/then
           (fn []
             (let [file-tx (first (nth (second @calls) 2))]
               (is (= :thread-api/pull (ffirst @calls)))
               (is (= :thread-api/transact (first (second @calls))))
               (is (not (contains? file-tx :block/uuid))))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (reset! state/*db-worker previous-worker)
             (state/replace-state! previous-state)
             (done)))))))

(deftest batch-set-heading-loads-blocks-through-worker-test
  (async done
    (let [block-id #uuid "22222222-2222-2222-2222-222222222222"
          previous-state (state/get-state)
          calls (atom [])]
      (state/swap-state! assoc :git/current-repo "test")
      (p/with-redefs [db-async/<get-blocks
                      (fn [repo block-ids]
                        (swap! calls conj [:get-blocks repo block-ids])
                        (p/resolved [{:block {:block/uuid block-id
                                              :block/raw-title "## Heading"}}]))
                      property-handler/set-block-property!
                      (fn [id property-id value]
                        (swap! calls conj [:set-property id property-id value])
                        (p/resolved nil))
                      property-handler/batch-set-block-property!
                      (fn [ids property-id value]
                        (swap! calls conj [:batch-set-property ids property-id value])
                        (p/resolved nil))]
        (-> (db-editor-handler/batch-set-heading! [block-id] 2)
            (p/then
             (fn []
               (is (= [[:get-blocks "test" [block-id]]
                       [:set-property block-id :block/title "Heading"]
                       [:batch-set-property [block-id] :logseq.property/heading 2]]
                      @calls))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally
             (fn []
               (state/replace-state! previous-state)
               (done))))))))
