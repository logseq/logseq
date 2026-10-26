(ns frontend.handler.editor-test
  (:require [clojure.test :refer [async deftest is testing use-fixtures]]
            [datascript.core :as d]
            [dommy.core :as dom]
            [frontend.commands :as commands]
            [frontend.components.editor :as editor-component]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.db.conn :as conn]
            [frontend.db.subs :as db-subs]
            [frontend.db.transact :as db-transact]
            [frontend.db.utils :as db-utils]
            [frontend.handler.assets :as assets-handler]
            [frontend.handler.block :as block-handler]
            [frontend.handler.editor :as editor]
            [frontend.handler.editor.assets :as editor-assets]
            [frontend.handler.editor.autopair :as editor-autopair]
            [frontend.handler.editor.format :as editor-format]
            [frontend.handler.paste :as paste-handler]
            [frontend.handler.property :as property-handler]
            [frontend.handler.route :as route-handler]
            [frontend.mobile.util :as mobile-util]
            [frontend.modules.outliner.op :as frontend-outliner-op]
            [frontend.search :as search]
            [frontend.state :as state]
            [frontend.test.helper :as test-helper]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [goog.dom :as gdom]
            [logseq.db :as ldb]
            [logseq.db.sqlite.build :as sqlite-build]
            [logseq.graph-parser.block :as gp-block]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.op :as outliner-op]
            [promesa.core :as p]))

(use-fixtures :each {:before (fn []
                              (async done
                                     (test-helper/start-test-db!)
                                     (done)))
                     :after (fn []
                              (state/set-current-repo! nil)
                              (test-helper/destroy-test-db!))})

(defn- <pull-page-from-test-db
  [api _repo _selector lookup]
  (p/resolved
   (when (= api :thread-api/pull)
     (when (= :block/name (first lookup))
       (let [test-db (conn/get-db test-helper/test-db)
             page-name (second lookup)]
         (if-let [page (ldb/get-page test-db page-name)]
           (select-keys page [:block/uuid :block/title :block/name])
           (gp-block/page-name->map page-name test-db true (state/get-date-formatter))))))))

(deftest extract-nearest-link-from-text-test
  (testing "Page, block and tag links"
    (is (= "page1"
           (editor/extract-nearest-link-from-text "[[page1]] [[page2]]" 0))
        "Finds first page link correctly based on cursor position")

    (is (= "page2"
           (editor/extract-nearest-link-from-text "[[page1]] [[page2]]" 10))
        "Finds second page link correctly based on cursor position")

    (is (= "tag"
           (editor/extract-nearest-link-from-text "#tag [[page1]]" 3))
        "Finds tag correctly")

    (is (= "61e057b9-f799-4532-9258-cfef6ce58370"
           (editor/extract-nearest-link-from-text
            "((61e057b9-f799-4532-9258-cfef6ce58370)) #todo" 5))
        "Finds block correctly"))

  (testing "Url links"
    (is (= "https://github.com/logseq/logseq"
           (editor/extract-nearest-link-from-text
            "https://github.com/logseq/logseq is #awesome :)" 0 editor/url-regex))
        "Finds url correctly")

    (is (not= "https://github.com/logseq/logseq"
              (editor/extract-nearest-link-from-text
               "https://github.com/logseq/logseq is #awesome :)" 0))
        "Doesn't find url if regex not passed")

    (is (= "https://github.com/logseq/logseq"
           (editor/extract-nearest-link-from-text
            "[logseq](https://github.com/logseq/logseq) is #awesome :)" 0 editor/url-regex))
        "Finds url in markdown link correctly"))

  (is (= "https://github.com/logseq/logseq"
         (editor/extract-nearest-link-from-text
          "[[https://github.com/logseq/logseq][logseq]] is #awesome :)" 0 editor/url-regex))
      "Finds url in org link correctly"))

(deftest own-order-number-list-uses-passed-block-test
  (is (true? (editor/own-order-number-list?
              {:db/id 1
               :logseq.property/order-list-type {:block/title "number"}})))
  (is (false? (editor/own-order-number-list?
              {:db/id 2
               :logseq.property/order-list-type {:block/title "roman"}}))))

(deftest selected-delete-restores-the-mounted-previous-block-test
  (let [block-id (random-uuid)
        block {:db/id 1
               :block/uuid block-id
               :block/title "previous"}
        sibling #js {}
        edits (atom [])]
    (aset sibling "__logseqBlock" block)
    (with-redefs [dom/attr (fn [node attr]
                             (when (identical? node sibling)
                               (case attr
                                 "blockid" (str block-id)
                                 "containerid" "17"
                                 nil)))
                  state/get-edit-block (constantly nil)
                  editor/edit-block! (fn [& args]
                                       (swap! edits conj args))]
      (let [edit-after-delete (#'editor/edit-previous-window-block-fn sibling)]
        (edit-after-delete [])
        (is (= block (ffirst @edits)))
        (is (= (count (:block/title block))
               (second (first @edits))))))))

(deftest get-state-uses-editor-args-block-without-renderer-rehydration-test
  (let [block {:db/id 1
               :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
               :block/title "current block"}
        node #js {:value "content"}]
    (with-redefs [state/get-editor-args
                  (constantly [{:on-hide :hide
                                :block block
                                :block-id 1
                                :block-parent-id 2
                                :format :markdown
                                :sidebar? true}
                               "edit-block-test"
                               {:container-id :main}])
                  gdom/getElement (fn [id]
                                    (when (= "edit-block-test" id)
                                      node))
                  util/get-selection-start (constantly 3)
                  util/rec-get-node (fn [_node attr]
                                      (when (= "ls-block" attr)
                                        :container))]
      (is (= {:config {:container-id :main}
              :on-hide :hide
              :sidebar? true
              :format :markdown
              :id "edit-block-test"
              :block block
              :block-id 1
              :block-parent-id 2
              :node node
              :value "content"
              :pos 3
              :block-container :container}
             (editor/get-state))))))

(deftest enter-handler-uses-the-keydown-target-snapshot-test
  (let [stale-node #js {:value ""}
        target #js {:value "a"
                    :selectionStart 1}
        stale-state {:node stale-node
                     :value ""
                     :pos 0}
        captured-state (atom nil)
        event #js {:target target
                   :preventDefault (fn [])}]
    (with-redefs [editor/get-state (constantly stale-state)
                  editor/inside-of-editor-block (constantly true)
                  editor/pending-new-block? (constantly false)
                  state/doc-mode-enter-for-new-line? (constantly false)
                  editor/inside-of-single-block (constantly false)
                  editor/keydown-new-block (fn [state]
                                             (reset! captured-state state))]
      (editor/keydown-new-block-handler event)
      (is (= {:node target
              :value "a"
              :pos 1}
             @captured-state)
          "Enter must use the textarea that received the keydown event."))))

(deftest enter-on-page-title-saves-and-exits-instead-of-splitting-test
  (let [target #js {:value "Alpha Beta Gamma"
                    :selectionStart 5}
        calls (atom [])
        event #js {:target target
                   :preventDefault (fn []
                                     (swap! calls conj :prevent-default))}]
    (with-redefs [editor/get-state (constantly {:block {:db/id 1
                                                        :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                                                        :block/title "Alpha Beta Gamma"}
                                                :config {:page-title? true}
                                                :node target
                                                :value "Alpha Beta Gamma"
                                                :pos 5})
                  editor/inside-of-editor-block (constantly true)
                  editor/pending-new-block? (constantly false)
                  state/doc-mode-enter-for-new-line? (constantly false)
                  editor/inside-of-single-block (constantly false)
                  editor/escape-editing (fn [& _args]
                                          (swap! calls conj :escape-editing))
                  editor/keydown-new-block (fn [_state]
                                             (swap! calls conj :new-block))]
      (editor/keydown-new-block-handler event)
      (is (= [:prevent-default :escape-editing] @calls)
          "Enter on a page title must save and exit without splitting the page entity."))))

(defn- fake-dom-node
  [attrs]
  #js {:classList #js {:contains (constantly false)}
       :closest (constantly nil)
       :querySelector (constantly nil)
       :getAttribute (fn [k] (get attrs k))})

(deftest arrow-down-out-of-a-refused-title-saves-it-once-test
  (async done
    (let [page-uuid #uuid "11111111-1111-1111-1111-111111111111"
          page {:db/id 1
                :block/uuid page-uuid
                :block/title "page 2"}
          input #js {:value "page"}
          current-block (fake-dom-node {})
          next-block (fake-dom-node {"blockid" "22222222-2222-2222-2222-222222222222"})
          previous-document (aget js/globalThis "document")
          saves (atom [])]
      (aset js/globalThis "document" #js {:activeElement input})
      (-> (p/with-redefs [state/get-edit-block (constantly page)
                          state/get-edit-content (constantly "page")
                          state/block-component-editing? (constantly false)
                          state/input-idle? (constantly true)
                          editor/handle-last-input (fn [])
                          util/rec-get-node (fn [_node class]
                                              (when (= "ls-block" class)
                                                current-block))
                          util/get-next-block-non-collapsed (constantly next-block)
                          editor/save-block! (fn [_repo block-uuid value]
                                               (swap! saves conj [:arrow-down block-uuid value])
                                               (p/rejected (ex-info "Duplicate page" {:type :notification})))
                          editor/save-current-block! (fn [_opts]
                                                       (swap! saves conj [:auto-save]))]
            ;; the last Backspace, "page 2" -> "page", schedules the 450 ms auto-save
            (editor/edit-box-on-change! #js {:target input} page "edit-block-page-title")
            (-> (editor/move-cross-boundary-up-down :down {:input input})
                (p/catch (fn [_error] nil)))
            (p/delay 600))
          (p/then (fn []
                    (is (= [[:arrow-down page-uuid "page"]] @saves)
                        "ArrowDown's save replaces the pending auto-save: a refused title is sent once, not twice.")))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (if (some? previous-document)
                         (aset js/globalThis "document" previous-document)
                         (js-delete js/globalThis "document"))
                       (done)))))))

(defn- arrow-up-into-page-title!
  "Runs ArrowUp from a page's first block into the page's title block, whose page is `page`;
  returns what happened: [:edit uuid] or [:select node]."
  [page]
  (let [block {:db/id 2
               :block/uuid #uuid "33333333-3333-3333-3333-333333333333"
               :block/title "first"}
        input #js {:value "first"}
        current-block (fake-dom-node {})
        title-block (fake-dom-node {"blockid" (str (:block/uuid page))})
        previous-document (aget js/globalThis "document")
        calls (atom [])]
    (aset js/globalThis "document" #js {:activeElement input})
    (-> (p/with-redefs [state/get-edit-block (constantly block)
                        state/get-edit-content (constantly "first")
                        state/block-component-editing? (constantly false)
                        util/rec-get-node (fn [node class]
                                            (cond
                                              (= "ls-block" class) current-block
                                              (and (= "ls-page-title" class) (identical? node title-block)) title-block))
                        util/get-prev-block-non-collapsed (constantly title-block)
                        db-async/<get-block (fn [_repo id & _opts]
                                              (p/resolved (when (= id (:block/uuid page)) page)))
                        editor/edit-block! (fn [b & _args] (swap! calls conj [:edit (:block/uuid b)]))
                        state/exit-editing-and-set-selected-blocks! (fn [nodes & _args]
                                                                       (swap! calls conj [:select (first nodes)]))]
          (p/let [_ (editor/move-cross-boundary-up-down :up {:input input})]
            (mapv (fn [[k v]] [k (if (identical? v title-block) :title-node v)]) @calls)))
        (p/finally (fn []
                     (if (some? previous-document)
                       (aset js/globalThis "document" previous-document)
                       (js-delete js/globalThis "document")))))))

(deftest arrow-up-into-a-journal-title-selects-it-test
  (async done
    (let [journal {:db/id 1
                   :block/uuid #uuid "00000001-2026-1025-0000-000000000000"
                   :block/title "Oct 25th, 2026"
                   :block/tags [{:db/ident :logseq.class/Journal}]}
          page {:db/id 4
                :block/uuid #uuid "44444444-4444-4444-4444-444444444444"
                :block/title "page 1"
                :block/tags [{:db/ident :logseq.class/Page}]}]
      (-> (p/let [journal-calls (arrow-up-into-page-title! journal)
                  page-calls (arrow-up-into-page-title! page)]
            (is (= [[:select :title-node]] journal-calls)
                "a journal's title is read-only: ArrowUp selects it instead of editing it")
            (is (= [[:edit (:block/uuid page)]] page-calls)
                "an ordinary page's title is still edited"))
          (p/catch (fn [e] (is false (str e))))
          (p/finally done)))))

(deftest keydown-new-block-keeps-the-keydown-editor-state-test
  (let [block {:db/id 1
               :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
               :block/title ""}
        keydown-node #js {:value "a"}
        stale-node #js {:value ""}
        keydown-state {:block block
                       :config {}
                       :node keydown-node
                       :value "a"
                       :pos 1}
        stale-state (assoc keydown-state
                           :node stale-node
                           :value ""
                           :pos 0)
        insert-call (atom nil)]
    (with-redefs [editor/auto-complete? (constantly false)
                  editor/get-state (constantly stale-state)
                  state/get-input (constantly stale-node)
                  editor/own-order-number-list? (constantly false)
                  editor/last-top-level-child? (constantly true)
                  editor/insert-new-block! (fn [& args]
                                             (reset! insert-call args))]
      (#'editor/keydown-new-block keydown-state)
      (is (= [keydown-state "a" nil] @insert-call)
          "The split must keep the content captured by keydown."))))

(defn- pending-new-block-state
  []
  (#'editor/pending-new-block))

(defn- with-pending-new-block!
  [f]
  (try
    (#'editor/start-pending-new-block!)
    (f)
    (finally
      (#'editor/clear-pending-new-block!))))

(defn- fake-keydown
  [target]
  #js {:target target
       :preventDefault (fn [])
       :stopPropagation (fn [])})

(deftest apply-pending-new-block-backspace-trims-or-noops-until-delete-test
  (testing "typed text is trimmed from the end when the block is not being deleted"
    (is (= {:typed-text "x"}
           (#'editor/apply-pending-new-block-backspace {:typed-text "xy"} false))))
  (testing "an empty buffer is a no-op before the editor has landed"
    (is (= {:typed-text ""}
           (#'editor/apply-pending-new-block-backspace {:typed-text ""} false)))
    (is (nil? (:delete? (#'editor/apply-pending-new-block-backspace {:typed-text ""} false)))))
  (testing "caret-at-start after landing still deletes the pending block"
    (is (true? (:delete? (#'editor/apply-pending-new-block-backspace {:typed-text "xy"} true))))
    (is (true? (:delete? (#'editor/apply-pending-new-block-backspace {:typed-text ""} true))))))

(deftest pending-new-block-delete-on-backspace-ignores-source-caret-until-editor-moves-test
  (let [source-id #uuid "11111111-1111-1111-1111-111111111111"
        new-id #uuid "22222222-2222-2222-2222-222222222222"
        pending {:typed-text "" :source-uuid source-id}
        empty-source #js {:value "" :selectionStart 0}
        new-block-start #js {:value "xy" :selectionStart 0}
        new-block-end #js {:value "xy" :selectionStart 2}]
    (testing "caret 0 on the source block is not a delete, including during a queued Tab indent"
      (is (false? (#'editor/pending-new-block-delete-on-backspace?
                   pending source-id (fake-keydown empty-source))))
      (is (false? (#'editor/pending-new-block-delete-on-backspace?
                   (assoc pending :tab-indent? true :typed-text "xy")
                   source-id
                   (fake-keydown empty-source)))))
    (testing "no current edit block is not a delete"
      (is (false? (#'editor/pending-new-block-delete-on-backspace?
                   pending nil (fake-keydown empty-source)))))
    (testing "after the editor has moved onto the new block, caret 0 deletes it"
      (is (true? (#'editor/pending-new-block-delete-on-backspace?
                  (assoc pending :typed-text "xy")
                  new-id
                  (fake-keydown new-block-start)))))
    (testing "after the editor has moved, caret at the end of typed text trims instead"
      (is (false? (#'editor/pending-new-block-delete-on-backspace?
                   (assoc pending :typed-text "xy")
                   new-id
                   (fake-keydown new-block-end)))))))

(deftest backspace-pending-new-block-state-matches-enter-sequences-test
  (testing "Enter, Enter, Backspace before landing leaves the in-flight block"
    (with-pending-new-block!
      (fn []
        (#'editor/backspace-pending-new-block! false)
        (let [pending (pending-new-block-state)]
          (is (= "" (:typed-text pending)))
          (is (nil? (:delete? pending)))
          (is (some? pending))))))
  (testing "Enter, x, y, Backspace before landing keeps x"
    (with-pending-new-block!
      (fn []
        (#'editor/append-pending-new-block-text! "x")
        (#'editor/append-pending-new-block-text! "y")
        (#'editor/backspace-pending-new-block! false)
        (is (= "x" (:typed-text (pending-new-block-state))))
        (is (nil? (:delete? (pending-new-block-state))))))))

(deftest start-pending-new-block-records-the-source-uuid-test
  (let [source-id #uuid "11111111-1111-1111-1111-111111111111"]
    (with-redefs [state/get-edit-block (constantly {:block/uuid source-id})]
      (with-pending-new-block!
        (fn []
          (is (= source-id (:source-uuid (pending-new-block-state))))
          (is (false? (#'editor/pending-new-block-delete-on-backspace?
                       (pending-new-block-state)
                       source-id
                       (fake-keydown #js {:value "" :selectionStart 0})))))))))

(deftest enter-while-insert-is-pending-is-dropped-test
  (let [calls (atom [])
        target #js {:value "" :selectionStart 0}
        event #js {:target target
                   :preventDefault (fn [] (swap! calls conj :prevent-default))}]
    (with-pending-new-block!
      (fn []
        (with-redefs [editor/get-state (constantly {:block {}
                                                    :config {}
                                                    :node target
                                                    :value ""
                                                    :pos 0})
                      editor/inside-of-editor-block (constantly true)
                      editor/auto-complete? (constantly false)
                      editor/keydown-new-block (fn [_state]
                                                 (swap! calls conj :new-block))
                      editor/insert-new-block! (fn [& _args]
                                                 (swap! calls conj :insert-new-block))]
          (editor/keydown-new-block-handler event)
          (is (= [:prevent-default] @calls)
              "A second Enter while the first insert is pending must not start another insert.")
          (is (nil? (:enter-at (pending-new-block-state)))
              "A second Enter is dropped, not queued, so Backspace cannot undo it."))))))

(deftest inserted-block-edit-uses-persisted-window-row-test
  (async done
    (let [block-id #uuid "11111111-1111-1111-1111-111111111111"
          pending-block {:block/uuid block-id :block/title "created"}
          inserted-block (assoc pending-block :db/id 10)
          calls (atom [])
          original-edit-block! editor/edit-block!]
      (set! editor/edit-block! (fn [block pos opts]
                                 (reset! calls [block pos opts])))
      (-> ((#'editor/inserted-block-edit-fn pending-block pending-block 7) [inserted-block])
          (p/then
           (fn []
             (is (= [inserted-block 0 {:container-id 7
                                       :save-code-editor? false
                                       :save-current-block? false
                                       :skip-load? true}]
                    @calls))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (set! editor/edit-block! original-edit-block!)
             (done)))))))

(deftest save-block-if-changed-uses-passed-block-content-test
  (let [block-uuid #uuid "11111111-1111-1111-1111-111111111111"
        block {:db/id 1
               :block/uuid block-uuid
               :block/title "Old title"}
        save-calls (atom [])
        tx-calls (atom [])]
    (with-redefs [conn/get-db (constantly :test-db)
                  db-transact/apply-outliner-ops (fn [db ops opts]
                                                   (reset! tx-calls [db ops opts])
                                                   :tx)
                  editor/wrap-parse-block identity
                  frontend-outliner-op/save-block! (fn [block opts]
                                            (swap! save-calls conj [block opts]))]
      (is (nil? (editor/save-block-if-changed! block " Old title ")))
      (is (empty? @save-calls)
          "Same trimmed title should not build a save op")
      (is (empty? @tx-calls)
          "Same trimmed title should not save")
      (is (= :tx (editor/save-block-if-changed! block "New title" {:source :test})))
      (is (= [[{:block/uuid block-uuid
                :block/title "New title"}
               nil]]
             @save-calls))
      (is (= [nil
              []
              {:source :test
               :outliner-op :save-block}]
             @tx-calls))
      (reset! save-calls [])
      (reset! tx-calls [])
      (is (= :tx (editor/save-block-if-changed! block "Old title" {:force? true})))
      (is (= [[{:block/uuid block-uuid
                :block/title "Old title"}
               nil]]
             @save-calls))
      (is (= [nil
              []
              {:force? true
               :outliner-op :save-block}]
             @tx-calls)))))

(deftest save-current-block-compares-with-latest-renderer-snapshot-test
  (let [repo "latest-renderer-block"
        block-uuid #uuid "22222222-2222-2222-2222-222222222222"
        stale-block {:db/id 1
                     :block/uuid block-uuid
                     :block/title "b1"}
        latest-block (atom (assoc stale-block :block/title "b1 new text"))
        input #js {:value "b1 new text"}
        snapshot-calls (atom [])
        tx-calls (atom [])]
    (with-redefs [state/editor-in-composition? (constantly false)
                  state/get-editor-action (constantly nil)
                  state/get-current-repo (constantly repo)
                  state/get-edit-input-id (constantly "editor")
                  state/get-edit-block (constantly stale-block)
                  gdom/getElement (constantly input)
                  db-subs/block-snapshot
                  (fn [block-id]
                    (swap! snapshot-calls conj block-id)
                    {:status :ready :value @latest-block})
                  conn/get-db (constantly nil)
                  editor/wrap-parse-block identity
                  frontend-outliner-op/save-block! (constantly nil)
                  db-transact/apply-outliner-ops
                  (fn [db ops opts]
                    (swap! tx-calls conj [db ops opts])
                    :tx)]
      (editor/save-current-block!)
      (is (= [block-uuid] @snapshot-calls))
      (is (empty? @tx-calls)
          "Already persisted editor content must not create another undo step")
      (reset! snapshot-calls [])
      (reset! tx-calls [])
      (reset! latest-block stale-block)
      (editor/save-current-block!)
      (is (= [block-uuid] @snapshot-calls))
      (is (= [[nil [] {:outliner-op :save-block}]]
             @tx-calls)
          "Content that differs from the persisted block must still be saved"))))

(defn- save-current-block-while-editor-action
  [{:keys [saved-title input-value editor-action flush-input?]}]
  (let [block-uuid #uuid "33333333-3333-3333-3333-333333333333"
        block {:db/id 1
               :block/uuid block-uuid
               :block/title saved-title}
        input #js {:value input-value}
        save-calls (atom [])
        tx-calls (atom [])]
    (with-redefs [state/editor-in-composition? (constantly false)
                  state/get-editor-action (constantly editor-action)
                  state/get-current-repo (constantly "flush-input-repo")
                  state/get-edit-input-id (constantly "editor")
                  state/get-edit-block (constantly block)
                  gdom/getElement (constantly input)
                  db-subs/block-snapshot
                  (constantly {:status :ready :value block})
                  conn/get-db (constantly nil)
                  editor/wrap-parse-block identity
                  frontend-outliner-op/save-block! (fn [block' opts]
                                                     (swap! save-calls conj [block' opts]))
                  db-transact/apply-outliner-ops
                  (fn [db ops opts]
                    (swap! tx-calls conj [db ops opts])
                    :tx)]
      (if flush-input?
        (editor/save-current-block! {:flush-input? true})
        (editor/save-current-block!)))
    {:save-calls @save-calls
     :tx-calls @tx-calls}))

(deftest save-current-block-flushes-input-while-editor-action-is-active-test
  (testing "new unsaved block title"
    (is (= {:save-calls []
            :tx-calls []}
           (save-current-block-while-editor-action
            {:saved-title ""
             :input-value "plain draft text"
             :editor-action :commands}))
        "The editor-action guard must still skip a regular save")
    (is (= {:save-calls [[{:block/uuid #uuid "33333333-3333-3333-3333-333333333333"
                           :block/title "plain draft text"}
                          nil]]
            :tx-calls [[nil [] {:outliner-op :save-block}]]}
           (save-current-block-while-editor-action
            {:saved-title ""
             :input-value "plain draft text"
             :editor-action :commands
             :flush-input? true}))
        "Flushing the input persists a new block's unsaved title while a slash action is active"))

  (testing "existing title with unsaved suffix"
    (is (= {:save-calls []
            :tx-calls []}
           (save-current-block-while-editor-action
            {:saved-title "baseline"
             :input-value "baseline draft suffix"
             :editor-action :property-input}))
        "The editor-action guard must still skip a regular save")
    (is (= {:save-calls [[{:block/uuid #uuid "33333333-3333-3333-3333-333333333333"
                           :block/title "baseline draft suffix"}
                          nil]]
            :tx-calls [[nil [] {:outliner-op :save-block}]]}
           (save-current-block-while-editor-action
            {:saved-title "baseline"
             :input-value "baseline draft suffix"
             :editor-action :property-input
             :flush-input? true}))
        "Flushing the input persists an unsaved suffix while the property/date picker is active")))

(deftest save-block-does-not-drop-a-revert-while-the-previous-save-is-pending-test
  (let [block-uuid #uuid "22222222-2222-2222-2222-222222222222"
        block {:db/id 1
               :block/uuid block-uuid
               :block/title "b"}
        first-save (p/deferred)
        tx-calls (atom [])]
    (with-redefs [db-subs/block-snapshot
                  (constantly {:status :ready :value block})
                  conn/get-db (constantly nil)
                  editor/wrap-parse-block identity
                  frontend-outliner-op/save-block! (constantly nil)
                  db-transact/apply-outliner-ops
                  (fn [db ops opts]
                    (swap! tx-calls conj [db ops opts])
                    first-save)]
      (editor/save-block-if-changed! block "bx")
      (editor/save-block-if-changed! block "b")
      (is (= 2 (count @tx-calls))
          "A revert must be queued behind an in-flight save instead of being compared with stale canonical data.")
      (p/resolve! first-save nil))))

(deftest open-block-in-sidebar-loads-target-through-worker-test
  (async done
    (let [page-id #uuid "11111111-1111-1111-1111-111111111111"
          block-id #uuid "22222222-2222-2222-2222-222222222222"
          worker-calls (atom [])
          sidebar-calls (atom [])
          original-get-current-repo state/get-current-repo
          original-<invoke-db-worker state/<invoke-db-worker
          original-sidebar-add-block! state/sidebar-add-block!
          restore! (fn []
                     (set! state/get-current-repo original-get-current-repo)
                     (set! state/<invoke-db-worker original-<invoke-db-worker)
                     (set! state/sidebar-add-block! original-sidebar-add-block!))]
      (set! state/get-current-repo (constantly "test"))
      (set! state/<invoke-db-worker
            (fn [& args]
              (swap! worker-calls conj (vec args))
              (p/resolved
               (case (last args)
                 [:block/uuid page-id] {:db/id 10}
                 [:block/uuid block-id] {:db/id 20
                                         :block/page {:db/id 10}}
                 nil))))
      (set! state/sidebar-add-block!
            (fn [& args]
              (swap! sidebar-calls conj (vec args))))
      (-> (p/do!
           (editor-format/open-block-in-sidebar! page-id)
           (editor-format/open-block-in-sidebar! block-id))
          (p/then
           (fn []
             (is (= [[:thread-api/pull "test" [:db/id {:block/page [:db/id]}] [:block/uuid page-id]]
                     [:thread-api/pull "test" [:db/id {:block/page [:db/id]}] [:block/uuid block-id]]]
                    @worker-calls))
             (is (= [["test" 10 :page]
                     ["test" 20 :block]]
                    @sidebar-calls))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (restore!)
             (done)))))))

(deftest open-link-in-sidebar-loads-target-through-worker-test
  (async done
    (let [page-db-id 10
          block-id #uuid "22222222-2222-2222-2222-222222222222"
          block-db-id 20
          nearest-pages (atom ["Some Page" (str block-id)])
          worker-calls (atom [])
          sidebar-calls (atom [])
          original-get-nearest-page editor/get-nearest-page
          original-get-current-repo state/get-current-repo
          original-<invoke-db-worker state/<invoke-db-worker
          original-sidebar-add-block! state/sidebar-add-block!
          restore! (fn []
                     (set! editor/get-nearest-page original-get-nearest-page)
                     (set! state/get-current-repo original-get-current-repo)
                     (set! state/<invoke-db-worker original-<invoke-db-worker)
                     (set! state/sidebar-add-block! original-sidebar-add-block!))]
      (set! editor/get-nearest-page (fn []
                                      (let [[pages] (swap-vals! nearest-pages rest)]
                                        (first pages))))
      (set! state/get-current-repo (constantly "test"))
      (set! state/<invoke-db-worker
            (fn [& args]
              (swap! worker-calls conj (vec args))
              (p/resolved
               (case (last args)
                 [:block/name "some page"] {:db/id page-db-id}
                 [:block/uuid block-id] {:db/id block-db-id}
                 nil))))
      (set! state/sidebar-add-block!
            (fn [& args]
              (swap! sidebar-calls conj (vec args))))
      (-> (p/do!
           (editor/open-link-in-sidebar!)
           (editor/open-link-in-sidebar!))
          (p/then
           (fn []
             (is (= [[:thread-api/pull "test" [:db/id] [:block/name "some page"]]
                     [:thread-api/pull "test" [:db/id] [:block/uuid block-id]]]
                    @worker-calls))
             (is (= [["test" page-db-id :page]
                     ["test" block-db-id :block]]
                    @sidebar-calls))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (restore!)
             (done)))))))

(deftest zoom-in-uses-current-edit-block-without-renderer-lookup-test
  (async done
    (let [block-id #uuid "11111111-1111-1111-1111-111111111111"
          calls (atom [])]
      (-> (p/with-redefs [state/editing? (constantly true)
                          state/get-edit-block (constantly {:block/uuid block-id})
                          state/clear-editor-action! (fn []
                                                       (swap! calls conj [:clear-editor-action]))
                          state/set-editing-block-id! (fn [id]
                                                        (swap! calls conj [:set-editing-block-id id]))
                          editor/save-current-block! (fn []
                                                       (swap! calls conj [:save-current-block])
                                                       (p/resolved nil))
                          route-handler/redirect-to-page! (fn [id]
                                                            (swap! calls conj [:redirect id])
                                                            (p/resolved nil))]
            (-> (try
                  (editor/zoom-in!)
                  (catch :default error
                    (p/rejected error)))
                (p/then
                 (fn []
                   (is (= [[:clear-editor-action]
                           [:set-editing-block-id [:unknown-container block-id]]
                           [:save-current-block]
                           [:redirect block-id]]
                          @calls))))
                (p/catch
                 (fn [error]
                   (is false (str error))))))
          (p/finally done)))))

(deftest zoom-out-loads-parent-through-worker-test
  (async done
    (let [block-id #uuid "11111111-1111-1111-1111-111111111111"
          parent-id #uuid "22222222-2222-2222-2222-222222222222"
          calls (atom [])
          original-editing? state/editing?
          original-get-current-repo state/get-current-repo
          original-get-current-page state/get-current-page
          original-get-edit-block state/get-edit-block
          original-get-editor-action state/get-editor-action
          original-clear-editor-action! state/clear-editor-action!
          original-set-editing-block-id! state/set-editing-block-id!
          original-<invoke-db-worker state/<invoke-db-worker
          original-redirect! route-handler/redirect!
          restore! (fn []
                     (set! state/editing? original-editing?)
                     (set! state/get-current-repo original-get-current-repo)
                     (set! state/get-current-page original-get-current-page)
                     (set! state/get-edit-block original-get-edit-block)
                     (set! state/get-editor-action original-get-editor-action)
                     (set! state/clear-editor-action! original-clear-editor-action!)
                     (set! state/set-editing-block-id! original-set-editing-block-id!)
                     (set! state/<invoke-db-worker original-<invoke-db-worker)
                     (set! route-handler/redirect! original-redirect!))]
      (set! state/editing? (constantly true))
      (set! state/get-current-repo (constantly "test"))
      (set! state/get-current-page (constantly (str block-id)))
      (set! state/get-edit-block (constantly {:block/uuid block-id}))
      (set! state/get-editor-action (constantly :skip-save))
      (set! state/clear-editor-action! (fn []
                                         (swap! calls conj [:clear-editor-action])))
      (set! state/set-editing-block-id! (fn [id]
                                          (swap! calls conj [:set-editing-block-id id])))
      (set! state/<invoke-db-worker (fn [api repo & args]
                                      (case api
                                        :thread-api/get-blocks
                                        (let [requests (first args)]
                                          (swap! calls conj [:get-blocks repo requests])
                                          (p/resolved [{:block {:db/id 10
                                                               :block/uuid block-id
                                                               :block/page {:db/id 100}}}]))

                                        :thread-api/get-block-parents
                                        (let [[id depth] args]
                                          (swap! calls conj [:get-block-parents repo id depth])
                                          (p/resolved [{:db/id 9
                                                        :block/uuid parent-id
                                                        :block/title "Parent"}]))

                                        :thread-api/get-page-route-info
                                        (let [page-name (first args)]
                                          (swap! calls conj [:route-info repo page-name])
                                          (p/resolved {:page-title (str page-name)})))))
      (set! route-handler/redirect! (fn [route]
                                      (swap! calls conj [:redirect route])
                                      nil))
      (-> (try
            (editor/zoom-out!)
            (catch :default error
              (p/rejected error)))
          (p/then
           (fn []
             (is (some #(= [:get-blocks "test" [{:id (str block-id)
                                                 :opts {:children? false}}]]
                           %)
                       @calls))
             (is (some #(= [:get-block-parents "test" 10 1] %)
                       @calls))
             (is (some #(and (= :route-info (first %))
                             (= parent-id (nth % 2 nil)))
                       @calls))
             (is (some #(= [:redirect {:to :page
                                       :path-params {:name (str parent-id)}
                                       :query-params nil}]
                           %)
                       @calls))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (restore!)
             (done)))))))

(deftest edit-last-block-after-inserted-uses-returned-block-test
  (let [block-id #uuid "11111111-1111-1111-1111-111111111111"
        inserted-block {:db/id 10
                        :block/uuid block-id
                        :block/title "inserted"}
        calls (atom [])]
    (with-redefs [util/schedule (fn [f]
                                  (swap! calls conj [:schedule])
                                  (f))
                  editor/edit-block! (fn [& args]
                                       (swap! calls conj (into [:edit-block] args)))
                  editor/clear-when-saved! (fn []
                                             (swap! calls conj [:clear-when-saved]))]
      (try
        (#'editor/edit-last-block-after-inserted! {:blocks [inserted-block]})
        (is (= [[:schedule]
                [:clear-when-saved]
                [:edit-block inserted-block :max {:save-current-block? false}]]
               @calls))
        (catch :default error
          (is false (str error)))))))

(deftest cycle-todo-uses-current-edit-block-test
  ;; cycle-todo! re-fetches the block before cycling (see db-test#1177), so
  ;; this now exercises the same async pattern as the move-selected-blocks
  ;; tests above instead of asserting synchronously right after the call.
  (async done
    (let [edit-block {:db/id 1
                      :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                      :logseq.property/status {:db/ident :logseq.property/status.todo}}
          tx-calls (atom [])
          cycle-calls (atom [])
          get-block-calls (atom [])]
      (-> (p/with-redefs [state/get-editor-action (constantly nil)
                          editor/get-selected-blocks (constantly nil)
                          state/get-edit-block (constantly edit-block)
                          state/get-edit-input-id (constantly "edit-block-test")
                          state/get-current-repo (constantly "test")
                          gdom/getElement (constantly #js {})
                          state/get-edit-pos (constantly 0)
                          conn/get-db (constantly :test-db)
                          db-async/<get-block (fn [repo id-or-uuid opts]
                                                (swap! get-block-calls conj [repo id-or-uuid opts])
                                                (p/resolved edit-block))
                          db-transact/apply-outliner-ops (fn [db ops opts]
                                                            (reset! tx-calls [db ops opts])
                                                            :tx)
                          editor/db-based-cycle-todo! (fn [block]
                                                        (swap! cycle-calls conj block))]
            (-> (try
                  (editor/cycle-todo!)
                  (catch :default error
                    (p/rejected error)))
                (p/then
                 (fn []
                   (is (= [["test" (:block/uuid edit-block) {:children? false}]]
                          @get-block-calls))
                   (is (= [edit-block] @cycle-calls))
                   (is (= [nil
                           []
                           {:outliner-op :cycle-todos}]
                          @tx-calls))))
                (p/catch
                 (fn [error]
                   (is false (str error))))))
          (p/finally done)))))

(deftest delete-block-aux-uses-passed-block-test
  (let [block-id #uuid "11111111-1111-1111-1111-111111111111"
        block {:db/id 1
               :block/uuid block-id
               :block/title "delete me"}
        top-level-block (assoc block :block/level 1)
        calls (atom [])]
    (with-redefs [block-handler/get-top-level-blocks
                  (fn [blocks]
                    (swap! calls conj [:top-level blocks])
                    [top-level-block])
                  frontend-outliner-op/delete-blocks!
                  (fn [blocks opts]
                    (swap! calls conj [:delete blocks opts]))
                  db-transact/apply-outliner-ops
                  (fn [_db ops opts]
                    (swap! calls conj [:apply ops opts]))]
      (try
        (editor/delete-block-aux! block)
        (is (= [[:top-level [block]]
                [:delete [top-level-block] {}]
                [:apply [] {:outliner-op :delete-blocks}]]
               @calls))
        (catch :default error
          (is false (str error)))))))

(deftest move-selected-blocks-loads-selection-through-worker-test
  (async done
    (let [block-id-a #uuid "11111111-1111-1111-1111-111111111111"
          block-id-b #uuid "22222222-2222-2222-2222-222222222222"
          block-a {:db/id 1
                   :block/uuid block-id-a
                   :block/title "A"}
          block-b {:db/id 2
                   :block/uuid block-id-b
                   :block/title "B"}
          target {:db/id 3
                  :block/uuid #uuid "33333333-3333-3333-3333-333333333333"}
          selection-active? (atom true)
          event #js {}
          calls (atom [])]
      (-> (p/with-redefs [util/stop (fn [e]
                                      (swap! calls conj [:stop e]))
                          state/get-selection-block-ids (constantly [block-id-a block-id-b])
                          state/get-current-repo (constantly "test")
                          db-async/<get-blocks
                          (fn [repo ids opts]
                            (swap! calls conj [:get-blocks repo ids opts])
                            (p/resolved [{:block block-a} {:block block-b}]))
                          block-handler/get-top-level-blocks
                          (fn [blocks]
                            (let [blocks (vec blocks)]
                              (swap! calls conj [:top-level blocks])
                              (map #(when @selection-active? %) blocks)))
                          state/clear-selection!
                          (fn []
                            (reset! selection-active? false))
                          editor/move-blocks!
                          (fn [blocks move-target opts]
                            (swap! calls conj [:move (mapv :block/uuid blocks) move-target opts]))
                          route-handler/go-to-search!
                          (fn [route opts]
                            (swap! calls conj [:go-to-search route (:action opts)])
                            ((:trigger opts) {:source-block target}))]
            (-> (try
                  (editor/move-selected-blocks event)
                  (catch :default error
                    (p/rejected error)))
                (p/then
                 (fn []
                   (is (= [[:stop event]
                           [:get-blocks "test" [block-id-a block-id-b] {:children? false}]
                           [:top-level [block-a block-b]]
                           [:go-to-search :nodes :move-blocks]
                           [:move [block-id-a block-id-b] target {:bottom? true}]]
                          @calls))))
                (p/catch
                 (fn [error]
                   (is false (str error))))))
          (p/finally done)))))

(deftest move-selected-blocks-uses-current-edit-block-test
  (async done
    (let [block-id #uuid "11111111-1111-1111-1111-111111111111"
          edit-block {:db/id 1
                      :block/uuid block-id
                      :block/title "Editing block"}
          event #js {}
          calls (atom [])]
      (-> (p/with-redefs [util/stop (fn [e]
                                      (swap! calls conj [:stop e]))
                          state/get-selection-block-ids (constantly [])
                          state/get-edit-block (constantly edit-block)
                          state/get-current-repo (constantly "test")
                          db-async/<get-blocks
                          (fn [repo ids opts]
                            (swap! calls conj [:get-blocks repo ids opts])
                            (p/resolved []))
                          block-handler/get-top-level-blocks
                          (fn [blocks]
                            (let [blocks (vec blocks)]
                              (swap! calls conj [:top-level blocks])
                              blocks))
                          route-handler/go-to-search!
                          (fn [route opts]
                            (swap! calls conj [:go-to-search route (:action opts)
                                               (mapv :block/uuid (:blocks opts))]))]
            (-> (try
                  (editor/move-selected-blocks event)
                  (catch :default error
                    (p/rejected error)))
                (p/then
                 (fn []
                   (is (= [[:stop event]
                           [:top-level [edit-block]]
                           [:go-to-search :nodes :move-blocks [block-id]]]
                          @calls))))
                (p/catch
                 (fn [error]
                   (is false (str error))))))
          (p/finally done)))))

(deftest cycle-todo-loads-selected-blocks-through-worker-test
  (async done
    (let [block-id-a #uuid "11111111-1111-1111-1111-111111111111"
          block-id-b #uuid "22222222-2222-2222-2222-222222222222"
          block-a {:db/id 1
                   :block/uuid block-id-a
                   :logseq.property/status {:db/ident :logseq.property/status.todo}}
          block-b {:db/id 2
                   :block/uuid block-id-b
                   :logseq.property/status {:db/ident :logseq.property/status.doing}}
          cycle-calls (atom [])
          worker-calls (atom [])
          original-cycle-todo! editor/db-based-cycle-todo!]
      (set! editor/db-based-cycle-todo!
            (fn [block]
              (swap! cycle-calls conj block)))
      (-> (p/with-redefs [state/get-editor-action (constantly nil)
                          editor/get-selected-blocks (constantly [:node-a :node-b])
                          dom/attr (fn [node attr]
                                     (when (= "blockid" attr)
                                       (case node
                                         :node-a (str block-id-a)
                                         :node-b (str block-id-b))))
                          state/get-current-repo (constantly "test")
                          db-async/<get-blocks
                          (fn [repo ids opts]
                            (swap! worker-calls conj [:get-blocks repo ids opts])
                            (p/resolved [{:block block-a} {:block block-b}]))]
            (-> (try
                  (editor/cycle-todo!)
                  (catch :default error
                    (p/rejected error)))
                (p/then
                 (fn []
                   (is (= [[:get-blocks "test" [block-id-a block-id-b] {:children? false}]]
                          @worker-calls))
                   (is (= [block-a block-b] @cycle-calls))))
                (p/catch
                 (fn [error]
                   (is false (str error))))))
          (p/finally (fn []
                       (set! editor/db-based-cycle-todo! original-cycle-todo!)
                       (done)))))))

(deftest db-based-cycle-todo-uses-block-status-test
  (let [block-uuid #uuid "11111111-1111-1111-1111-111111111111"
        set-calls (atom [])]
    (with-redefs [property-handler/set-block-property!
                  (fn [& args]
                    (swap! set-calls conj (vec args)))]
      (editor/db-based-cycle-todo!
       {:block/uuid block-uuid
        :logseq.property/status {:db/ident :logseq.property/status.todo}})
      (is (= [[block-uuid :logseq.property/status :logseq.property/status.doing]]
             @set-calls)))))

(defn- follow-page-link-result
  [{:keys [page-title existing-page?]}]
  (let [events (atom [])
        redirects (atom [])
        worker-page-uuid (random-uuid)
        input-id "edit-block-test"
        input #js {:value (str "Open [[" page-title "]]")}]
    (p/with-redefs [state/get-edit-block (constantly {:block/uuid (random-uuid)})
                    state/get-edit-input-id (constantly input-id)
                    gdom/getElement (fn [id]
                                      (when (= input-id id)
                                        input))
                    cursor/pos (constantly 10)
                    editor/save-current-block! (constantly nil)
                    state/clear-editor-action! (constantly nil)
                    state/clear-edit! (constantly nil)
                    db-async/<get-block (fn [_repo title _opts]
                                          (p/resolved
                                           (when (and existing-page? (= page-title title))
                                             {:block/title title
                                              :block/uuid worker-page-uuid})))
                    state/pub-event! (fn [event]
                                       (swap! events conj event)
                                       (p/resolved nil))
                    route-handler/redirect-to-page! (fn [& args]
                                                      (swap! redirects conj args))]
      (p/let [_ (editor/follow-link-under-cursor!)]
        {:events @events
         :redirects @redirects}))))

(deftest follow-link-under-cursor-opens-existing-page-test
  (async done
    (-> (follow-page-link-result {:page-title "Project"
                                  :existing-page? true})
        (p/then
         (fn [{:keys [events redirects]}]
           (is (empty? events))
           (is (= [["Project"]] redirects))
           (done))))))

(deftest follow-link-under-cursor-creates-missing-page-test
  (async done
    (-> (follow-page-link-result {:page-title "May 15th, 2026"
                                  :existing-page? false})
        (p/then
         (fn [{:keys [events redirects]}]
           (is (= [[:page/create "May 15th, 2026"]] events))
           (is (empty? redirects))
           (done))))))

(deftest follow-link-under-cursor-uses-worker-page-before-creating-test
  (async done
    (-> (follow-page-link-result {:page-title "May 15th, 2026"
                                  :existing-page? true})
        (p/then
         (fn [{:keys [events redirects]}]
           (is (empty? events))
           (is (= [["May 15th, 2026"]] redirects))
           (done))))))

(deftest follow-link-under-cursor-uses-worker-without-renderer-page-lookup-test
  (async done
    (let [page-title "Project"
          events (atom [])
          redirects (atom [])
          input-id "edit-block-test"
          input #js {:value (str "Open [[" page-title "]]")}]
      (p/with-redefs [state/get-edit-block (constantly {:block/uuid (random-uuid)})
                      state/get-edit-input-id (constantly input-id)
                      gdom/getElement (fn [id]
                                        (when (= input-id id)
                                          input))
                      cursor/pos (constantly 10)
                      editor/save-current-block! (constantly nil)
                      state/clear-editor-action! (constantly nil)
                      state/clear-edit! (constantly nil)
                      state/get-current-repo (constantly "test")
                      db-async/<get-block (fn [repo title opts]
                                            (is (string? repo))
                                            (is (= page-title title))
                                            (is (= {:children? false} opts))
                                            (p/resolved {:block/title title
                                                         :block/uuid (random-uuid)}))
                      state/pub-event! (fn [event]
                                         (swap! events conj event)
                                         (p/resolved nil))
                      route-handler/redirect-to-page! (fn [& args]
                                                        (swap! redirects conj args))]
        (-> (editor/follow-link-under-cursor!)
            (p/then
             (fn []
               (is (empty? @events))
               (is (= [[page-title]] @redirects))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally done))))))

(defn- keyup-handler
  "Spied version of editor/keyup-handler"
  [{:keys [value cursor-pos action commands event-key]
    ;; Default to some commands matching which matches default behavior for most
    ;; completion scenarios
    :or {commands [:fake-command]}}]
  ;; Reset editor action in order to test result
  (state/set-editor-action! action)
  ;; Default cursor pos to end of line and released key to last char of value
  (let [pos (or cursor-pos (count value))
        event-key (or event-key (subs value (dec (count value))))
        input #js {:value value}
        command (subs value 1)]
    (with-redefs [editor/get-last-command (constantly command)
                  editor/get-matched-commands (constantly commands)
                  ;; Ignore as none of its behaviors are tested
                  editor/default-case-for-keyup-handler (constantly nil)
                  cursor/pos (constantly pos)]
      ((editor/keyup-handler nil input)
       #js {:key event-key}
       nil))))

(deftest keyup-handler-test
  (testing "Command autocompletion"
    ;; default last matching command is ""
    (keyup-handler {:value "/z"
                    :action :commands
                    :commands []})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if no matches but differs from last success by <= 2 chars")

    (keyup-handler {:value "/zz"
                    :action :commands
                    :commands []})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if no matches but differs from last success by <= 2 chars")

    (keyup-handler {:value "/zzz"
                    :action :commands
                    :commands []})
    (is (= nil (state/get-editor-action))
        "Completion closed if no matches and > 2 chars form last success")

    (keyup-handler {:value "/b"
                    :action :commands
                    :commands [:fake-command]})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if there is a matching command")

    (keyup-handler {:value "/ " :action :commands})
    (is (= nil (state/get-editor-action))
        "Completion closed after a space follows /")

    (keyup-handler {:value "/block " :action :commands})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if space is part of the search term for /"))

  (testing "Tag autocompletion"
    (keyup-handler {:value "foo #b" :action :page-search-hashtag})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Completion stays open for one tag")

    (keyup-handler {:value "text # #bar"
                    :action :page-search-hashtag
                    :cursor-pos 6})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Completion stays open when typing tag before another tag"))
  ;; Reset state
  (state/set-editor-action! nil))

(deftest keyup-handler-converts-backticks-to-code-block-test
  (doseq [[value event-key] [["```" "`"]
                             ["``````" "`"]
                             ;; dead-key commits the backtick via space or a
                             ;; repeated Dead key release
                             ["```" " "]
                             ["```" "Dead"]
                             ;; IME process/unidentified key releases
                             ["```" "Process"]
                             ["```" "Unidentified"]]]
    (let [events (atom [])]
      (with-redefs [state/set-edit-content! (constantly nil)
                    state/get-edit-block (constantly {:block/uuid (random-uuid)})
                    state/pub-event! (fn [event] (swap! events conj event))]
        (keyup-handler {:value value :event-key event-key}))
      (is (= [[:editor/upsert-type-block :code]]
             (map (fn [[event-name {:keys [type]}]] [event-name type]) @events))
          (str value " with key " (pr-str event-key))))))

(deftest keyup-handler-ignores-backticks-on-non-typing-keyup-test
  (doseq [event-key ["ArrowLeft" "ArrowRight" "Shift" "Escape"]]
    (let [events (atom [])]
      (with-redefs [state/set-edit-content! (constantly nil)
                    state/get-edit-block (constantly {:block/uuid (random-uuid)})
                    state/pub-event! (fn [event] (swap! events conj event))]
        (keyup-handler {:value "```" :event-key event-key}))
      (is (empty? @events) event-key))))

(defn- create-tag-with-alias!
  []
  (let [{:keys [init-tx block-props-tx]}
        (sqlite-build/build-blocks-tx
         {:pages-and-blocks [{:page {:block/title "Project Tag"}
                              :blocks []}
                             {:page {:block/title "Alias Only"}
                              :blocks []}]
          :auto-create-ontology? true})
        init-index (map #(select-keys % [:block/uuid]) init-tx)
        test-conn (conn/get-db test-helper/test-db false)]
    (d/transact! test-conn (concat init-index init-tx block-props-tx)))
  (let [test-db (conn/get-db test-helper/test-db)
        class (ldb/get-case-page test-db "Project Tag")
        alias (ldb/get-case-page test-db "Alias Only")]
    (d/transact! (conn/get-db test-helper/test-db false)
                 [{:db/id (:db/id class)
                   :block/alias #{(:db/id alias)}
                   :block/tags #{:logseq.class/Tag}}])))

(deftest get-matched-classes-includes-class-aliases
  (async done
    (let [class-uuid #uuid "11111111-1111-1111-1111-111111111111"
          alias-uuid #uuid "22222222-2222-2222-2222-222222222222"
          alias {:db/id 2
                 :block/uuid alias-uuid
                 :block/title "Alias Only"}
          class {:db/id 1
                 :block/uuid class-uuid
                 :block/title "Project Tag"
                 :db/ident :user.class/project-tag
                 :block/alias #{alias}}
          original-<get-all-classes db-async/<get-all-classes
          original-<invoke-db-worker state/<invoke-db-worker
          previous-worker @state/*db-worker]
      (set! state/<invoke-db-worker (fn [& _args] (p/resolved nil)))
      (reset! state/*db-worker (fn [& _args] (p/resolved nil)))
      (create-tag-with-alias!)
      (set! db-async/<get-all-classes (fn [_repo _opts]
                                        (p/resolved [class])))
      (-> (p/let [title-matches (editor/get-matched-classes "Project Tag")
                  alias-matches (editor/get-matched-classes "Alias Only")]
            (is (= ["Project Tag"]
                   (map :block/title title-matches))
                "Existing tag title matching still works")
            (is (= [{:db/id 1
                     :db/ident :user.class/project-tag
                     :block/uuid class-uuid
                     :block/title "Project Tag"}]
                   (map #(select-keys % [:db/id :db/ident :block/uuid :block/title]) title-matches))
                "Existing class choices keep their identity so they are not recreated")
            (is (= [{:db/id 1
                     :db/ident :user.class/project-tag
                     :block/uuid class-uuid
                     :block/title "Project Tag"
                     :alias {:db/id 2
                             :block/uuid alias-uuid
                             :block/title "Alias Only"}}]
                   (map #(select-keys % [:db/id :db/ident :block/uuid :block/title :alias]) alias-matches))
                "Matching a tag alias chooses the source tag, not the alias page"))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-all-classes original-<get-all-classes)
                       (set! state/<invoke-db-worker original-<invoke-db-worker)
                       (reset! state/*db-worker previous-worker)
                       (done)))))))

(deftest get-matched-classes-includes-page-class-for-blocks
  (async done
    (let [page-class {:db/id 3
                      :db/ident :logseq.class/Page
                      :block/title "Page"}
          original-<get-all-classes db-async/<get-all-classes]
      (state/set-state! :editor/block {:block/uuid (random-uuid)
                                       :block/title "Editing block"})
      (set! db-async/<get-all-classes
            (fn [_repo opts]
              (p/resolved (if (false? (:except-private-tags? opts))
                            [page-class]
                            []))))
      (-> (p/let [matches (editor/get-matched-classes "Page")]
            (is (= [page-class]
                   (map #(select-keys % [:db/id :db/ident :block/title]) matches))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-all-classes original-<get-all-classes)
                       (state/set-state! :editor/block nil)
                       (done)))))))

(deftest page-search-includes-public-built-ins
  (async done
    (let [matched-pages (atom nil)
          search-options (atom nil)
          task {:db/id 1
                :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                :block/title "Task"
                :logseq.property/built-in? true}
          original-<get-block db-async/<get-block
          original-block-search search/block-search]
      (set! db-async/<get-block (fn [& _args] (p/resolved nil)))
      (set! search/block-search
            (fn [_repo _query options]
              (reset! search-options options)
              (p/resolved [task])))
      (-> (#'editor-component/search-pages "Ta" false #(reset! matched-pages %) (fn [_]))
          (p/then
           (fn []
             (is (true? (:built-in? @search-options))
                 "Page reference search should request the same public built-ins as Cmd+K")
             (is (some #(= "Task" (:block/title %)) @matched-pages))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (set! db-async/<get-block original-<get-block)
             (set! search/block-search original-block-search)
             (done)))))))

(deftest tag-search-does-not-convert-class-aliases
  (async done
    (let [matched-pages (atom nil)
          original-<get-block db-async/<get-block
          original-<get-all-classes db-async/<get-all-classes
          original-<invoke-db-worker state/<invoke-db-worker
          previous-worker @state/*db-worker]
      (set! state/<invoke-db-worker (fn [& _args] (p/resolved nil)))
      (reset! state/*db-worker (fn [& _args] (p/resolved nil)))
      (create-tag-with-alias!)
      (set! db-async/<get-block (fn [_repo _title _opts]
                                  (let [test-db (conn/get-db test-helper/test-db)
                                        alias (ldb/get-page test-db "Alias Only")]
                                    (p/resolved (assoc alias :block/alias-source-page-class? true)))))
      (set! db-async/<get-all-classes
            (fn [_repo _opts]
              (let [test-db (conn/get-db test-helper/test-db)
                    alias (ldb/get-case-page test-db "Alias Only")
                    class (assoc (select-keys (ldb/get-case-page test-db "Project Tag")
                                              [:db/id :block/uuid :block/title])
                                 :block/alias #{(select-keys alias [:db/id :block/uuid :block/title])})]
                (p/resolved [class]))))
      (-> (#'editor-component/search-pages "Alias Only" true #(reset! matched-pages %) (fn [_]))
          (p/then
           (fn []
             (is (some #(or (= "Alias Only" (:block/title %))
                            (= "Alias Only" (get-in % [:alias :block/title])))
                       @matched-pages)
                 "The alias is still selectable from tag completion")
             (is (some #(= "Project Tag" (:block/title %)) @matched-pages)
                 "Choosing the alias completes to the source tag")
             (is (not-any? :convert-page-to-tag? @matched-pages)
                 "A class alias must not show a redundant Convert action")))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-block original-<get-block)
                       (set! db-async/<get-all-classes original-<get-all-classes)
                       (set! state/<invoke-db-worker original-<invoke-db-worker)
	                       (reset! state/*db-worker previous-worker)
	                       (done)))))))

(deftest get-matched-classes-deduplicates-before-limit
  (async done
    (let [classes [{:db/id 1
                    :block/title "A"
                    :block/alias (mapv (fn [i]
                                       {:db/id (+ 100 i)
                                        :block/title (str "ZZ " i)})
                                      (range 25))}
                   {:db/id 2
                    :block/title "Boring ZZZZZZZZZZZZZZZZ"}]
          original-<get-all-classes db-async/<get-all-classes]
      (set! db-async/<get-all-classes (fn [& _args] (p/resolved classes)))
      (-> (editor/get-matched-classes "ZZ")
          (p/then
           (fn [matches]
             (is (= [1 2] (map :db/id matches))
                 "One tag's aliases must not crowd another matching tag out of the results")))
          (p/finally
           (fn []
             (set! db-async/<get-all-classes original-<get-all-classes)
             (done)))))))

(deftest get-matched-classes-ignores-untitled-aliases
  (async done
    (let [class-uuid #uuid "11111111-1111-1111-1111-111111111111"
          alias-uuid #uuid "22222222-2222-2222-2222-222222222222"
          untitled-alias {:db/id 2}
          titled-class {:db/id 2
                        :block/uuid alias-uuid
                        :block/title "ET"
                        :db/ident :user.class/ET}
          source-class {:db/id 1
                        :block/uuid class-uuid
                        :block/title "Example Tag"
                        :db/ident :user.class/ExampleTag
                        :block/alias [untitled-alias]}
          original-<get-all-classes db-async/<get-all-classes]
      (set! db-async/<get-all-classes
            (fn [_repo _opts]
              (p/resolved [source-class titled-class])))
      (-> (p/let [alias-matches (editor/get-matched-classes "ET")]
            (is (some #(= {:db/id 2 :block/title "ET"}
                          (select-keys % [:db/id :block/title]))
                      alias-matches)
                "Untitled nested aliases must not hide a titled class with the same id"))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-all-classes original-<get-all-classes)
                       (done)))))))

(deftest tag-search-does-not-prepend-new-tag-for-matched-page-class
  (async done
    (let [matched-pages (atom nil)
          page-class {:db/id 3
                      :db/ident :logseq.class/Page
                      :block/uuid #uuid "00000002-1484-3403-2900-000000000000"
                      :block/title "Page"}
          original-<get-block db-async/<get-block
          original-<get-all-classes db-async/<get-all-classes]
      (state/set-state! :editor/block {:block/uuid (random-uuid)
                                       :block/title "Editing block"})
      (set! db-async/<get-block (fn [& _args] (p/resolved nil)))
      (set! db-async/<get-all-classes
            (fn [_repo opts]
              (p/resolved (if (false? (:except-private-tags? opts))
                            [page-class]
                            []))))
      (-> (#'editor-component/search-pages "Page" true #(reset! matched-pages %) (fn [_]))
          (p/then
           (fn []
             (is (= ["Page"]
                    (map :block/title @matched-pages))
                 "An exact built-in Page class match should be chosen before creating a new tag.")
             (is (= [:logseq.class/Page]
                    (map :db/ident @matched-pages)))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-block original-<get-block)
                       (set! db-async/<get-all-classes original-<get-all-classes)
                       (state/set-state! :editor/block nil)
                       (done)))))))

(deftest tag-search-does-not-offer-new-tag-while-class-search-is-pending
  (is (nil? (seq (#'editor-component/matched-pages-with-new-page nil true "Page" nil)))
      "Pending tag search should not show a create-new result before existing classes load.")
  (is (seq (#'editor-component/matched-pages-with-new-page [] true "Missing tag" nil))
      "Resolved empty tag search can still offer a create-new result."))

(defn- default-keyup-result
  [{:keys [value cursor-pos key code action is-processed?]
    :or {code "KeyA"
         is-processed? false}}]
  (let [pos (or cursor-pos (count value))
        input #js {:id "edit-block-test"
                   :value value}
        content (atom nil)
        cursor-pos' (atom nil)
        steps (atom [])]
    (with-redefs [state/get-editor-action (constantly action)
                  state/set-block-content-and-last-pos! (fn [_input-id value' pos']
                                                          (reset! content value')
                                                          (reset! cursor-pos' pos'))
                  state/set-editor-action-data! (constantly nil)
                  state/set-editor-last-pos! (fn [pos']
                                               (reset! cursor-pos' pos'))
                  state/clear-editor-action! (constantly nil)
                  util/get-selected-text (constantly "")
                  cursor/pos (constantly pos)
                  cursor/get-caret-pos (fn [_] {:pos @cursor-pos'})
                  cursor/move-cursor-to (fn [_ pos' & _]
                                          (reset! cursor-pos' pos'))
                  commands/handle-step (fn [step]
                                         (swap! steps conj step))]
      (#'editor/default-case-for-keyup-handler input pos key code is-processed?)
      {:content @content
       :cursor-pos @cursor-pos'
       :steps @steps})))

(deftest default-keyup-handler-normalizes-fullwidth-page-ref-input
  (doseq [[value cursor-pos expected-content expected-pos]
          [["【【" 2 "[[]]" 2]
           ["【【】" 3 "[[]]" 2]
           ["【】【】" 4 "[[]]" 2]
           ["【【】】" 2 "[[]]" 2]
           ;; cursor=1: IME may place cursor early; full pattern must still match
           ["【【】】" 1 "[[]]" 2]
           ["abc【【】】def" 5 "abc[[]]def" 5]
           ["abc【】【】def" 7 "abc[[]]def" 5]]]
    (is (= {:content expected-content
            :cursor-pos expected-pos
            :steps [[:editor/search-page]]}
           (default-keyup-result {:value value
                                  :cursor-pos cursor-pos
                                  :key "Process"
                                  :is-processed? true}))
        (str "Normalizes " value " at cursor " cursor-pos))))

(deftest default-keyup-handler-normalizes-hashtag-fullwidth-page-ref-input
  (is (= {:content "#[[]]"
          :cursor-pos 3
          :steps [[:editor/search-page-hashtag]]}
         (default-keyup-result {:value "#【】【】"
                                :cursor-pos 5
                                :key "Process"
                                :is-processed? true
                                :action :page-search-hashtag}))))

(deftest default-keyup-handler-ignores-non-page-ref-trigger-key
  (is (= {:content nil
          :cursor-pos nil
          :steps []}
         (default-keyup-result {:value "【【】】"
                                :cursor-pos 2
                                :key "a"}))))

(deftest keydown-not-matched-handler-wraps-selected-text-with-single-dollar
  (let [content (atom nil)
        cursor-pos (atom nil)
        selection-range (atom nil)
        input #js {:id "edit-block-test"
                   :value "inline math"
                   :setSelectionRange (fn [start end]
                                        (reset! selection-range [start end]))}
        event #js {:key "$"
                   :ctrlKey false
                   :metaKey false}
        selected "math"]
    (with-redefs [state/get-edit-input-id (constantly "edit-block-test")
                  state/get-input (constantly input)
                  state/get-editor-action (constantly nil)
                  state/set-state! (constantly nil)
                  state/set-block-content-and-last-pos! (fn [_input-id value' pos']
                                                          (reset! content value')
                                                          (reset! cursor-pos pos'))
                  gdom/getElement (constantly input)
                  util/get-selected-text (constantly selected)
                  util/stop (constantly nil)
                  cursor/pos (constantly 7)
                  cursor/move-cursor-to (fn [_ pos' & _]
                                          (reset! cursor-pos pos'))]
      ((editor/keydown-not-matched-handler :markdown) event nil)
      (is (= "inline $math$" @content))
      (is (= 8 @cursor-pos))
      (is (= [8 12] @selection-range)))))

(defn- keydown-dollar-without-selection-result
  [{:keys [value cursor-pos]}]
  (let [content (atom nil)
        cursor-pos' (atom nil)
        input #js {:id "edit-block-test"
                   :value value}
        event #js {:key "$"
                   :ctrlKey false
                   :metaKey false}]
    (with-redefs [state/get-edit-input-id (constantly "edit-block-test")
                  state/get-input (constantly input)
                  state/get-editor-action (constantly nil)
                  state/set-state! (constantly nil)
                  state/set-block-content-and-last-pos! (fn [_input-id value' pos']
                                                          (reset! content value')
                                                          (reset! cursor-pos' pos'))
                  gdom/getElement (constantly input)
                  util/get-selected-text (constantly "")
                  util/stop (constantly nil)
                  cursor/pos (constantly cursor-pos)
                  cursor/move-cursor-to (fn [_ pos' & _]
                                          (reset! cursor-pos' pos'))]
      ((editor/keydown-not-matched-handler :markdown) event nil)
      {:content @content
       :cursor-pos @cursor-pos'})))

(deftest keydown-not-matched-handler-expands-dollar-delimiters-without-selection
  (is (= {:content "inline $$"
          :cursor-pos 8}
         (keydown-dollar-without-selection-result {:value "inline "
                                                   :cursor-pos 7})))
  (is (= {:content "inline $$$$"
          :cursor-pos 9}
         (keydown-dollar-without-selection-result {:value "inline $$"
                                                   :cursor-pos 8}))))

(deftest keydown-not-matched-handler-steps-over-closing-dollar
  (testing "$x|$ steps over the closing $"
    (is (= {:content nil
            :cursor-pos 3}
           (keydown-dollar-without-selection-result {:value "$x$"
                                                     :cursor-pos 2}))))
  (testing "$$x|$$ steps over the first closing $"
    (is (= {:content nil
            :cursor-pos 4}
           (keydown-dollar-without-selection-result {:value "$$x$$"
                                                     :cursor-pos 3}))))
  (testing "$$x$|$ steps over the last closing $ of display math"
    (is (= {:content nil
            :cursor-pos 5}
           (keydown-dollar-without-selection-result {:value "$$x$$"
                                                     :cursor-pos 4}))))
  (testing "display math with spaces and newlines closes the same way"
    (is (= {:content nil
            :cursor-pos 11}
           (keydown-dollar-without-selection-result {:value "$$\na + b\n$$"
                                                     :cursor-pos 10}))))
  (testing "$|$ after a closed display block still expands to $$|$$"
    (is (= {:content "$$a$$ and $$$$"
            :cursor-pos 12}
           (keydown-dollar-without-selection-result {:value "$$a$$ and $$"
                                                     :cursor-pos 11}))))
  (testing "single dollars such as prices don't count as display delimiters"
    (is (= {:content "costs $5, $$$$"
            :cursor-pos 12}
           (keydown-dollar-without-selection-result {:value "costs $5, $$"
                                                     :cursor-pos 11}))))
  (testing "dollars in inline code do not affect display math closing"
    (is (= {:content nil
            :cursor-pos 16}
           (keydown-dollar-without-selection-result {:value "Code `$$`; $$y$$"
                                                     :cursor-pos 15})))))

(defn- keydown-backtick-autopaired?
  [event]
  (let [autopaired? (atom false)
        input #js {:id "edit-block-test"
                   :value ""}]
    (with-redefs [state/get-edit-input-id (constantly "edit-block-test")
                  state/get-input (constantly input)
                  state/get-editor-action (constantly nil)
                  state/set-state! (constantly nil)
                  util/get-selected-text (constantly "")
                  util/stop (constantly nil)
                  cursor/pos (constantly 0)
                  editor-autopair/autopair (fn [& _] (reset! autopaired? true))]
      ((editor/keydown-not-matched-handler :markdown) event nil)
      @autopaired?)))

(deftest keydown-not-matched-handler-skips-autopair-during-composition
  (is (keydown-backtick-autopaired? #js {:key "`"
                                         :isComposing false}))
  (is (not (keydown-backtick-autopaired? #js {:key "`"
                                              :isComposing true
                                              :keyCode 229}))))

(defn- delete-block-at-zero-pos-result
  [block & {:keys [left-sibling]}]
  (let [deleted? (atom false)
        stopped? (atom false)
        input #js {:value ""}
        originals [state/get-input cursor/pos util/stop state/get-current-repo
                   state/get-edit-block db-async/<get-block-sibling
                   editor/get-state editor/delete-block-inner!
                   util/get-prev-block-non-collapsed-non-embed]
        restore! (fn []
                   (set! state/get-input (nth originals 0))
                   (set! cursor/pos (nth originals 1))
                   (set! util/stop (nth originals 2))
                   (set! state/get-current-repo (nth originals 3))
                   (set! state/get-edit-block (nth originals 4))
                   (set! db-async/<get-block-sibling (nth originals 5))
                   (set! editor/get-state (nth originals 6))
                   (set! editor/delete-block-inner! (nth originals 7))
                   (set! util/get-prev-block-non-collapsed-non-embed (nth originals 8)))]
    (set! state/get-input (constantly input))
    (set! cursor/pos (constantly 0))
    (set! util/stop (fn [_] (reset! stopped? true)))
    (set! state/get-current-repo (constantly test-helper/test-db))
    (set! state/get-edit-block (constantly block))
    (set! db-async/<get-block-sibling (fn [& _] (p/resolved left-sibling)))
    (set! editor/get-state (constantly {:config {}}))
    (set! editor/delete-block-inner! (fn [_ _] (reset! deleted? true)))
    (set! util/get-prev-block-non-collapsed-non-embed (constantly nil))
    (-> (#'editor/delete-block-when-zero-pos! nil)
        (p/then (fn []
                  {:deleted? @deleted?
                   :stopped? @stopped?}))
        (p/finally restore!))))

(deftest delete-block-when-zero-pos-keeps-asset-block-test
  (async done
    (-> (p/let [result (delete-block-at-zero-pos-result
                        {:db/id 1
                         :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                         :block/title ""
                         :block/page {:db/id 10}
                         :logseq.property.asset/type "png"})]
          (is (= {:deleted? false :stopped? true} result)))
        (p/finally done))))

(deftest delete-block-when-zero-pos-keeps-comments-block-test
  (async done
    (-> (p/let [result (delete-block-at-zero-pos-result
                        {:db/id 1
                         :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                         :block/title ""
                         :block/page {:db/id 10}
                         :block/tags [{:db/ident :logseq.class/Comments}]})]
          (is (= {:deleted? false :stopped? true} result)))
        (p/finally done))))

(deftest delete-block-when-zero-pos-keeps-regular-empty-block-behavior-test
  (async done
    (-> (p/let [result (delete-block-at-zero-pos-result
                        {:db/id 1
                         :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                         :block/title ""
                         :block/page {:db/id 10}})]
          (is (= {:deleted? true :stopped? true} result)))
        (p/finally done))))

(deftest first-empty-journal-block-backspace-does-not-edit-the-journal-title-test
  (async done
    (let [journal {:db/id 10
                   :block/uuid #uuid "00000000-0000-0000-0000-000000000010"
                   :block/name "aug 20th, 2026"
                   :block/title "Aug 20th, 2026"
                   :block/tags [{:db/ident :logseq.class/Journal}]}
          previous {:db/id 1
                    :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                    :block/title "previous"
                    :block/parent journal
                    :block/page journal}
          empty-block {:db/id 2
                       :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                       :block/title ""
                       :block/parent journal
                       :block/page journal}]
      (-> (p/let [first-result (delete-block-at-zero-pos-result empty-block)
                  later-result (delete-block-at-zero-pos-result
                                empty-block :left-sibling previous)]
            (is (= {:deleted? false :stopped? true} first-result)
                "Backspace must not move editing from the first empty block to a journal title.")
            (is (= {:deleted? true :stopped? true} later-result)
                "Backspace must preserve normal joins when a journal block has a previous block."))
          (p/finally done)))))

(deftest delete-block-when-zero-pos-keeps-the-keydown-editor-state-test
  (async done
    (let [block {:db/id 1
                 :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                 :block/title ""
                 :block/page {:db/id 10}}
          next-block {:db/id 2
                      :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                      :block/title ""
                      :block/page {:db/id 10}}
          editor-state {:block-id (:block/uuid block)
                        :current-block block
                        :config {}}
          next-editor-state {:block-id (:block/uuid next-block)
                             :current-block next-block
                             :config {}}
          *block (atom block)
          *editor-state (atom editor-state)
          *resolve-sibling (atom nil)
          sibling-promise (js/Promise. #(reset! *resolve-sibling %))
          *deleted-editor-state (atom nil)]
      (-> (p/with-redefs [state/get-input (constantly #js {:value ""})
                          cursor/pos (constantly 0)
                          util/stop (constantly nil)
                          state/get-current-repo (constantly test-helper/test-db)
                          state/get-edit-block #(deref *block)
                          editor/get-state #(deref *editor-state)
                          util/get-prev-block-non-collapsed-non-embed (constantly nil)
                          db-async/<get-block-sibling
                          (fn [& _] sibling-promise)
                          editor/delete-block-inner!
                          (fn [_repo state]
                            (reset! *deleted-editor-state state))]
            (let [result (#'editor/delete-block-when-zero-pos! nil)]
              (reset! *block next-block)
              (reset! *editor-state next-editor-state)
              (@*resolve-sibling nil)
              result))
          (p/then (fn []
                    (is (= editor-state @*deleted-editor-state)
                        "Delete must use the editor state captured by its keydown.")))
          (p/finally done)))))

(def ^:private real-get-edit-block
  ;; taken at load, before any test stubs it
  state/get-edit-block)

(deftest backspace-join-is-pending-during-its-sibling-lookup-test
  ;; A move pressed while Backspace looks up the previous block must wait:
  ;; the edit state still names the block about to be joined
  (async done
    (let [block {:db/id 1
                 :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                 :block/title ""
                 :block/page {:db/id 10}}
          *resolve-sibling (atom nil)
          sibling-promise (js/Promise. #(reset! *resolve-sibling %))
          *move-waited (atom :not-settled)
          originals [state/get-input cursor/pos util/stop state/get-current-repo
                     state/get-edit-block db-async/<get-block-sibling
                     editor/get-state editor/delete-block-inner!
                     util/get-prev-block-non-collapsed-non-embed]
          restore! (fn []
                     (set! state/get-input (nth originals 0))
                     (set! cursor/pos (nth originals 1))
                     (set! util/stop (nth originals 2))
                     (set! state/get-current-repo (nth originals 3))
                     ;; an earlier async test may not have put it back yet
                     (set! state/get-edit-block real-get-edit-block)
                     (set! db-async/<get-block-sibling (nth originals 5))
                     (set! editor/get-state (nth originals 6))
                     (set! editor/delete-block-inner! (nth originals 7))
                     (set! util/get-prev-block-non-collapsed-non-embed (nth originals 8)))]
      (set! state/get-input (constantly #js {:value ""}))
      (set! cursor/pos (constantly 0))
      (set! util/stop (constantly nil))
      (set! state/get-current-repo (constantly test-helper/test-db))
      (set! state/get-edit-block (constantly block))
      (set! db-async/<get-block-sibling (fn [& _] sibling-promise))
      (set! editor/get-state (constantly {:config {}}))
      (set! editor/delete-block-inner! (fn [_repo _state] nil))
      (set! util/get-prev-block-non-collapsed-non-embed (constantly nil))
      (let [result (#'editor/delete-block-when-zero-pos! nil)]
        (p/then (editor/<pending-block-delete) (fn [_] (reset! *move-waited :settled)))
        (-> (p/do!
             ;; let every ready callback run: the lookup alone holds it back
             (p/resolved nil)
             (p/resolved nil)
             (is (= :not-settled @*move-waited)
                 "the join counts as running while its lookup is running")
             (@*resolve-sibling nil)
             result
             (p/delay 0)
             (is (= :settled @*move-waited) "and ends with it"))
            (p/catch (fn [e] (is false (str e))))
            (p/finally (fn [] (restore!) (done))))))))

(deftest editor-delete-guards-nil-input-test
  (testing "stale editing state without a textarea is a no-op"
    (let [deleted (atom [])]
      (with-redefs [state/editing? (constantly true)
                    state/get-input (constantly nil)
                    state/get-edit-block (constantly {:block/uuid (random-uuid)
                                                      :block/title ""})
                    util/stop (constantly nil)
                    editor/delete-and-update (fn [& args]
                                               (swap! deleted conj args))]
        (editor/editor-delete #js {})
        (editor/keydown-delete-handler #js {})
        (is (empty? @deleted)
            "Delete must not mutate content when the edit textarea is gone"))))

  (testing "Delete in a real editor still deletes the next character"
    (let [input #js {:value "abc"
                     :selectionStart 1
                     :selectionEnd 1}
          deleted (atom nil)]
      (with-redefs [state/editing? (constantly true)
                    state/get-input (constantly input)
                    state/get-edit-block (constantly {:block/uuid (random-uuid)
                                                      :block/title "abc"})
                    util/stop (constantly nil)
                    editor/delete-and-update (fn [in start end]
                                               (reset! deleted [in start end]))]
        (editor/editor-delete #js {})
        (is (= [input 1 2] @deleted)
            "Delete in an open editor still removes the character after the cursor"))))

  (testing "Delete with a selection still deletes the selected range"
    (let [input #js {:value "abc"
                     :selectionStart 0
                     :selectionEnd 2}
          deleted (atom nil)]
      (with-redefs [state/editing? (constantly true)
                    state/get-input (constantly input)
                    state/get-edit-block (constantly {:block/uuid (random-uuid)
                                                      :block/title "abc"})
                    util/stop (constantly nil)
                    editor/delete-and-update (fn [in start end]
                                               (reset! deleted [in start end]))]
        (editor/editor-delete #js {})
        (is (= [input 0 2] @deleted)
            "Delete with a selection still removes the selected text")))))

(deftest repeated-backspace-does-not-restore-erased-current-title-test
  (let [current {:db/id 2
                 :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                 :block/title "Foo"
                 :block/raw-title "Foo"
                 :block/parent {:db/id 10}}
        previous {:db/id 1
                  :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                  :block/title ""
                  :block/parent {:db/id 20}}
        tx-meta (atom nil)
        edited (atom nil)]
    (with-redefs [db-transact/apply-outliner-ops (fn [_ _ opts]
                                                    (reset! tx-meta opts))
                  frontend-outliner-op/move-blocks! (fn [& _] :move)
                  editor/delete-block-aux! (fn [& _] :delete)
                  editor/edit-block! (fn [block pos opts]
                                       (reset! edited [block pos opts]))]
      (#'editor/delete-block-with-previous!
       {:block current
        :current-block current
        :prev-block previous
        :new-content ""
        :input-empty? true
        :delete-concat? false})
      ((:editor/edit-block-fn @tx-meta) [])
      (is (= [(assoc current :block/title "" :block/raw-title "")
              0
              {:save-code-editor? false
               :save-current-block? false
               :skip-load? true}]
             @edited)
          "Deleting an empty predecessor must not restore the erased mounted title."))))

(deftest library-enter-inserts-sibling-for-page-blocks-test
  (let [library-page {:db/id 10
                      :block/title "Library"
                      :logseq.property/built-in? true
                      :block/children [{:db/id 1}]}
        library-page-block {:db/id 1
                            :block/title "Library Parent"
                            :block/children [{:db/id 2 :block/title "nested"}]}
        tagged-page-block (assoc library-page-block
                                 :block/tags [{:db/ident :logseq.class/Page}])]
    (is (true? (#'editor/insert-as-sibling? {:library? true} library-page-block nil))
        "Enter on a Library page block creates a sibling even after tags are retracted")
    (is (true? (#'editor/insert-as-sibling? {:library? true} tagged-page-block nil))
        "Enter on a tagged Library page block still creates a sibling")
    (is (true? (#'editor/insert-as-sibling? {:library? true} library-page-block false))
        "Library page blocks stay siblings even when the caller passes sibling? false")
    (is (false? (#'editor/insert-as-sibling? {:library? true} library-page nil))
        "Inserting against the Library page itself still nests a child")
    (is (false? (#'editor/insert-as-sibling? {} library-page-block nil))
        "Outside Library, an expanded block with children still nests")))

(deftest insert-block-saves-current-block-before-switching-editor-test
  (let [current-id #uuid "11111111-1111-1111-1111-111111111111"
        next-id #uuid "22222222-2222-2222-2222-222222222222"
        editing-block (atom {:db/id 1
                             :block/uuid current-id
                             :block/title "Performance row 2"})
        current-block {:db/id 1
                       :block/uuid current-id
                       :block/title "Performance"
                       :block/raw-title "Performance"
                       :block/page {:db/id 10}}
        next-block {:block/uuid next-id
                    :block/title "row 2"}
        calls (atom [])
        edit-block-f (fn [_rows]
                       (reset! editing-block next-block))]
    (with-redefs [state/editor-in-composition? (constantly false)
                    state/get-editor-action (constantly nil)
                    state/get-current-repo (constantly "test")
                    state/get-editor-args (constantly [nil nil {}])
                    state/get-edit-block #(deref editing-block)
                    state/get-edit-input-id (constantly "edit-block-test")
                    gdom/getElement (constantly #js {:value "row 2"})
                    editor/wrap-parse-block identity
                    frontend-outliner-op/save-block! (fn [& _]
                                                       (swap! calls conj :save-block))
                    frontend-outliner-op/insert-blocks! (fn [& _]
                                                          (swap! calls conj :insert-blocks))
                    db-transact/apply-outliner-ops (fn [_ ops opts]
                                                     (swap! calls conj [:apply ops opts])
                                                     :tx)]
        (editor/outliner-insert-block!
         {:editor/edit-block-fn edit-block-f}
         current-block
         next-block
         {:sibling? true :keep-uuid? true :outliner-op :create-view})
        (is (= [:save-block
                :insert-blocks
                [:apply
                 []
                 {:outliner-op :insert-blocks
                  :source-outliner-op :create-view
                  :ui/page-id 10
                  :editor/edit-block-fn edit-block-f}]]
               @calls)
            "Insert metadata and operations must use one transaction."))))

(deftest create-view-insert-skips-pending-editor-save-test
  (let [current-id #uuid "11111111-1111-1111-1111-111111111111"
        next-id #uuid "22222222-2222-2222-2222-222222222222"
        page-block {:db/id 1
                    :block/uuid current-id
                    :block/title "Slash Test"
                    :block/page {:db/id 10}}
        view-block {:block/uuid next-id
                    :block/title "Unlinked references"}
        calls (atom [])]
    (with-redefs [state/editor-in-composition? (constantly false)
                  state/get-editor-action (constantly nil)
                  state/get-current-repo (constantly "test")
                  state/get-editor-args (constantly [nil nil {}])
                  state/get-edit-block (constantly (assoc page-block :block/title "Slash Test/x"))
                  state/get-edit-input-id (constantly "edit-block-test")
                  gdom/getElement (constantly #js {:value "Slash Test/x"})
                  editor/wrap-parse-block identity
                  frontend-outliner-op/save-block! (fn [& _]
                                                     (swap! calls conj :save-block))
                  frontend-outliner-op/insert-blocks! (fn [& _]
                                                        (swap! calls conj :insert-blocks))
                  db-transact/apply-outliner-ops (fn [_ ops opts]
                                                   (swap! calls conj [:apply ops opts])
                                                   :tx)]
      (editor/outliner-insert-block!
       {:edit-block? false}
       page-block
       view-block
       {:sibling? true
        :keep-uuid? true
        :outliner-op :create-view
        :skip-save-current-block? true})
      (is (= [:insert-blocks
              [:apply
               []
               {:outliner-op :insert-blocks
                :source-outliner-op :create-view
                :ui/page-id 10}]]
             @calls)
          "Auto view inserts must not carry a refused page-title save."))))

(deftest split-current-block-keeps-rendered-title-in-sync-test
  (let [block {:block/title "Performance row 2"
               :block/raw-title "Performance row 2"}]
    (is (= {:block/title "Performance"
            :block/raw-title "Performance"}
           (#'editor/current-block-with-title block "Performance")))))

(deftest split-block-hydrates-current-children-before-choosing-placement-test
  (let [child {:db/id 2 :block/title "child"}
        parent (#'editor/block-with-worker-children
                {:db/id 1}
                {:block {:db/id 1} :children [child]})
        leaf (#'editor/block-with-worker-children
              {:db/id 3}
              {:block {:db/id 3} :children []})]
    (is (#'editor/block-map-has-children? parent))
    (is (not (#'editor/block-map-has-children? leaf)))))

(deftest enter-on-url-property-value-saves-and-exits-instead-of-inserting-test
  (let [url-block {:db/id 1
                   :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                   :block/title "https://example.com/path"
                   :logseq.property/created-from-property {:logseq.property/type :url}}
        target #js {:value "https://example.com/path"
                    :selectionStart 19}
        calls (atom [])
        event #js {:target target
                   :preventDefault (fn []
                                     (swap! calls conj :prevent-default))}]
    (with-redefs [editor/get-state (constantly {:block url-block
                                                :config {:id (str (:block/uuid url-block))}
                                                :node target
                                                :value "https://example.com/path"
                                                :pos 19})
                  editor/inside-of-editor-block (constantly true)
                  editor/pending-new-block? (constantly false)
                  state/doc-mode-enter-for-new-line? (constantly false)
                  editor/inside-of-single-block (constantly false)
                  editor/escape-editing (fn [& _args]
                                          (swap! calls conj :escape-editing))
                  editor/keydown-new-block (fn [_state]
                                             (swap! calls conj :new-block))
                  editor/insert-new-block! (fn [& _args]
                                             (swap! calls conj :insert-new-block))]
      (editor/keydown-new-block-handler event)
      (is (= [:prevent-default :escape-editing] @calls)
          "Enter on a URL property value must save and exit without creating a child or sibling."))))

(deftest enter-on-multiple-url-property-value-allows-siblings-only-test
  (doseq [zoomed? [false true]]
    (let [block-uuid (random-uuid)
          url-block {:block/uuid block-uuid
                     :logseq.property/created-from-property
                     {:logseq.property/type :url
                      :db/cardinality :db.cardinality/many}}
          target #js {:value "https://example.com" :selectionStart 19}
          calls (atom [])]
      (with-redefs [editor/get-state
                    (constantly {:block url-block
                                 :config {:id (str (if zoomed? block-uuid (random-uuid)))}
                                 :node target})
                    editor/inside-of-editor-block (constantly true)
                    editor/pending-new-block? (constantly false)
                    state/doc-mode-enter-for-new-line? (constantly false)
                    editor/inside-of-single-block (constantly false)
                    editor/escape-editing #(swap! calls conj :escape)
                    editor/keydown-new-block (fn [_] (swap! calls conj :insert))]
        (editor/keydown-new-block-handler
         #js {:target target :preventDefault (fn [])})
        (is (= [(if zoomed? :escape :insert)] @calls))))))

(deftest insert-new-block-aux-does-not-split-url-property-value-test
  (async done
    (let [url "https://example.com/path"
          url-block {:db/id 1
                     :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                     :block/title url
                     :logseq.property/created-from-property {:logseq.property/type :url}}
          calls (atom [])]
      (-> (p/with-redefs [editor/escape-editing (fn [& _args]
                                                  (swap! calls conj :escape-editing))
                          editor/outliner-insert-block!
                          (fn [& _args]
                            (swap! calls conj :insert)
                            (p/resolved nil))
                          db-async/<get-block-with-children
                          (fn [& _]
                            (swap! calls conj :load-children)
                            (p/resolved {:block url-block :children []}))]
            (editor/insert-new-block-aux! {:id (str (:block/uuid url-block))} url-block url))
          (p/then
           (fn [result]
             (is (= [:escape-editing] @calls)
                 "Enter must not save a truncated title or insert around a URL value")
             (is (= [nil nil nil] result))
             (done)))
          (p/catch (fn [error]
                     (is false (str error))
                     (done)))))))

(deftest enter-ends-when-its-insert-succeeds-without-the-editor-callback-test
  ;; The insert's transaction skips the editor callback when the route or
  ;; graph changed meanwhile; the Enter must still end, or Enter stays
  ;; blocked and moves wait for good
  (async done
    (let [block {:db/id 1
                 :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                 :block/title "abc"}
          prev-block (state/get-edit-block)
          prev-action (state/get-editor-action)]
      (-> (p/with-redefs [editor/insert-new-block-aux! (fn [& _] (p/resolved [nil nil nil]))
                          editor/clear-when-saved! (constantly nil)
                          util/get-selection-start (constantly 3)
                          util/get-selection-end (constantly 3)]
            (p/do!
             (editor/insert-new-block! {:block block :value "abc" :config {} :node #js {}}
                                       "abc" nil)
             (p/delay 0)
             (is (nil? (state/get-state :editor/pending-new-block))
                 "the Enter is no longer pending")
             (p/race [(p/then (editor/<pending-new-block) (constantly :settled))
                      (p/delay 200 :still-waiting)])))
          (p/then (fn [r] (is (= :settled r) "a move waiting on it goes ahead")))
          (p/catch (fn [e] (is false (str e))))
          (p/finally (fn []
                       (state/set-state! :editor/block prev-block)
                       (state/set-editor-action! prev-action)
                       (done)))))))

(deftest insert-new-block-skips-url-property-value-test
  (let [url-block {:db/id 1
                   :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                   :block/title "https://logseq.com"
                   :logseq.property/created-from-property {:logseq.property/type :url}}
        calls (atom [])]
    (with-redefs [editor/escape-editing (fn [& _args]
                                          (swap! calls conj :escape-editing))
                  editor/start-pending-new-block! (fn [& _args]
                                                    (swap! calls conj :pending))
                  editor/insert-new-block-aux! (fn [& _args]
                                                 (swap! calls conj :insert-aux)
                                                 (p/resolved [nil nil nil]))]
      (editor/insert-new-block! {:block url-block
                                 :value "https://logseq.com"
                                 :config {:id (str (:block/uuid url-block))}}
                                "https://logseq.com"
                                nil)
      (is (= [:escape-editing] @calls)
          "insert-new-block! must not create a next block from a URL value."))))

(deftest enter-on-default-value-block-saves-and-exits-instead-of-inserting-test
  (let [default-block {:db/id 10
                       :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                       :block/title "hello world"
                       :block/parent {:db/id 5
                                      :block/tags [:logseq.class/Property]
                                      :logseq.property/default-value {:db/id 10}}}
        target #js {:value "hello world"
                    :selectionStart 11}
        calls (atom [])
        event #js {:target target
                   :preventDefault (fn []
                                     (swap! calls conj :prevent-default))}]
    (with-redefs [editor/get-state (constantly {:block default-block
                                                :config {:id (str (:block/uuid default-block))}
                                                :node target
                                                :value "hello world"
                                                :pos 11})
                  editor/inside-of-editor-block (constantly true)
                  editor/pending-new-block? (constantly false)
                  state/doc-mode-enter-for-new-line? (constantly false)
                  editor/inside-of-single-block (constantly false)
                  editor/escape-editing (fn [& _args]
                                          (swap! calls conj :escape-editing))
                  editor/keydown-new-block (fn [_state]
                                             (swap! calls conj :new-block))
                  editor/insert-new-block! (fn [& _args]
                                             (swap! calls conj :insert-new-block))]
      (editor/keydown-new-block-handler event)
      (is (= [:prevent-default :escape-editing] @calls)
          "Enter on a default-value block must save and exit without creating a child."))))

(deftest loaded-block-builds-master-compatible-focus
  (let [previous {:db/id 1
                  :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                  :block/title "before"}
        calls (atom [])]
    (with-redefs [state/get-edit-block (constantly nil)
                  editor/edit-block! (fn [block pos opts]
                                       (swap! calls conj [block pos opts]))]
      (let [{:keys [edit-block-f] :as edit} (#'editor/loaded-block-edit previous "" 7)]
        (is (= {:prev-block previous
                :new-content "before"
                :pos 6}
               (dissoc edit :edit-block-f)))
        (is (empty? @calls)
            "Backspace must not focus before the worker response refreshes the UI.")
        (edit-block-f)
        (is (= [[previous 6 {:custom-content "before"
                             :tail-len 0
                             :container-id 7
                             :save-code-editor? false
                             :save-current-block? false
                             :skip-load? true}]]
               @calls))))))

(deftest backspace-merge-focuses-after-the-delete-transaction-test
  (async done
    (let [block {:db/id 2
                 :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                 :block/title ""
                 :block/parent {:db/id 10}}
          previous {:db/id 1
                    :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                    :block/title "a"
                    :block/parent {:db/id 10}}
          calls (atom [])
          tx-meta (atom nil)
          edit-block-f (fn [] (swap! calls conj :edit))]
      (-> (p/with-redefs [mobile-util/mobile-focus-hidden-input (constantly nil)
                          db-transact/apply-outliner-ops (fn [_ _ opts]
                                                          (reset! tx-meta opts)
                                                          (swap! calls conj :transact))
                          frontend-outliner-op/move-blocks! (fn [& _]
                                                              (swap! calls conj :move))
                          editor/delete-block-aux! (fn [& _]
                                                     (swap! calls conj :delete))
                          editor/save-block-aux! (fn [& _]
                                                   (swap! calls conj :save))]
            (#'editor/delete-block-with-previous!
             {:block block
              :current-block block
              :prev-block previous
              :new-content "a"
              :edit-block-f edit-block-f
              :input-empty? false
              :delete-concat? false}))
          (p/then (fn []
                    (is (= [:delete :save :transact] @calls)
                        "Backspace must not focus the previous block before deletion is rendered.")
                    (is (fn? (:editor/edit-block-fn @tx-meta)))
                    (when-let [edit-f (:editor/edit-block-fn @tx-meta)]
                      (edit-f []))
                    (is (= [:delete :save :transact :edit] @calls))))
          (p/finally done)))))

(deftest empty-block-backspace-focuses-after-the-delete-transaction-test
  (let [block {:db/id 2
               :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
               :block/title ""
               :block/parent {:db/id 10}}
        calls (atom [])
        edit-block-f (fn [] (swap! calls conj :edit))
        delete-edit-f (atom nil)]
    (with-redefs [editor/delete-block-aux! (fn [_block edit-f]
                                             (reset! delete-edit-f edit-f)
                                             (swap! calls conj :delete))]
      (#'editor/delete-block-with-previous!
       {:block block
        :current-block block
        :edit-block-f edit-block-f
        :input-empty? true
        :delete-concat? false})
      (is (= [:delete] @calls)
          "Repeated Backspace must not target the parent while the child delete is pending.")
      (is (fn? @delete-edit-f))
      (@delete-edit-f)
      (is (= [:delete :edit] @calls)))))

(deftest backspace-does-not-delete-a-block-that-owns-children-test
  (async done
    (let [page {:db/id 10
                :block/uuid #uuid "00000000-0000-0000-0000-000000000010"}
          child {:db/id 2
                 :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                 :block/title "b"
                 :block/parent {:db/id 1}}
          parent {:db/id 1
                  :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                  :block/title ""
                  :block/parent page}
          parent-with-children (assoc parent :children [child])
          delete-calls (atom [])]
      (-> (p/with-redefs [state/get-edit-content (constantly "")
                          util/get-prev-block-non-collapsed-non-embed (constantly nil)
                          db-async/<get-block-with-children
                          (fn [& _]
                            (p/resolved parent-with-children))
                          editor/<left-sibling-or-parent (fn [& _] (p/resolved page))
                          editor/delete-block-with-previous! (fn [args]
                                                               (swap! delete-calls conj args))]
            (editor/delete-block-inner!
             test-helper/test-db
             {:block parent
              :block-id (:block/uuid parent)
              :value ""
              :config {}
              :current-block parent
              :delete-concat? false}))
          (p/then (fn []
                    (is (empty? @delete-calls)
                        "Backspace on empty a must preserve a and its child b.")))
          (p/finally done)))))

(defn- boundary-merge-allowed
  [{:keys [source-children source-parent target-parent source-tags target-tags]}]
  (let [source {:db/id 2
                :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                :block/title "source"
                :block/parent {:db/id source-parent}
                :block/tags source-tags}
        target {:db/id 1
                :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                :block/title "target"
                :block/parent {:db/id target-parent}
                :block/tags target-tags}]
    (#'editor/boundary-merge-allowed? (assoc source :children source-children) target)))

(deftest boundary-delete-and-backspace-merge-contract-test
  (let [ordinary-child {:db/id 3
                          :block/uuid #uuid "33333333-3333-3333-3333-333333333333"
                          :block/title "child"
                          :block/parent {:db/id 2}}
          comments-area {:db/id 4
                         :block/uuid #uuid "44444444-4444-4444-4444-444444444444"
                         :block/title "Comments"
                         :block/parent {:db/id 2}
                         :block/tags [{:db/ident :logseq.class/Comments}]}
          cases [{:label "Backspace merges same-level blocks when the source owns ordinary children"
                  :delete-concat? false
                  :source-children [ordinary-child]
                  :source-parent 10
                  :target-parent 10
                  :expected true}
                 {:label "Backspace rejects a child-owning source merging into a deeper target"
                  :delete-concat? false
                 :source-children [ordinary-child]
                 :source-parent 10
                 :target-parent 20
                  :expected false}
                 {:label "Delete rejects a child-owning next block merging into a deeper target"
                  :delete-concat? true
                 :source-children [ordinary-child]
                 :source-parent 10
                 :target-parent 20
                  :expected false}
                 {:label "Delete allows a leaf next block merging into a deeper target"
                  :delete-concat? true
                  :source-children []
                  :source-parent 10
                  :target-parent 20
                  :expected true}
                 {:label "A source with a Comments child cannot merge across levels"
                  :delete-concat? false
                  :source-children [comments-area]
                  :source-parent 10
                  :target-parent 20
                  :expected false}
                 {:label "A Comments area cannot participate as the merge source"
                  :delete-concat? false
                  :source-children []
                  :source-parent 10
                  :target-parent 10
                  :source-tags [{:db/ident :logseq.class/Comments}]
                  :expected false}
                 {:label "A Comments area cannot participate as the merge target"
                  :delete-concat? false
                  :source-children []
                  :source-parent 10
                  :target-parent 10
                  :target-tags [{:db/ident :logseq.class/Comments}]
                  :expected false}
                 {:label "A direct Comment block cannot participate as the merge source"
                  :delete-concat? false
                  :source-children []
                  :source-parent 10
                  :target-parent 10
                  :source-tags [{:db/ident :logseq.class/Comment}]
                  :expected false}
                 {:label "A direct Comment block cannot participate as the merge target"
                  :delete-concat? true
                  :source-children []
                  :source-parent 10
                  :target-parent 10
                  :target-tags [{:db/ident :logseq.class/Comment}]
                  :expected false}]]
    (doseq [{:keys [label expected] :as test-case} cases]
      (is (= expected (boundary-merge-allowed test-case)) label))))

(deftest protected-comment-boundary-does-not-start-delete-work-test
  (let [comments-area {:db/id 1
                       :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                       :block/title "Comments"
                       :block/parent {:db/id 10}
                       :block/tags [{:db/ident :logseq.class/Comments}]}
        worker-calls (atom 0)
        sibling-calls (atom 0)]
    (with-redefs [state/get-edit-content (constantly "Comments")
                  db-async/<get-block-with-children
                  (fn [& _]
                    (swap! worker-calls inc)
                    (p/resolved comments-area))
                  editor/<left-sibling-or-parent
                  (fn [& _]
                    (swap! sibling-calls inc)
                    (p/resolved nil))]
      (is (nil? (editor/delete-block-inner!
                 test-helper/test-db
                 {:block comments-area
                  :block-id (:block/uuid comments-area)
                  :value "Comments"
                  :config {}
                  :current-block comments-area
                  :delete-concat? false})))
      (is (zero? @worker-calls))
      (is (zero? @sibling-calls)))))

(deftest backspace-at-the-start-does-not-delete-a-non-empty-block-that-owns-children-test
  (async done
    (let [page {:db/id 10
                :block/uuid #uuid "00000000-0000-0000-0000-000000000010"}
          child {:db/id 2
                 :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                 :block/title "b"
                 :block/parent {:db/id 1}}
          parent {:db/id 1
                  :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                  :block/title "a"
                  :block/parent page}
          parent-with-children (assoc parent :children [child])
          delete-calls (atom [])]
      (-> (p/with-redefs [state/get-edit-content (constantly "a")
                          util/get-prev-block-non-collapsed-non-embed (constantly nil)
                          db-async/<get-block-with-children
                          (fn [& _]
                            (p/resolved parent-with-children))
                          editor/<left-sibling-or-parent (fn [& _] (p/resolved page))
                          editor/delete-block-with-previous! (fn [args]
                                                               (swap! delete-calls conj args))]
            (editor/delete-block-inner!
             test-helper/test-db
             {:block parent
              :block-id (:block/uuid parent)
              :value "a"
              :config {}
              :current-block parent
              :delete-concat? false}))
          (p/then (fn []
                    (is (empty? @delete-calls)
                        "Backspace at the beginning of a must preserve a and its child b.")))
          (p/finally done)))))

(deftest cutting-selected-blocks-waits-for-the-structured-copy-test
  (async done
    (let [copy-finished (p/deferred)
          calls (atom [])
          selected-ids [#uuid "11111111-1111-1111-1111-111111111111"]]
      (-> (p/with-redefs [editor/copy-selection-blocks
                          (fn [& args]
                            (swap! calls conj [:copy-started args])
                            copy-finished)
                          editor/get-selected-blocks
                          (fn []
                            (swap! calls conj :selection-captured)
                            nil)
                          state/get-selection-block-ids
                          (constantly selected-ids)
                          state/set-block-op-type!
                          (fn [_]
                            (swap! calls conj :cut))]
            (let [cut-request (editor/cut-selection-blocks true)]
              (p/let [_ (p/delay 0)
                      _ (is (= [:selection-captured
                                [:copy-started
                                 [true :selected-ids selected-ids :op :cut]]]
                               @calls)
                            "Cut must not delete blocks while the structured copy is pending.")
                      _ (p/resolve! copy-finished nil)
                      _ cut-request]
                (is (= [:selection-captured
                        [:copy-started
                         [true :selected-ids selected-ids :op :cut]]
                        :cut]
                       @calls)))))
          (p/finally done)))))

(deftest copied-blocks-exclude-render-only-identity-fields-test
  (let [parent-uuid (random-uuid)
        block (#'editor/copied-block-canonical-attrs
               {:db/id 10
                :block/uuid (random-uuid)
                :block/title "child"
                :block/raw-title "child"
                :block/parent {:db/id 9 :block/uuid parent-uuid}
                :block/parent-id 9
                :block/parent-uuid parent-uuid
                :block/page-id 1
                :block/page-uuid (random-uuid)
                :block.temp/has-children? false})]
    (is (= #{:db/id :block/uuid :block/title :block/parent}
           (set (keys block))))
    (is (= parent-uuid (get-in block [:block/parent :block/uuid])))))

(defn- mock-ls-block
  [{:keys [blockid class-name inner]}]
  (let [class-name (or class-name "ls-block")
        classes (set (.split class-name " "))]
    #js {:className class-name
         :classList #js {:contains (fn [class] (contains? classes class))}
         :getAttribute (fn [attr]
                         (case attr
                           "blockid" blockid
                           "id" (when blockid (str "ls-block-" blockid))
                           "data-query" nil
                           "data-transclude" nil
                           nil))
         :querySelector (fn [_] inner)}))

(deftest selection-node-block-id-accepts-block-id-strings-test
  (let [value-uuid #uuid "11111111-1111-1111-1111-111111111111"
        inner (mock-ls-block {:blockid (str value-uuid)})]
    (is (= value-uuid (#'editor/selection-node-block-id inner)))
    (is (= value-uuid (#'editor/selection-node-block-id (str "ls-block-" value-uuid)))
        "Selection nodes may be \"ls-block-<uuid>\" id strings from get-selection-start-block-or-first")
    (is (= value-uuid (#'editor/selection-node-block-id (str value-uuid)))
        "Virtualized selection passes bare uuid strings for unmounted blocks")))

(deftest cut-selection-blocks-uses-inner-text-property-value-test
  (async done
    (let [value-uuid #uuid "11111111-1111-1111-1111-111111111111"
          value-block {:db/id 1
                       :block/uuid value-uuid
                       :block/title "value"}
          inner (mock-ls-block {:blockid (str value-uuid)})
          wrapper (mock-ls-block {:class-name "ls-block property-value-container"
                                  :inner inner})
          requested-ids (atom nil)
          deleted-uuids (atom nil)]
      (-> (p/with-redefs [editor/copy-selection-blocks
                          (fn [& _] (p/resolved nil))
                          editor/get-selected-blocks (constantly [wrapper])
                          state/get-selection-block-ids (constantly [value-uuid])
                          state/set-block-op-type! (fn [_])
                          db-async/<get-blocks
                          (fn [_repo ids _opts]
                            (reset! requested-ids ids)
                            (p/resolved [{:block value-block}]))
                          db-async/<get-block-with-children
                          (fn [_repo _id _opts]
                            (p/resolved {:block value-block :children []}))
                          editor/delete-blocks!
                          (fn [_repo uuids dom-blocks _mobile?]
                            (reset! deleted-uuids [uuids dom-blocks]))]
            (editor/cut-selection-blocks true))
          (p/then (fn [_]
                    (is (nil? @requested-ids)
                        "Cut sends the selection to the worker without reading it first.")
                    (is (= [[value-uuid] [inner]] @deleted-uuids)
                        "Cut must delete the inner text property-value block, not drop the wrapper.")))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally done)))))

(deftest selection-copy-ids-use-view-row-uuids-test
  (let [page-a #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        page-b #uuid "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        editor-ids [#uuid "cccccccc-cccc-cccc-cccc-cccccccccccc"]]
    (with-redefs [state/get-selection-block-ids (constantly editor-ids)]
      (is (= [page-a page-b]
             (#'editor/selection-copy-ids [page-a page-b] nil))
          "All pages rows are UUIDs; copy must use those instead of editor selection.")
      (is (= [page-a page-b]
             (#'editor/selection-copy-ids [{:block/uuid page-a} {:uuid page-b}] nil))
          "Toolbar rows wrapped as block maps still copy their UUIDs.")
      (is (= [page-a]
             (#'editor/selection-copy-ids nil [page-a]))
          ":selected-ids still work for cut and other callers.")
      (is (= editor-ids
             (#'editor/selection-copy-ids nil nil))
          "Editor selection is used when the toolbar has no selected-blocks."))))

(deftest top-level-blocks-include-pages-without-parent-test
  (let [page-a (random-uuid)
        page-b (random-uuid)
        summaries [{:db/id 1
                    :block/uuid page-a
                    :block/title "Sep 15th, 2026"}
                   {:db/id 2
                    :block/uuid page-b
                    :block/title "Apr 15th, 2027"}]]
    (is (= [page-a page-b]
           (mapv :block/uuid (block-handler/get-top-level-blocks summaries)))
        "Pages and journals have no :block/parent; copy still treats them as top-level.")))

(deftest compose-copied-blocks-contents-skips-empty-summaries-test
  (async done
         (-> (p/with-redefs [db-async/<get-block-summaries
                             (fn [_repo _ids]
                               (p/resolved []))]
               (#'editor/compose-copied-blocks-contents "repo" [(random-uuid)]))
             (p/then (fn [result]
                       (is (= [[] "" []] result))))
             (p/catch (fn [error]
                        (is false (str error))))
             (p/finally done))))

(deftest copy-selection-blocks-loads-summaries-for-view-uuids-test
  (async done
         (let [page-a #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
               page-b #uuid "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
               seen-ids (atom nil)]
           (-> (p/with-redefs [state/get-current-repo (constantly "test")
                               state/get-selection-block-ids (constantly [(random-uuid)])
                               db-subs/block-snapshot (constantly {:status :missing})
                               db-async/<get-block-summaries
                               (fn [_repo ids]
                                 (reset! seen-ids ids)
                                 (p/resolved []))]
                 (editor/copy-selection-blocks true :selected-blocks [page-a page-b]))
               (p/then (fn [_]
                         (is (= [page-a page-b] @seen-ids)
                             "Copy from All pages must load the selected page UUIDs.")))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally done)))))

(deftest move-to-prev-block-edit-fn-focuses-merged-asset-title-test
  (async done
    (let [asset-block {:db/id 1
                       :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                       :block/title ""
                       :logseq.property.asset/type "png"}
          sibling-dom #js {:getAttribute #({"blockid" (str (:block/uuid asset-block))
                                            "containerid" nil} %)}
          edit-calls (atom [])
          original-<get-block db-async/<get-block
          original-edit-block! editor/edit-block!]
      (set! db-async/<get-block
            (fn [_repo id _opts]
              (when (= id (:block/uuid asset-block))
                (p/resolved asset-block))))
      (set! editor/edit-block!
            (fn [block pos opts]
              (swap! edit-calls conj {:block block
                                      :pos pos
                                      :opts opts})))
      (-> (p/let [{:keys [new-content pos edit-block-f]} (#'editor/move-to-prev-block
                                                          test-helper/test-db
                                                          sibling-dom
                                                          "after")]
            (is (= "after" new-content))
            (is (= 0 pos))
            (edit-block-f)
            (is (= [{:block asset-block
                     :pos 0
                     :opts {:custom-content "after"
                            :tail-len 5
                            :container-id nil
                            :save-code-editor? false
                            :save-current-block? false
                            :skip-load? true}}]
                   @edit-calls)))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-block original-<get-block)
                       (set! editor/edit-block! original-edit-block!)
                       (done)))))))

(deftest move-to-prev-block-edit-fn-uses-loaded-sibling-entity-test
  (async done
    (let [sibling-block {:db/id 1
                         :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                         :block/title "before"}
          sibling-dom #js {:getAttribute #({"blockid" (str (:block/uuid sibling-block))
                                            "containerid" nil} %)}
          worker-lookups (atom [])
          edit-calls (atom [])
          original-<get-block db-async/<get-block
          original-get-edit-block state/get-edit-block
          original-edit-block! editor/edit-block!]
      (aset sibling-dom "__logseqBlock" sibling-block)
      (set! db-async/<get-block
            (fn [_repo id _opts]
              (swap! worker-lookups conj id)
              (when (= id (:block/uuid sibling-block))
                (p/resolved sibling-block))))
      (set! state/get-edit-block (constantly nil))
      (set! editor/edit-block!
            (fn [block pos opts]
              (swap! edit-calls conj {:block block
                                      :pos pos
                                      :opts opts})))
      (-> (p/let [{:keys [new-content pos edit-block-f]} (#'editor/move-to-prev-block
                                                          test-helper/test-db
                                                          sibling-dom
                                                          "after")]
            (is (= "beforeafter" new-content))
            (is (= 6 pos))
            (edit-block-f)
            (is (empty? @worker-lookups)
                "A mounted previous block must not be fetched from the worker again.")
            (is (= [{:block sibling-block
                     :pos 6
                     :opts {:custom-content "beforeafter"
                            :tail-len 5
                            :container-id nil
                            :save-code-editor? false
                            :save-current-block? false
                            :skip-load? true}}]
                   @edit-calls)))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! db-async/<get-block original-<get-block)
                       (set! state/get-edit-block original-get-edit-block)
                       (set! editor/edit-block! original-edit-block!)
                       (done)))))))

(deftest left-sibling-or-parent-uses-mounted-previous-sibling-test
  (async done
    (let [parent {:db/id 10}
          block {:db/id 2
                 :block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                 :block/parent parent}
          previous {:db/id 1
                    :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                    :block/parent parent}
          worker-lookups (atom 0)]
      (-> (p/with-redefs [db-async/<get-block-sibling
                          (fn [& _]
                            (swap! worker-lookups inc)
                            (p/resolved nil))]
            (p/let [result (#'editor/<left-sibling-or-parent
                             test-helper/test-db block previous)]
              (is (= previous result))
              (is (zero? @worker-lookups)
                  "A mounted direct sibling must satisfy tree navigation locally.")))
          (p/finally done)))))

(defn- handle-last-input-handler
  "Spied version of editor/handle-last-input"
  [{:keys [value cursor-pos editor-config action]}]
  ;; Reset editor action in order to test result
  (state/set-editor-action! action)
  ;; Default cursor pos to end of line
  (let [pos (or cursor-pos (count value))]
    (with-redefs [state/get-input (constantly #js {:value value})
                  state/get-editor-args (constantly [nil nil editor-config])
                  cursor/pos (constantly pos)
                  cursor/move-cursor-backward (constantly nil) ;; ignore if called
                  cursor/get-caret-pos (constantly {})]
      (editor/handle-last-input #js {}))))

(deftest handle-last-input-handler-test
  (testing "Command autocompletion"
    (handle-last-input-handler {:value "/"})
    (is (= :commands (state/get-editor-action))
        "Command search if only / has been typed")

    (handle-last-input-handler {:value "some words /"})
    (is (= :commands (state/get-editor-action))
        "Command search on start of new word")

    (handle-last-input-handler {:value "a line\n/"})
    (is (= :commands (state/get-editor-action))
        "Command search on start of a new line")

    (handle-last-input-handler {:value "/"
                                :editor-config {:comment-editor? true}})
    (is (= nil (state/get-editor-action))
        "No command search in comment editors")

    (handle-last-input-handler {:value "https://"})
    (is (= nil (state/get-editor-action))
        "No command search in middle of a word")

    (handle-last-input-handler {:value "#blah/"})
    (is (= nil (state/get-editor-action))
        "No command search after a tag search to allow for namespace completion"))

  (testing "Tag autocompletion"
    (handle-last-input-handler {:value "#"
                                :cursor-pos 1})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if only hashtag has been typed")

    (handle-last-input-handler {:value "foo #"
                                :cursor-pos 5})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag has been typed at EOL")

    (handle-last-input-handler {:value "#Some words"
                                :cursor-pos 1})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag is at start of line and there are existing words")

    (handle-last-input-handler {:value "foo #"
                                :cursor-pos 5})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag is at EOL and after a space")

    (handle-last-input-handler {:value "foo #bar"
                                :cursor-pos 5})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag is in middle of line and after a space")

    (handle-last-input-handler {:value "String#" :cursor-pos 7})
    (is (= nil (state/get-editor-action))
        "No page search if hashtag has been typed at end of a word")

    (handle-last-input-handler {:value "foo#bar" :cursor-pos 4})
    (is (= nil (state/get-editor-action))
        "No page search if hashtag is in middle of word")

    (handle-last-input-handler {:value "`String#gsub and String#`"
                                :cursor-pos (dec (count "`String#gsub and String#`"))})
    (is (= nil (state/get-editor-action))
        "No page search within backticks"))

  (testing "Comment editors do not open tag autocompletion"
    (handle-last-input-handler {:value "#"
                                :cursor-pos 1
                                :editor-config {:comment-editor? true}})
    (is (= nil (state/get-editor-action))
        "No tag search in comment editors"))
  ;; Reset state
  (state/set-editor-action! nil))

(deftest handle-last-input-org-directive-test
  (handle-last-input-handler {:value "#+"
                              :cursor-pos 2})
  (is (= nil (state/get-editor-action))
      "No page search for org keyword prefix #+")

  (handle-last-input-handler {:value "#+BEGIN_NOTE"
                              :cursor-pos (count "#+BEGIN_NOTE")})
  (is (= nil (state/get-editor-action))
      "No page search for org #+BEGIN_NOTE directive")

  (handle-last-input-handler {:value "#+END_QUOTE"
                              :cursor-pos (count "#+END_QUOTE")})
  (is (= nil (state/get-editor-action))
      "No page search for org #+END_QUOTE directive")

  (handle-last-input-handler {:value "foo #+"
                              :cursor-pos 6})
  (is (= nil (state/get-editor-action))
      "No page search when #+ is typed after a word")

  (handle-last-input-handler {:value "#+BEGIN_NOTE"
                              :cursor-pos (count "#+BEGIN_NOTE")
                              :action :page-search-hashtag})
  (is (= nil (state/get-editor-action))
      "Closes hashtag search when # is part of an org directive")

  (handle-last-input-handler {:value "#+BEGIN_NOTE"
                              :cursor-pos 1})
  (is (= nil (state/get-editor-action))
      "Does not open hashtag search when inserting # before + in an org directive")
  (state/set-editor-action! nil))

(deftest org-directive-hashtag-query-test
  (is (true? (editor/org-directive-hashtag-query? "+BEGIN_NOTE")))
  (is (true? (editor/org-directive-hashtag-query? "#+END_QUOTE")))
  (is (true? (editor/org-directive-hashtag-query? "+TITLE")))
  (is (false? (editor/org-directive-hashtag-query? "BEGIN_NOTE")))
  (is (false? (editor/org-directive-hashtag-query? "foo")))
  (is (false? (editor/org-directive-hashtag-query? "#foo")))
  (is (false? (editor/org-directive-hashtag-query? nil))))

(deftest editor-on-hide-clears-slash-commands-when-editing-another-block-test
  (let [prev-action (state/get-editor-action)
        event #js {:preventDefault (fn [])
                   :stopPropagation (fn [])}]
    (try
      (state/set-editor-action! :commands)
      (#'editor-component/editor-on-hide {:config {}} :click event true)
      (is (nil? (state/get-editor-action))
          "Slash commands should close when leaving the original block to edit another")
      (finally
        (state/set-editor-action! prev-action)))))

(deftest set-editing-clears-slash-commands-when-switching-blocks-test
  ;; Click-to-edit goes through set-editing! on pointerdown, not editor-on-hide.
  (let [block-a {:block/uuid (random-uuid) :block/title "/"}
        block-b {:block/uuid (random-uuid) :block/title "other"}
        prev-action (state/get-editor-action)
        prev-block (state/get-edit-block)]
    (try
      (state/set-state! :editor/block block-a)
      (handle-last-input-handler {:value "/"})
      (is (= :commands (state/get-editor-action))
          "Typing / in the current block opens slash commands")
      (state/set-editing! (str "edit-block-" (:block/uuid block-b))
                          (:block/title block-b)
                          block-b
                          ""
                          {:container-id :test-container})
      (is (nil? (state/get-editor-action))
          "Slash commands close when entering edit on a different block")
      (handle-last-input-handler {:value "/"})
      (is (= :commands (state/get-editor-action))
          "Typing / after the switch still opens slash commands")
      (finally
        (state/set-editor-action! prev-action)
        (state/set-state! :editor/block prev-block)))))

(deftest set-editing-keeps-slash-commands-when-re-editing-same-block-test
  (let [block {:block/uuid (random-uuid) :block/title "/"}
        prev-action (state/get-editor-action)
        prev-block (state/get-edit-block)]
    (try
      (state/set-state! :editor/block block)
      (state/set-editor-action! :commands)
      (state/set-editing! (str "edit-block-" (:block/uuid block))
                          (:block/title block)
                          block
                          "/"
                          {:container-id :test-container})
      (is (= :commands (state/get-editor-action))
          "Same-block re-edit keeps slash commands open")
      (finally
        (state/set-editor-action! prev-action)
        (state/set-state! :editor/block prev-block)))))

(deftest comment-editor-quote-trigger-does-not-convert-draft-block
  (let [input #js {:id "edit-block-test"
                   :value ">"}
        events (atom [])]
    (with-redefs [cursor/pos (constantly 1)
                  state/get-editor-args (constantly [nil nil {:comment-editor? true}])
                  state/set-edit-content! (fn [& _])
                  state/pub-event! (fn [event] (swap! events conj event))
                  editor/default-case-for-keyup-handler (fn [& _])]
      ((editor/keyup-handler nil input) #js {:key ">"} nil)
      (is (empty? @events)
          "Comment editor > should stay plain text instead of converting the draft to a quote block"))))

(deftest current-edit-block-matches-by-uuid
  (let [block-uuid (random-uuid)]
    (with-redefs [state/get-edit-block (constantly {:block/uuid block-uuid})]
      (is (#'editor/current-edit-block?
           {:db/id 196
            :block/uuid block-uuid})))))

(deftest outliner-transaction-identifies-the-page-to-refresh
  (with-redefs [state/get-current-page (constantly 20)]
    (is (= {:ui/page-id 10}
           (#'block-handler/outliner-tx-meta
            {:block/page {:db/id 10}})))))

(deftest comment-editor-collapse-expand-shortcuts-do-not-touch-draft-blocks
  (let [draft-uuid #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        expanded (atom [])
        collapsed (atom [])]
    (with-redefs [state/editing? (constantly true)
                  state/get-editor-args (constantly [nil nil {:comment-editor? true}])
                  state/get-edit-block (constantly {:block/uuid draft-uuid})
                  editor/expand-block! (fn [block-id] (swap! expanded conj block-id))
                  editor/collapse-block! (fn [block-id] (swap! collapsed conj block-id))
                  util/stop (constantly nil)]
      (editor/expand! nil)
      (editor/collapse! nil)
      (is (empty? @expanded)
          "Comment editor expand shortcut should not expand synthetic draft blocks")
      (is (empty? @collapsed)
          "Comment editor collapse shortcut should not collapse synthetic draft blocks"))))

(deftest toggle-collapse-does-not-throw-on-property-value-row-only-selection
  (let [empty-row (mock-ls-block {:class-name "ls-block property-value-container"})
        threw (atom nil)]
    (with-redefs [util/stop (constantly nil)
                  state/editing? (constantly false)
                  state/selection? (constantly true)
                  editor/get-selected-blocks (constantly [empty-row])]
      (try
        (editor/toggle-collapse! nil)
        (catch :default e
          (reset! threw e)))
      (is (nil? @threw)
          "A property-value row with no blockid must be skipped, not passed to uuid"))))

(deftest toggle-collapse-skips-property-value-rows-without-blockid
  (async done
         (let [real-uuid #uuid "11111111-1111-1111-1111-111111111111"
               real-block (mock-ls-block {:blockid (str real-uuid)})
               empty-row (mock-ls-block {:class-name "ls-block property-value-container"})
               collapsed (atom [])
               expanded (atom [])
               loaded (atom [])]
           (-> (try
                 (p/with-redefs [util/stop (constantly nil)
                                 state/editing? (constantly false)
                                 state/selection? (constantly true)
                                 state/get-current-repo (constantly "test")
                                 editor/get-selected-blocks (constantly [empty-row real-block])
                                 db-async/<get-block
                                 (fn [_repo block-id _opts]
                                   (swap! loaded conj block-id)
                                   (p/resolved {:block/uuid block-id
                                                :block/collapsed? false}))
                                 editor/collapse-block! (fn [block-id & _]
                                                          (swap! collapsed conj block-id))
                                 editor/expand-block! (fn [block-id & _]
                                                        (swap! expanded conj block-id))]
                   (editor/toggle-collapse! nil)
                   (p/delay 20))
                 (catch :default e
                   (p/rejected e)))
               (p/then (fn [_]
                         (is (= [real-uuid] @loaded)
                             "First real selected block decides collapse vs expand")
                         (is (= [real-uuid] @collapsed)
                             "Property rows without blockid are skipped; real selected blocks collapse")
                         (is (empty? @expanded))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally done)))))

(defn- <expand-unselected-block-ids
  [blocks]
  (let [expanded (atom [])]
    (-> (p/with-redefs [util/stop (constantly nil)
                        state/editing? (constantly false)
                        state/selection? (constantly false)
                        editor/<all-blocks-with-level (fn [_]
                                                        (p/resolved blocks))
                        editor/expand-block! (fn [block-id & _]
                                               (swap! expanded conj block-id))]
          (editor/expand! nil))
        (p/then (fn [_] @expanded)))))

(deftest expand-without-selection-expands-shallowest-collapsed-level
  (async done
         (let [root-id #uuid "11111111-1111-1111-1111-111111111111"
               parent-id #uuid "22222222-2222-2222-2222-222222222222"
               deep-a-id #uuid "33333333-3333-3333-3333-333333333333"
               shallow-a-id #uuid "44444444-4444-4444-4444-444444444444"
               deep-b-id #uuid "55555555-5555-5555-5555-555555555555"
               shallow-b-id #uuid "66666666-6666-6666-6666-666666666666"
               ignored-root {:block/uuid root-id
                             :block/collapsed? true}
               uncollapsed-parent {:block/uuid parent-id
                                   :block/level 1}
               deep-a {:block/uuid deep-a-id
                       :block/level 2
                       :block/collapsed? true}
               shallow-a {:block/uuid shallow-a-id
                          :block/level 1
                          :block/collapsed? true}
               deep-b {:block/uuid deep-b-id
                       :block/level 2
                       :block/collapsed? true}
               shallow-b {:block/uuid shallow-b-id
                          :block/level 1
                          :block/collapsed? true}]
           (-> (p/let [mixed-expanded (<expand-unselected-block-ids
                                       [ignored-root uncollapsed-parent
                                        deep-a shallow-a deep-b shallow-b])
                       remaining-deep-expanded (<expand-unselected-block-ids
                                                [ignored-root uncollapsed-parent
                                                 deep-a deep-b])]
                 (is (= [shallow-a-id shallow-b-id] mixed-expanded)
                     "Mixed levels expand only the shallowest collapsed blocks in input order")
                 (is (= [deep-a-id deep-b-id] remaining-deep-expanded)
                     "When no shallower collapsed level remains, expand the remaining deep level in input order"))
               (p/catch
                (fn [error]
                  (is false (str error))))
               (p/finally done)))))

(deftest db-based-save-assets-honors-explicit-target-block
  (async done
    (let [draft-uuid #uuid "8789a99e-5147-41a1-a836-4e0a6f03fe9e"
          target-block {:block/uuid #uuid "aa2b426a-7357-452d-a5cc-f1d9117b1772"
                        :block/title "Comments"}
          inserted (atom nil)
          original-ensure-assets-dir! assets-handler/ensure-assets-dir!
          original-get-file-checksum assets-handler/get-file-checksum
          original-exceed-limit-size? assets-handler/exceed-limit-size?
          original-<get-today-journal-title db-async/<get-today-journal-title
          original-<get-journal-page-by-day db-async/<get-journal-page-by-day
          original-<invoke-db-worker db-async/<invoke-db-worker
          original-db-based-write-asset! editor-assets/db-based-write-asset!
          original-insert-blocks! frontend-outliner-op/insert-blocks!
          original-<get-blocks db-async/<get-blocks
          original-get-edit-block state/get-edit-block
          original-get-edit-content state/get-edit-content
          original-get-editor-args state/get-editor-args]
      (set! assets-handler/ensure-assets-dir! (fn [_repo]
                                                (p/resolved ["/tmp/repo" "assets"])))
      (set! assets-handler/get-file-checksum (constantly nil))
      (set! assets-handler/exceed-limit-size? (constantly false))
      (set! db-async/<get-today-journal-title (fn [_repo]
                                                (p/resolved "Today")))
      (set! db-async/<get-journal-page-by-day (fn [_repo _journal-day]
                                                (p/resolved {:block/uuid #uuid "f43caf78-18c4-4724-99d2-b2f61f697a0e"})))
      (set! db-async/<invoke-db-worker (fn [& _] (p/resolved nil)))
      (set! editor-assets/db-based-write-asset! (fn [& _args]
                                           (p/resolved nil)))
      (set! frontend-outliner-op/insert-blocks! (fn [blocks target opts]
                                         (reset! inserted {:blocks blocks
                                                           :target target
                                                           :opts opts})))
      (set! db-async/<get-blocks (fn [_repo blocks _opts]
                                   (p/resolved (mapv (fn [block]
                                                       {:block/uuid block})
                                                     blocks))))
      (set! state/get-edit-block (constantly {:block/uuid draft-uuid
                                              :block/title ""}))
      (set! state/get-edit-content (constantly ""))
      (set! state/get-editor-args (constantly [nil nil {:comment-editor? true
                                                        :comment-asset-target-block target-block}]))
      (-> (editor-assets/db-based-save-assets! "repo" [#js {:name "image.jpeg"}]
                                        :target-block target-block)
          (p/then (fn [_]
                    (is (= target-block (:target @inserted)))
                    (is (= {:bottom? true
                            :keep-uuid? true
                            :replace-empty-target? false
                            :sibling? false}
                           (:opts @inserted)))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! assets-handler/ensure-assets-dir! original-ensure-assets-dir!)
                       (set! assets-handler/get-file-checksum original-get-file-checksum)
                       (set! assets-handler/exceed-limit-size? original-exceed-limit-size?)
                       (set! db-async/<get-today-journal-title original-<get-today-journal-title)
                       (set! db-async/<get-journal-page-by-day original-<get-journal-page-by-day)
                       (set! db-async/<invoke-db-worker original-<invoke-db-worker)
                       (set! editor-assets/db-based-write-asset! original-db-based-write-asset!)
                       (set! frontend-outliner-op/insert-blocks! original-insert-blocks!)
                       (set! db-async/<get-blocks original-<get-blocks)
                       (set! state/get-edit-block original-get-edit-block)
                       (set! state/get-edit-content original-get-edit-content)
                       (set! state/get-editor-args original-get-editor-args)
                       (done)))))))

(deftest db-based-save-assets-ignores-stale-comment-target-without-explicit-target
  (async done
    (let [edit-block {:block/uuid #uuid "f387fbb5-ef2a-41f7-9b99-f49b91a61cde"
                      :block/title "Current block"}
          stale-comment-target {:block/uuid #uuid "4da73880-13d5-4952-86fc-eb1be04bb030"
                                :block/title "Stale comments"}
          inserted (atom nil)
          original-ensure-assets-dir! assets-handler/ensure-assets-dir!
          original-get-file-checksum assets-handler/get-file-checksum
          original-exceed-limit-size? assets-handler/exceed-limit-size?
          original-<get-today-journal-title db-async/<get-today-journal-title
          original-<get-journal-page-by-day db-async/<get-journal-page-by-day
          original-<invoke-db-worker db-async/<invoke-db-worker
          original-db-based-write-asset! editor-assets/db-based-write-asset!
          original-insert-blocks! frontend-outliner-op/insert-blocks!
          original-<get-blocks db-async/<get-blocks
          original-get-edit-block state/get-edit-block
          original-get-edit-content state/get-edit-content
          original-get-editor-args state/get-editor-args]
      (set! assets-handler/ensure-assets-dir! (fn [_repo]
                                                (p/resolved ["/tmp/repo" "assets"])))
      (set! assets-handler/get-file-checksum (constantly nil))
      (set! assets-handler/exceed-limit-size? (constantly false))
      (set! db-async/<get-today-journal-title (fn [_repo]
                                                (p/resolved "Today")))
      (set! db-async/<get-journal-page-by-day (fn [_repo _journal-day]
                                                (p/resolved {:block/uuid #uuid "f43caf78-18c4-4724-99d2-b2f61f697a0e"})))
      (set! db-async/<invoke-db-worker (fn [& _] (p/resolved nil)))
      (set! editor-assets/db-based-write-asset! (fn [& _args]
                                           (p/resolved nil)))
      (set! frontend-outliner-op/insert-blocks! (fn [blocks target opts]
                                         (reset! inserted {:blocks blocks
                                                           :target target
                                                           :opts opts})))
      (set! db-async/<get-blocks (fn [_repo blocks _opts]
                                   (p/resolved (mapv (fn [block]
                                                       {:block/uuid block})
                                                     blocks))))
      (set! state/get-edit-block (constantly edit-block))
      (set! state/get-edit-content (constantly "Current block"))
      (set! state/get-editor-args (constantly [nil nil {:comment-editor? true
                                                        :comment-asset-target-block stale-comment-target}]))
      (-> (editor-assets/db-based-save-assets! "repo" [#js {:name "image.jpeg"}])
          (p/then (fn [_]
                    (is (= edit-block (:target @inserted)))
                    (is (= {:bottom? true
                            :keep-uuid? true
                            :replace-empty-target? true
                            :sibling? true}
                           (:opts @inserted)))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally (fn []
                       (set! assets-handler/ensure-assets-dir! original-ensure-assets-dir!)
                       (set! assets-handler/get-file-checksum original-get-file-checksum)
                       (set! assets-handler/exceed-limit-size? original-exceed-limit-size?)
                       (set! db-async/<get-today-journal-title original-<get-today-journal-title)
                       (set! db-async/<get-journal-page-by-day original-<get-journal-page-by-day)
                       (set! db-async/<invoke-db-worker original-<invoke-db-worker)
                       (set! editor-assets/db-based-write-asset! original-db-based-write-asset!)
                       (set! frontend-outliner-op/insert-blocks! original-insert-blocks!)
                       (set! db-async/<get-blocks original-<get-blocks)
                       (set! state/get-edit-block original-get-edit-block)
                       (set! state/get-edit-content original-get-edit-content)
                       (set! state/get-editor-args original-get-editor-args)
                       (done)))))))

(deftest save-block!
  (async done
    (testing "Saving blocks with and without properties"
      (test-helper/load-test-files [{:page {:block/title "foo"}
                                     :blocks [{:block/title "foo"
                                               :build/properties {:logseq.property/heading 1}}]}])
      (let [repo test-helper/test-db
            block-uuid (random-uuid)
            block {:db/id 1
                   :block/uuid block-uuid
                   :block/title "foo"
                   :logseq.property/heading 1}
            tx-calls (atom [])
            original-<get-block db-async/<get-block
            original-apply-outliner-ops db-transact/apply-outliner-ops
            original-<invoke-db-worker state/<invoke-db-worker]
        (set! state/<invoke-db-worker (fn [& _args] (p/resolved nil)))
        (set! db-async/<get-block (fn [_repo id _opts]
                                    (p/resolved (assoc block :block/uuid id))))
        (set! db-transact/apply-outliner-ops
              (fn [db ops opts]
                (swap! tx-calls conj [db ops opts])
                :tx))
        (-> (p/do!
             (editor/save-block! repo block-uuid "# bar")
             (editor/save-block! repo block-uuid "# bar")
	             (is (= [[nil
	                       [[:save-block [{:block/title "bar"
	                                        :block/uuid block-uuid
	                                        :block/tags ()
	                                        :block/refs ()
	                                        :logseq.property/heading 1}
	                                       nil]]]
	                       {:outliner-op :save-block}]
	                      [nil
	                       [[:save-block [{:block/title "bar"
	                                        :block/uuid block-uuid
	                                        :block/tags ()
	                                        :block/refs ()
	                                        :logseq.property/heading 1}
	                                       nil]]]
	                       {:outliner-op :save-block}]]
	                    @tx-calls)))
            (p/catch (fn [error]
                       (is false (str error))))
            (p/finally (fn []
                         (set! db-async/<get-block original-<get-block)
                         (set! db-transact/apply-outliner-ops original-apply-outliner-ops)
                         (set! state/<invoke-db-worker original-<invoke-db-worker)
                         (done))))))))

(deftest block-default-collapsed-respects-ignore-block-collapsed-flag
  (is (true? (editor/block-default-collapsed?
              {:block/collapsed? true}
              {})))
  (is (not (editor/block-default-collapsed?
            {:block/collapsed? true}
            {:ignore-block-collapsed? true}))
      "Flashcard review should be able to ignore persisted collapsed state")
  (is (true? (editor/block-default-collapsed?
              {:block/collapsed? false}
              {:ignore-block-collapsed? true
               :default-collapsed? true}))
      "Ignore flag should not disable other default-collapsed rules"))

(deftest block-default-collapsed-nested-pages
  (let [child-page {:block/tags [{:db/ident :logseq.class/Page}]}]
    (is (true? (editor/block-default-collapsed? child-page {}))
        "Child pages are collapsed by default on a parent page")
    (is (not (editor/block-default-collapsed? child-page {:library? true}))
        "Library keeps child pages expanded so the page tree is visible")
    (is (not (editor/block-default-collapsed? child-page {:page-title? true}))
        "The current page title is not collapsed")
    (is (not (editor/block-default-collapsed?
              child-page
              {:original-block {:block/uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}}))
        "Embedded pages stay expanded so their blocks remain visible")
    (is (not (editor/block-default-collapsed? child-page {:embed? true}))
        "Embed config keeps the target page expanded")
    (is (not (editor/block-default-collapsed? {:block/title "hello"} {}))
        "Normal blocks stay expanded by default")))

(deftest load-children-respects-ignore-block-collapsed-flag
  (is (false? (#'editor/load-children?
               {:block/collapsed? true}
               nil
               false))
      "Collapsed blocks should not load children by default")
  (is (true? (#'editor/load-children?
              {:block/collapsed? true}
              nil
              true))
      "Flashcard answer mode should force loading children for collapsed blocks")
  (is (true? (#'editor/load-children?
              {:block/collapsed? true}
              false
              false))
      "Temporary expanded UI state should load children")
  (is (false? (#'editor/load-children?
               {:block/collapsed? false}
               true
               false))
      "Temporary collapsed UI state should skip children loading"))

(deftest paste-cut-recycled-block-moves-existing-node-out-of-recycle
  (async done
    (test-helper/load-test-files [{:page {:block/title "Page 1"}
                                   :blocks [{:block/title "source"}]}
                                  {:page {:block/title "Page 2"}
                                   :blocks [{:block/title "target"}]}])
    (let [source (test-helper/find-block-by-content "source")
          target (test-helper/find-block-by-content "target")
          test-db (conn/get-db test-helper/test-db)
          recycle-page (ldb/get-page test-db "Recycle")]
      (outliner-core/delete-blocks! (conn/get-db test-helper/test-db false) [source] {})
      (state/set-block-op-type! :cut)
      (-> (p/with-redefs [db-transact/apply-outliner-ops
                          (fn [_db ops opts]
                            (outliner-op/apply-ops!
                             (conn/get-db test-helper/test-db false) ops opts))]
            (p/let [_ (editor/paste-blocks [{:block/uuid (:block/uuid source)
                                             :block/title "source"}]
                                           {:target-block target
                                            :sibling? true
                                            :keep-uuid? true
                                            :ops-only? true})]
              (let [source' (db-utils/entity (conn/get-db test-helper/test-db)
                                             [:block/uuid (:block/uuid source)])]
                (is (= (:db/id (:block/page target)) (:db/id (:block/page source'))))
                (is (= (:db/id (:block/parent target)) (:db/id (:block/parent source'))))
                (is (nil? (:logseq.property/deleted-at source')))
                (is (nil? (:logseq.property.recycle/original-page source')))
                (is (not= (:db/id recycle-page) (:db/id (:block/page source')))))))
          (p/finally done)))))

(deftest paste-og-copied-heading-page-refs-creates-journal-pages
  (async done
    (db/transact! [{:db/ident :logseq.class/Journal
                    :logseq.property.journal/title-format "yyyy-MM-dd"}])
    (let [target {:db/id 10
                  :block/uuid (random-uuid)
                  :block/title "target"
                  :block/page {:db/id 1
                               :block/name "paste target"}}
          clipboard "- ## [[2026-06-15]]\n\t- Nudeln mit Soße"
          inserted (atom nil)]
      (p/with-redefs [state/get-edit-block (constantly target)
                      state/get-edit-content (constantly (:block/title target))
                      state/get-block-op-type (constantly nil)
                      state/set-block-op-type! (constantly nil)
                      state/get-current-page (constantly "Paste target")
                      state/get-date-formatter (constantly "yyyy-MM-dd")
                      db-async/<get-today-journal-title (fn [_repo]
                                                         (p/resolved "Today"))
                      db-async/<get-journal-page-by-day (fn [_repo _journal-day]
                                                         (p/resolved nil))
                      state/<invoke-db-worker <pull-page-from-test-db
                      frontend-outliner-op/insert-blocks! (fn [blocks target opts]
                                                   (reset! inserted {:blocks blocks
                                                                     :target target
                                                                     :opts opts})
                                                   blocks)
                      editor/edit-block! (constantly nil)]
        (-> (#'paste-handler/paste-text-parseable :markdown clipboard)
            (p/then
             (fn [_]
               (let [heading-block (first (:blocks @inserted))
                     journal (first (:block/refs heading-block))]
                 (is (= "2026-06-15" (:block/title journal)))
                 (is (= 20260615 (:block/journal-day journal)))
                 (is (= {:logseq.property/heading 2
                         :block/title (str "[[" (:block/uuid journal) "]]")}
                        (select-keys heading-block [:block/title :logseq.property/heading])))
                 (is (= [20260615]
                        (mapv :block/journal-day (:block/refs heading-block))))
                 (is (= target (:target @inserted)))
                 (done))))
            (p/catch
             (fn [e]
               (is false (str e))
               (done))))))))

(deftest paste-og-copied-heading-page-refs-uses-default-journal-title
  (async done
    (let [target {:db/id 10
                  :block/uuid (random-uuid)
                  :block/title "target"
                  :block/page {:db/id 1
                               :block/name "paste target"}}
          clipboard "- ## [[2026-06-15]]\n\t- Nudeln mit Soße"
          inserted (atom nil)]
      (p/with-redefs [state/get-edit-block (constantly target)
                      state/get-edit-content (constantly (:block/title target))
                      state/get-block-op-type (constantly nil)
                      state/set-block-op-type! (constantly nil)
                      state/get-current-page (constantly "Paste target")
                      state/get-date-formatter (constantly "MMM do, yyyy")
                      db-async/<get-today-journal-title (fn [_repo]
                                                         (p/resolved "Today"))
                      db-async/<get-journal-page-by-day (fn [_repo _journal-day]
                                                         (p/resolved nil))
                      state/<invoke-db-worker <pull-page-from-test-db
                      frontend-outliner-op/insert-blocks! (fn [blocks target opts]
                                                   (reset! inserted {:blocks blocks
                                                                     :target target
                                                                     :opts opts})
                                                   blocks)
                      editor/edit-block! (constantly nil)]
        (-> (#'paste-handler/paste-text-parseable :markdown clipboard)
            (p/then
             (fn [_]
               (let [heading-block (first (:blocks @inserted))
                     journal (first (:block/refs heading-block))]
                 (is (= "Jun 15th, 2026" (:block/title journal)))
                 (is (= 20260615 (:block/journal-day journal)))
                 (is (= {:logseq.property/heading 2
                         :block/title (str "[[" (:block/uuid journal) "]]")}
                        (select-keys heading-block [:block/title :logseq.property/heading])))
                 (is (= [20260615]
                        (mapv :block/journal-day (:block/refs heading-block))))
                 (is (= target (:target @inserted)))
                 (done))))
            (p/catch
             (fn [e]
               (is false (str e))
               (done))))))))

(deftest focused-root-block-operation-guards-test
  (let [root-block {:db/id 1}
        focused-root-block {:db/id 1}
        root-child-block {:db/id 2
                          :block/parent {:db/id 1}}
        non-root-block {:db/id 3
                        :block/parent {:db/id 9}}
        comments-area {:db/id 4
                       :block/tags [{:db/ident :logseq.class/Comments}]}
        comment-block {:db/id 5
                       :block/parent comments-area}]
    (testing "Root block cannot be indented or outdented when focused"
      (is (false? (#'editor/block-eligible-for-indent-outdent? root-block true focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? root-block false focused-root-block))))
    (testing "A direct child of focused root cannot be outdented but can be indented"
      (is (false? (#'editor/block-eligible-for-indent-outdent? root-child-block false focused-root-block)))
      (is (true? (#'editor/block-eligible-for-indent-outdent? root-child-block true focused-root-block))))
    (testing "Non-root blocks keep normal indent/outdent behavior"
      (is (true? (#'editor/block-eligible-for-indent-outdent? non-root-block true focused-root-block)))
      (is (true? (#'editor/block-eligible-for-indent-outdent? non-root-block false focused-root-block))))
    (testing "Root block cannot move up/down when focused"
      (is (false? (#'editor/block-eligible-for-move-up-down? root-block focused-root-block)))
      (is (true? (#'editor/block-eligible-for-move-up-down? non-root-block focused-root-block))))
    (testing "Comment area and comment blocks cannot be indented, outdented, or moved up/down"
      (is (false? (#'editor/block-eligible-for-indent-outdent? comments-area true focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? comment-block true focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? comments-area false focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? comment-block false focused-root-block)))
      (is (false? (#'editor/block-eligible-for-move-up-down? comments-area focused-root-block)))
      (is (false? (#'editor/block-eligible-for-move-up-down? comment-block focused-root-block))))))

(deftest navigable-sibling-block-skips-comment-items-test
  (let [current-node (js-obj "id" "current")
        comment-node (js-obj "id" "comment"
                             "blockid" "6a073572-fefe-44c5-8b43-267ccc715077"
                             "data-comment-item" "true")
        target-node (js-obj "id" "target"
                            "blockid" "fd94c4c7-bfb8-49d5-bbb1-46617e4f2154")
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comment-node
                      (= node comment-node) target-node))]
    (is (true? (#'editor/comment-item-node? comment-node)))
    (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {})))))

(deftest navigable-sibling-block-skips-comments-area-test
  (let [current-node (js-obj "id" "current")
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true")
        target-node (js-obj "id" "target")
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comments-node
                      (= node comments-node) target-node))]
    (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {}))
        "Cursor boundary navigation should skip comments area")))

(deftest navigable-sibling-block-enters-comments-area-for-up-down-test
  (let [current-node (js-obj "id" "current")
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true")
        target-node (js-obj "id" "target")
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comments-node
                      (= node comments-node) target-node))]
    (is (= comments-node (#'editor/navigable-sibling-block current-node sibling-f {:up-down? true}))
        "Up/down navigation should enter comments instead of skipping the comments area")))

(defn- this-sensitive-contains
  "Mirrors Node.contains: throws Illegal invocation when called without its receiver."
  [owner contained]
  (fn [node]
    (this-as this
      (when-not (identical? this owner)
        (throw (js/TypeError. "Illegal invocation")))
      (= node contained))))

(deftest navigable-sibling-block-skips-open-comments-subtree-for-left-right-test
  (let [current-node (js-obj "id" "current")
        comment-node (js-obj "id" "comment" "nodeType" 1)
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true"
                              "nodeType" 1)
        target-node (js-obj "id" "target" "nodeType" 1)
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comments-node
                      (= node comments-node) comment-node))]
    (aset comments-node "contains" (this-sensitive-contains comments-node comment-node))
    (with-redefs [util/get-blocks-noncollapse (fn [] [current-node comments-node comment-node target-node])]
      (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {:direction :right}))
          "Right navigation should skip the whole open comments subtree without throwing"))
    (with-redefs [util/get-blocks-noncollapse (fn [] [target-node comments-node comment-node current-node])]
      (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {:direction :left}))
          "Left navigation should skip the whole open comments subtree without throwing"))))

(deftest navigable-sibling-block-skips-comment-item-before-block-below-comments-test
  (let [target-node (js-obj "id" "target")
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true")
        comment-uuid #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        comment-node (js-obj "id" "comment"
                             "blockid" (str comment-uuid)
                             "data-comment-item" "true")
        current-node (js-obj "id" "current")
        sibling-f (fn [node _opts]
                    (when (= node current-node)
                      comment-node))]
    (with-redefs [util/get-blocks-noncollapse (fn [] [target-node comments-node comment-node current-node])]
      (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {:direction :left}))
          "Left/right navigation from a block below open comments should skip comment items and the comments area"))))

(deftest enter-comments-area-node-focuses-reply-input-test
  (let [comments-id #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        focused? (atom false)
        selected (atom nil)
        input (js-obj "focus" #(reset! focused? true))
        comments-node (js-obj "id" "comments"
                              "blockid" (str comments-id)
                              "data-collapsed" "false"
                              "querySelector" (fn [_selector] input))]
    (with-redefs [state/clear-edit! (fn [])
                  state/get-current-page (fn [] (str comments-id))
                  state/exit-editing-and-set-selected-blocks! (fn [blocks] (reset! selected blocks))]
      (#'editor/enter-comments-area-node! comments-node)
      (is (true? @focused?)
          "Open comments should focus the reply input when the comments block is the current page")
      (is (nil? @selected)
          "Open comments should not select the comments area when the reply input exists"))))

(deftest enter-comments-area-node-activates-inline-reply-placeholder-test
  (let [selected (atom nil)
        clicked? (atom false)
        comments-id #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        placeholder (js-obj "click" #(reset! clicked? true))
        comments-node (js-obj "id" "comments"
                              "blockid" (str comments-id)
                              "data-collapsed" "false"
                              "querySelector" (fn [selector]
                                                (when (= selector ".ls-comment-reply-placeholder")
                                                  placeholder)))]
    (with-redefs [state/clear-edit! (fn [])
                  state/get-current-page (fn [] "fd94c4c7-bfb8-49d5-bbb1-46617e4f2154")
                  state/exit-editing-and-set-selected-blocks! (fn [blocks] (reset! selected blocks))]
      (#'editor/enter-comments-area-node! comments-node)
      (is (true? @clicked?)
          "Open inline comments should activate the reply placeholder when entered by arrow navigation")
      (is (nil? @selected)))))

(deftest enter-comments-area-node-selects-collapsed-comments-test
  (let [selected (atom nil)
        comments-node (js-obj "id" "comments"
                              "data-collapsed" "true")]
    (with-redefs [state/clear-edit! (fn [])
                  state/exit-editing-and-set-selected-blocks! (fn [blocks] (reset! selected blocks))]
      (#'editor/enter-comments-area-node! comments-node)
      (is (= [comments-node] @selected)
          "Collapsed comments should be selected for keyboard shortcuts"))))

(deftest bottom-properties-row-in-block-matches-owned-row-only-test
  (let [parent-id (str #uuid "11111111-1111-1111-1111-111111111111")
        child-id (str #uuid "22222222-2222-2222-2222-222222222222")
        child-row (js-obj "id" "child-row"
                          "data-bottom-properties-row" child-id)
        parent-row (js-obj "id" "parent-row"
                           "data-bottom-properties-row" parent-id)
        descendant-selector (str "[data-bottom-properties-row=\"" parent-id "\"]")
        parent-without-own-row
        (js-obj "blockid" parent-id
                "querySelector" (fn [selector]
                                  (cond
                                    (= selector ".bottom-properties-row") child-row
                                    (= selector descendant-selector) nil
                                    :else nil)))
        parent-with-own-row
        (js-obj "blockid" parent-id
                "querySelector" (fn [selector]
                                  (cond
                                    (= selector ".bottom-properties-row") child-row
                                    (= selector descendant-selector) parent-row
                                    :else nil)))]
    (is (nil? (#'editor/bottom-properties-row-in-block parent-without-own-row))
        "A parent must not treat a child icon/bottom row as its own navigation stop")
    (is (identical? parent-row (#'editor/bottom-properties-row-in-block parent-with-own-row))
        "A parent still resolves the bottom-properties row it owns")))

(deftest db-collapsable-uses-property-keys-and-class-properties-test
  (testing "own property-keys make a childless node collapsable"
    (is (editor/db-collapsable?
         {:block/title "o1"
          :block.temp/property-keys [:user.property/p1]})))

  (testing "class-provided property-keys are collapsable even without a value"
    (is (editor/db-collapsable?
         {:block/title "o1"
          :block/tags [{:db/ident :user.class/c1}]
          :block.temp/property-keys [:user.property/p1]})))

  (testing "property idents on the worker map are used when property-keys is absent"
    (is (editor/db-collapsable?
         {:block/title "o1"
          :user.property/p1 "filled"})))

  (testing "query blocks stay collapsable"
    (is (editor/db-collapsable?
         {:block/title "query"
          :logseq.property/query {:block/title "q"}})))

  (testing "tags or titles alone do not make a node collapsable"
    (is (not (editor/db-collapsable?
              {:block/title "plain"
               :block/tags [{:db/ident :user.class/c1}]
               :block.temp/property-keys [:block/tags]})))
    (is (not (editor/db-collapsable?
              {:block/title "plain"
               :block/tags [{:db/ident :logseq.class/Page}]}))))

  (testing "created-from-property metadata does not make a node collapsable"
    (is (not (editor/db-collapsable?
              {:block/title "hello"
               :block.temp/property-keys [:logseq.property/created-from-property]})))
    (is (not (editor/db-collapsable?
              {:block/title "hello"
               :logseq.property/created-from-property {:db/ident :user.property/p1}})))))

(deftest moved-rows-are-found-in-the-view-they-were-selected-in-test
  ;; a block can be drawn twice (an embed above it, the sidebar): the moved
  ;; row is the one in the container the block was selected in
  (let [container-of {"embed-row" 7 "page-row" 3 "old-row" 3}]
    (with-redefs [util/rec-get-node (fn [node _class] node)
                  editor/get-node-container-id (fn [node] (container-of node))
                  dom/attr (fn [node _attr] (when (= node "old-row") "b"))]
      (let [container-ids (#'editor/row-container-ids ["old-row"])]
        (is (= {"b" 3} container-ids))
        (is (= "page-row" (#'editor/row-in-container "b" ["embed-row" "page-row"] container-ids))
            "not the embed's copy drawn first")
        (is (= "embed-row" (#'editor/row-in-container "c" ["embed-row" "page-row"] container-ids))
            "a block with no known container takes its first row")))))

(deftest moved-rows-are-reselected-only-if-the-selection-is-unchanged-test
  (let [before [:b-row :c-row]]
    (is (true? (#'editor/reselect-moved-rows? ["b" "c"] [:b2 :c2] before before)))
    (is (false? (#'editor/reselect-moved-rows? ["b" "c"] [:b2 :c2] before [:d-row]))
        "a click on d during the move keeps d selected")
    (is (false? (#'editor/reselect-moved-rows? ["b" "c"] [:b2 :c2] before nil))
        "Escape during the move keeps nothing selected")
    (is (false? (#'editor/reselect-moved-rows? ["b" "c"] [:b2] before before))
        "a row not drawn yet: no partial selection")))

(deftest moved-row-is-taken-in-the-view-it-moved-in-test
  ;; the scroll after a move goes to the row in the view the block was moved
  ;; in, not to a copy of it drawn first (an embed, the sidebar)
  (let [container-of {"sidebar-row" 9 "page-row" 3}]
    (with-redefs [util/get-blocks-by-id (fn [_id] ["sidebar-row" "page-row"])
                  util/rec-get-node (fn [node _class] node)
                  editor/get-node-container-id (fn [node] (container-of node))]
      (is (= "page-row" (#'editor/moved-row "b" 3)))
      (is (= "sidebar-row" (#'editor/moved-row "b" nil)) "no known view: the first row"))))

(deftest move-scrolls-in-the-view-of-the-edited-or-selected-row-test
  ;; the block is also drawn earlier in an embed (container 7); it is edited
  ;; or selected in the page (container 3), so the scroll goes there
  (let [container-of {"editor-input" 3 "selected-row" 3}]
    (with-redefs [state/get-edit-input-id (constantly "edit-input-id")
                  gdom/getElement (fn [id] (when (= id "edit-input-id") "editor-input"))
                  util/rec-get-node (fn [node _class] node)
                  editor/get-node-container-id (fn [node] (container-of node))
                  dom/attr (fn [node _attr] (when (= node "selected-row") "b"))]
      (is (= 3 (#'editor/edit-row-container-id)))
      (is (= 3 (#'editor/selection-container-id (#'editor/row-container-ids ["selected-row"])
                                                [{:block/uuid "b"}]))))))

(deftest move-scroll-context-is-the-graph-and-route-test
  ;; a scroll after a move runs only when these are unchanged
  (with-redefs [state/get-current-repo (constantly "graph-a")
                state/get-route-match (constantly {:path "/page/a"})]
    (is (= ["graph-a" {:path "/page/a"}] (#'editor/move-scroll-context)))))

(deftest select-parent-target-uses-page-ness-not-nested-parent-test
  (let [child-uuid #uuid "11111111-1111-1111-1111-111111111111"
        grandchild-uuid #uuid "22222222-2222-2222-2222-222222222222"
        page-uuid #uuid "33333333-3333-3333-3333-333333333333"
        grandchild {:block/uuid grandchild-uuid
                    :block/title "grandchild text"
                    :block/parent {:db/id 10
                                   :block/uuid child-uuid
                                   :block/title "child"}
                    :block/parent-uuid child-uuid}
        child {:block/uuid child-uuid
               :block/title "child"
               :block/parent {:db/id 1
                              :block/uuid page-uuid
                              :block/name "page"
                              :block/title "page"
                              :block/tags [:logseq.class/Page]}
               :block/parent-uuid page-uuid}]
    (testing "DB worker parent summaries omit nested :block/parent"
      (is (nil? (:block/parent (:block/parent grandchild)))
          "The reported worker summary has no parent-of-parent field")
      (is (= {:select-block child-uuid}
             (#'editor/select-parent-target grandchild "page"))
          "Nested block expands to its parent block")
      (is (= {:select-all-page "page"}
             (#'editor/select-parent-target child "page"))
          "Top-level block whose parent is a page selects the whole page"))
    (testing "zoomed-in root stays put"
      (is (nil? (#'editor/select-parent-target grandchild (str grandchild-uuid)))))
    (testing "file-graph parent entities still expand"
      (is (= {:select-block child-uuid}
             (#'editor/select-parent-target
              (assoc-in grandchild [:block/parent :block/parent] {:block/name "page"})
              "page"))))
    (testing "parent uuid fallback when the parent summary is only a db id"
      (is (= {:select-block child-uuid}
             (#'editor/select-parent-target
              {:block/uuid grandchild-uuid
               :block/parent {:db/id 10}
               :block/parent-uuid child-uuid}
              "page"))))))

(deftest select-parent-block-node-stays-in-the-selected-view-test
  (let [parent-uuid #uuid "11111111-1111-1111-1111-111111111111"
        embed-parent (js-obj "id" "embed-parent")
        page-parent (js-obj "id" "page-parent")
        page-child (js-obj "id" "page-child")]
    (with-redefs [editor/get-node-parent (fn [node]
                                           (when (= node page-child) page-parent))
                  editor/row-container-id (fn [node]
                                            (case (.-id node)
                                              "page-child" 3
                                              "page-parent" 3
                                              "embed-parent" 7
                                              nil))
                  util/get-blocks-by-id (fn [_] [embed-parent page-parent])
                  dom/attr (fn [node attr]
                             (when (and (= attr "blockid") (= node page-parent))
                               (str parent-uuid)))]
      (is (= page-parent
             (#'editor/select-parent-block-node page-child parent-uuid))
          "prefers the parent in the child's view over an earlier embed copy")))
  (let [parent-uuid #uuid "11111111-1111-1111-1111-111111111111"
        embed-parent (js-obj "id" "embed-parent")
        page-child (js-obj "id" "page-child")]
    (with-redefs [editor/get-node-parent (constantly nil)
                  editor/row-container-id (fn [node]
                                            (case (.-id node)
                                              "page-child" 3
                                              "embed-parent" 7
                                              nil))
                  util/get-blocks-by-id (fn [_] [embed-parent])
                  dom/attr (constantly nil)]
      (is (nil? (#'editor/select-parent-block-node page-child parent-uuid))
          "keeps the current selection when the parent is only drawn in another view"))))

(deftest empty-library-entry-does-not-leave-an-untitled-page
  (async done
    (let [db-conn (conn/get-db test-helper/test-db false)
          library (ldb/get-library-page @db-conn)
          config {:library? true :page library}
          new-entry (fn [] {:block/uuid (random-uuid) :block/title ""})
          first-entry (new-entry)
          second-entry (new-entry)
          edited-entry (new-entry)
          lookup #(d/entity @db-conn [:block/uuid (:block/uuid %)])
          input #js {:value "" :selectionStart 0 :selectionEnd 0}]
      (-> (p/with-redefs [db-transact/apply-outliner-ops
                          (fn [_ ops opts] (outliner-op/apply-ops! db-conn ops opts))
                          state/get-edit-input-id (constantly "library-input")
                          gdom/getElement (constantly input)
                          state/get-editor-args (constantly [nil nil config])
                          state/get-edit-block (fn [] (lookup first-entry))]
            (p/let [_ (editor/outliner-insert-block! config library first-entry
                                                     {:keep-uuid? true :skip-save-current-block? true})
                    block (lookup first-entry)
                    _ (is (ldb/page? block))
                    _ (#'editor/keydown-new-block {:block block :config config :value "" :node input})
                    _ (is (nil? (lookup first-entry)) "Enter exits the empty entry")
                    _ (editor/outliner-insert-block! config library second-entry
                                                     {:keep-uuid? true :skip-save-current-block? true})
                    _ (editor/delete-block-aux! (lookup second-entry))
                    _ (is (nil? (lookup second-entry)) "Backspace removes the empty entry")
                    _ (editor/outliner-insert-block! config library edited-entry
                                                     {:keep-uuid? true :skip-save-current-block? true})
                    stale (lookup edited-entry)
                    _ (d/transact! db-conn [{:db/id (:db/id stale) :block/title "Saved" :block/name "saved"}])
                    _ (editor/delete-block-aux! stale)]
              (is (= (:db/id library) (:db/id (:block/parent (lookup edited-entry))))
                  "A stale discard cannot remove or detach a page that has since been named")))
          (p/catch #(is false (str %)))
          (p/finally done)))))
