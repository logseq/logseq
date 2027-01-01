(ns logseq.api.editor-test
  (:require [cljs.test :refer [async deftest is use-fixtures]]
            [clojure.string :as string]
            [datascript.core :as d]
            [frontend.commands :as commands]
            [frontend.db.conn :as conn]
            [frontend.extensions.pdf.assets :as pdf-assets]
            [frontend.handler.code :as code-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.editor.format :as editor-format]
            [frontend.handler.export :as export-handler]
            [frontend.state :as state]
            [frontend.test.helper :as test-helper]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [goog.dom :as gdom]
            [goog.object :as gobj]
            [logseq.api.db-based :as db-based-api]
            [logseq.api.editor :as api-editor]
            [logseq.api.test-helper :as api-test]
            [logseq.db :as ldb]
            [logseq.outliner.property :as outliner-property]
            [promesa.core :as p]))

(use-fixtures :each {:before api-test/start-plugin-api-db!
                     :after api-test/destroy-plugin-api-db!})

(defn- collect-titles
  [nodes]
  (mapcat (fn [node]
            (let [m (if (map? node) node (api-test/js->clj-kw node))]
              (cons (api-test/api-title m)
                    (collect-titles (or (:children m) (:block/children m) [])))))
          (cond
            (nil? nodes) []
            (sequential? nodes) nodes
            :else [nodes])))

(defn- load-editor-page!
  []
  (test-helper/load-test-files
   [{:page {:block/title "Editor API Page"}
     :blocks [{:block/title "alpha"
               :build/children [{:block/title "alpha-child"}]}
              {:block/title "bravo"}
              {:block/title "charlie"}]}]))

(deftest new-block-uuid-is-unique-string
  (let [first-id (api-editor/new_block_uuid)
        second-id (api-editor/new_block_uuid)]
    (is (string? first-id))
    (is (uuid? (uuid first-id)))
    (is (not= first-id second-id))))

(deftest create-and-get-page
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page "Created Page" nil #js {:redirect false})
                    page (api-editor/get_page "Created Page")
                    all-pages (api-editor/get_all_pages)
                    created-map (api-test/js->clj-kw created)
                    page-map (api-test/js->clj-kw page)
                    titles (set (map :title (api-test/js->clj-kw all-pages)))]
              (is (= "Created Page" (:title created-map)))
              (is (= (:uuid created-map) (:uuid page-map)))
              (is (contains? titles "Created Page")))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-update-and-remove-block
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    inserted (api-editor/insert_block (str (:block/uuid alpha))
                                                      "inserted"
                                                      #js {:sibling true})
                    inserted-map (api-test/js->clj-kw inserted)
                    _ (is (= "inserted" (:title inserted-map)))
                    _ (api-editor/update_block (:uuid inserted-map) "inserted-updated" nil)
                    updated (api-editor/get_block (:uuid inserted-map) #js {})
                    _ (is (= "inserted-updated" (:title (api-test/js->clj-kw updated))))
                    _ (api-editor/remove_block (:uuid inserted-map) nil)
                    removed (api-editor/get_block (:uuid inserted-map) #js {})]
              (is (nil? removed)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest append-and-prepend-stay-on-page
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [page (api-editor/get_page "Editor API Page")
                    page-id (:id (api-test/js->clj-kw page))
                    prepended (api-editor/prepend_block_in_page "Editor API Page" "prepended" nil)
                    appended (api-editor/append_block_in_page "Editor API Page" "appended" nil)
                    prepended-block (api-editor/get_block (aget prepended "uuid") #js {})
                    appended-block (api-editor/get_block (aget appended "uuid") #js {})]
              (is (= page-id (get-in (api-test/js->clj-kw prepended-block) [:parent :id])))
              (is (= page-id (get-in (api-test/js->clj-kw appended-block) [:parent :id]))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-blocks-creates-tree
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [page (test-helper/find-page-by-title "Editor API Page")
                    result (api-editor/insert_batch_block
                            (str (:block/uuid page))
                            #js [#js {:content "batch-1"
                                      :children #js [#js {:content "batch-1.1"}]}
                                 #js {:content "batch-2"}]
                            #js {:sibling false})
                    titles (map api-test/api-title (api-test/js->clj-kw result))
                    tree (api-editor/get_page_blocks_tree "Editor API Page")
                    tree-titles (set (collect-titles (api-test/js->clj-kw tree)))]
              (is (or (= ["batch-1" "batch-1.1" "batch-2"] titles)
                      (and (contains? tree-titles "batch-1")
                           (contains? tree-titles "batch-1.1")
                           (contains? tree-titles "batch-2")))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest sibling-and-page-tree-lookups
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    bravo (test-helper/find-block-by-content "bravo")
                    previous (api-editor/get_previous_sibling_block (str (:block/uuid bravo)) nil)
                    next (api-editor/get_next_sibling_block (str (:block/uuid alpha)) nil)
                    tree (api-editor/get_page_blocks_tree "Editor API Page")
                    titles (map :title (api-test/js->clj-kw tree))]
              (is (= "alpha" (:title (api-test/js->clj-kw previous))))
              (is (= "bravo" (:title (api-test/js->clj-kw next))))
              (is (some #{"alpha"} titles))
              (is (some #{"bravo"} titles)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest move-block-nests-under-target
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    charlie (test-helper/find-block-by-content "charlie")
                    _ (api-editor/move_block (str (:block/uuid charlie))
                                             (str (:block/uuid alpha))
                                             #js {:children true})
                    moved (api-editor/get_block (str (:block/uuid charlie)) #js {})]
              (is (= (:db/id alpha)
                     (get-in (api-test/js->clj-kw moved) [:parent :id]))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(defn- <top-level-titles
  [page-name]
  (p/let [tree (api-editor/get_page_blocks_tree page-name)]
    (mapv api-test/api-title (api-test/js->clj-kw tree))))

(deftest move-block-before-target-keeps-target-position
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    bravo (test-helper/find-block-by-content "bravo")
                    charlie (test-helper/find-block-by-content "charlie")
                    _ (api-editor/move_block (str (:block/uuid charlie))
                                             (str (:block/uuid bravo))
                                             #js {:before true})
                    after-middle (<top-level-titles "Editor API Page")
                    _ (api-editor/move_block (str (:block/uuid bravo))
                                             (str (:block/uuid alpha))
                                             #js {:before true})
                    after-first (<top-level-titles "Editor API Page")
                    _ (api-editor/move_block (str (:block/uuid bravo))
                                             (str (:block/uuid alpha))
                                             #js {:before true})
                    after-noop (<top-level-titles "Editor API Page")]
              (is (= ["alpha" "charlie" "bravo"] after-middle)
                  "before a middle block puts the block right before it, not at the top")
              (is (= ["bravo" "alpha" "charlie"] after-first))
              (is (= ["bravo" "alpha" "charlie"] after-noop)
                  "moving the left sibling before its right sibling changes nothing"))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-keeps-string-uuid
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    custom-id "5f0c1a2b-3c4d-4e5f-8a6b-7c8d9e0f1a2b"
                    result (api-editor/insert_batch_block
                            (str (:block/uuid alpha))
                            #js [#js {:content "with-uuid" :uuid custom-id}]
                            #js {:sibling true})
                    result-maps (api-test/js->clj-kw result)
                    fetched (api-editor/get_block custom-id #js {})]
              (is (= ["with-uuid"] (mapv api-test/api-title result-maps)))
              (is (= custom-id (str (:uuid (first result-maps)))))
              (is (= "with-uuid" (api-test/api-title fetched))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-rejects-invalid-uuid
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")]
              (-> (api-editor/insert_batch_block
                   (str (:block/uuid alpha))
                   #js [#js {:content "bad-uuid" :uuid "not-a-uuid"}]
                   #js {:sibling true})
                  (p/then (fn [_]
                            (is false "an invalid uuid should throw")))
                  (p/catch (fn [error]
                             (is (re-find #"Invalid block uuid" (str error)))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-resolves-existing-page-ref
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [_ (api-editor/create_page "Ref Target" nil #js {:redirect false})
                    target-page (test-helper/find-page-by-title "Ref Target")
                    alpha (test-helper/find-block-by-content "alpha")
                    result (api-editor/insert_batch_block
                            (str (:block/uuid alpha))
                            #js [#js {:content "see [[Ref Target]]"
                                      :children #js [#js {:content "child [[Ref Target]]"}]}]
                            #js {:sibling true})
                    inserted-ids (map (comp uuid str :uuid) (api-test/js->clj-kw result))
                    db (conn/get-db (state/get-current-repo))
                    inserted (map #(d/entity db [:block/uuid %]) inserted-ids)]
              (is (= 2 (count inserted)))
              (doseq [block inserted]
                (is (= #{(:db/id target-page)} (set (map :db/id (:block/refs block))))
                    "the ref points at the existing page")
                (is (string/includes? (:block/raw-title block)
                                      (str "[[" (:block/uuid target-page) "]]"))
                    "the title links the existing page's uuid"))
              (is (= 1 (count (d/q '[:find [?e ...]
                                     :where [?e :block/name "ref target"]]
                                   db)))
                  "no second page is created"))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-rejects-uuid-conflicts-without-inserting
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (let [alpha-id (str (:block/uuid (test-helper/find-block-by-content "alpha")))
                  duplicate-id (str (random-uuid))]
              (p/doseq [[id batch] [[alpha-id #js {:content "conflict" :uuid alpha-id}]
                                    [duplicate-id #js {:content "parent" :uuid duplicate-id
                                                       :children #js [#js {:content "child" :uuid duplicate-id}]}]]]
                (p/let [conflict-id (-> (api-editor/insert_batch_block alpha-id batch #js {:sibling true})
                                        (p/then (constantly nil))
                                        (p/catch #(-> % ex-data :block/uuid str)))
                        titles (<top-level-titles "Editor API Page")]
                  (is (= id conflict-id))
                  (is (= ["alpha" "bravo" "charlie"] titles)))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest block-properties-round-trip
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    uuid' (str (:block/uuid alpha))
                    _ (api-editor/upsert_block_property uuid' "score" 8 nil)
                    value (api-editor/get_block_property uuid' "score")
                    properties (api-editor/get_block_properties uuid')
                    page-properties (api-editor/get_page_properties "Editor API Page")
                    _ (api-editor/remove_block_property uuid' "score")
                    removed (api-editor/get_block_property uuid' "score")]
              (is (= 8 (or (some-> value (aget "value")) value)))
              (is (or (some? (some-> properties (aget ":plugin.property._test_plugin/score")))
                      (some? (some-> properties (aget "score")))))
              (is (some? page-properties))
              (is (nil? removed)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(defn- property-written-value
  [value]
  (or (when (map? value)
        (or (:logseq.property/value value)
            (:block/title value)
            (:value value)))
      (when (and (object? value) (not (coll? value)))
        (or (aget value "value")
            (aget value ":logseq.property/value")))
      (:logseq.property/value value)
      value))

(deftest upsert-block-property-stores-integer-numbers-as-values
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    bravo (test-helper/find-block-by-content "bravo")
                    uuid-a (str (:block/uuid alpha))
                    uuid-b (str (:block/uuid bravo))
                    _ (api-editor/upsert_block_property uuid-a "rating" 0 nil)
                    zero-value (api-editor/get_block_property uuid-a "rating")
                    _ (api-editor/upsert_block_property uuid-a "rating" -3 nil)
                    negative-value (api-editor/get_block_property uuid-a "rating")
                    _ (api-editor/upsert_block_property uuid-a "rating" 2 nil)
                    two-owner (test-helper/find-block-by-content "alpha")
                    value-block-id (:db/id (:plugin.property._test_plugin/rating two-owner))
                    _ (api-editor/upsert_block_property uuid-b "rating" value-block-id nil)
                    coincidental-value (api-editor/get_block_property uuid-b "rating")
                    bravo-after (test-helper/find-block-by-content "bravo")
                    _ (api-editor/upsert_block_property uuid-b "rating" value-block-id #js {:entityId true})
                    referenced-value (api-editor/get_block_property uuid-b "rating")
                    referenced-owner (test-helper/find-block-by-content "bravo")
                    _ (api-editor/upsert_block_property uuid-b "rating" value-block-id #js {:entityId false})
                    explicit-literal (api-editor/get_block_property uuid-b "rating")]
              (is (= 0 (property-written-value zero-value)))
              (is (= -3 (property-written-value negative-value)))
              (is (some? value-block-id))
              (is (= value-block-id (property-written-value coincidental-value)))
              (is (= value-block-id
                     (property-written-value (get bravo-after :plugin.property._test_plugin/rating))))
              (is (not= 2 (property-written-value coincidental-value)))
              (is (= 2 (property-written-value referenced-value)))
              (is (= value-block-id (:db/id (:plugin.property._test_plugin/rating referenced-owner))))
              (is (= value-block-id (property-written-value explicit-literal))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest reset-many-property-retains-selected-value-block
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [block-id (str (:block/uuid (test-helper/find-block-by-content "alpha")))
                    values #(:plugin.property._test_plugin/shade (test-helper/find-block-by-content "alpha"))
                    _ (api-editor/upsert_block_property block-id "shade" #js ["blue" "orange"] nil)
                    blue-id (some #(when (= "blue" (:block/title %)) (:db/id %)) (values))
                    _ (is (pos-int? blue-id))
                    _ (api-editor/upsert_block_property block-id "shade" #js [blue-id] #js {:reset true :entityId true})
                    _ (is (= [blue-id] (map :db/id (values))))
                    _ (api-editor/upsert_block_property block-id "shade" #js [] #js {:reset true})]
              (is (empty? (values))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest upsert-nil-number-keeps-empty-placeholder-over-default
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    uuid' (str (:block/uuid alpha))
                    _ (db-based-api/upsert-property "rating" #js {:type "number"} nil)
                    db-conn (conn/get-db (state/get-current-repo) false)
                    property (d/entity @db-conn :plugin.property._test_plugin/rating)
                    default-uuid (outliner-property/create-property-text-block!
                                  db-conn nil :plugin.property._test_plugin/rating "5" {:set-block-property? false})
                    _ (outliner-property/set-block-property!
                       db-conn (:db/id property) :logseq.property/default-value
                       (:db/id (d/entity @db-conn [:block/uuid default-uuid])))
                    _ (api-editor/upsert_block_property uuid' "rating" 8 nil)
                    set-value (api-editor/get_block_property uuid' "rating")
                    _ (api-editor/upsert_block_property uuid' "rating" nil nil)
                    after (test-helper/find-block-by-content "alpha")
                    cleared (get after :plugin.property._test_plugin/rating)]
              (is (= 8 (property-written-value set-value)))
              (is (= :logseq.property/empty-placeholder (:db/ident cleared)))
              (is (not= 5 (property-written-value cleared))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest editing-and-selection-state
  (let [block {:block/uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
               :block/title "editing"}]
    (state/set-state! :editor/editing? {"edit-block" true})
    (state/set-state! :editor/id "edit-block")
    (with-redefs [state/get-edit-input-id (constantly "edit-block")
                  state/get-edit-block (constantly block)
                  state/get-edit-content (constantly "editing text")
                  state/clear-selection! (fn [])]
      (is (= (str (:block/uuid block)) (api-editor/check_editing)))
      (is (= "editing text" (api-editor/get_editing_block_content)))
      (is (nil? (api-editor/clear_selected_blocks))))))

(deftest current-page-and-block-use-app-state
  (async done
    (load-editor-page!)
    (let [page (test-helper/find-page-by-title "Editor API Page")
          alpha (test-helper/find-block-by-content "alpha")]
      (state/swap-state! assoc :route-match {:data {:name :page}
                                            :path-params {:name (str (:block/uuid page))}})
      (-> (api-test/with-plugin-api
            (fn []
              (p/with-redefs [state/get-current-page (constantly (str (:block/uuid page)))]
                (p/let [current-page (api-editor/get_current_page)
                        current-tree (api-editor/get_current_page_blocks_tree)
                        current-block (p/with-redefs [state/get-edit-block (constantly alpha)]
                                        (api-editor/get_current_block nil))]
                  (is (= "Editor API Page" (api-test/api-title current-page)))
                  (is (some #{"alpha"} (map api-test/api-title (api-test/js->clj-kw current-tree))))
                  (is (= "alpha" (api-test/api-title current-block)))))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally done)))))

(deftest collapse-flag-toggles-block
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    uuid' (str (:block/uuid alpha))
                    result (api-editor/set_block_collapsed uuid' true)]
              (is (nil? result)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-rejects-duplicate-custom-uuid
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")]
              (-> (api-editor/insert_block (str (:block/uuid alpha))
                                           "dup"
                                           #js {:customUUID (str (:block/uuid alpha))})
                  (p/then (fn [_]
                            (is false "duplicate custom UUID should throw")))
                  (p/catch (fn [error]
                             (is (re-find #"Custom block UUID already exists" (str error)))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(defn- db-block
  [uuid-or-str]
  (d/entity (conn/get-db (state/get-current-repo))
            [:block/uuid (if (uuid? uuid-or-str) uuid-or-str (uuid (str uuid-or-str)))]))

(defn- link-target-id
  [block]
  (:db/id (:block/link block)))

(deftest insert-block-creates-node-embed-from-uuid
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    bravo (test-helper/find-block-by-content "bravo")
                    charlie (test-helper/find-block-by-content "charlie")
                    inserted (api-editor/insert_block (str (:block/uuid alpha))
                                                      ""
                                                      #js {:sibling true
                                                           :embed (str (:block/uuid bravo))})
                    by-id (api-editor/insert_block (str (:block/uuid alpha))
                                                   ""
                                                   #js {:sibling true
                                                        :embed (:db/id charlie)})
                    by-map (api-editor/insert_block (str (:block/uuid alpha))
                                                    ""
                                                    #js {:sibling true
                                                         :embed #js {:uuid (str (:block/uuid bravo))}})
                    inserted-map (api-test/js->clj-kw inserted)
                    by-id-map (api-test/js->clj-kw by-id)
                    by-map-map (api-test/js->clj-kw by-map)]
              (is (= (:db/id bravo) (link-target-id (db-block (:uuid inserted-map)))))
              (is (= (str (:block/uuid bravo))
                     (str (get-in inserted-map [:link :uuid]))))
              (is (= (:db/id charlie) (link-target-id (db-block (:uuid by-id-map)))))
              (is (= (:db/id bravo) (link-target-id (db-block (:uuid by-map-map))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-block-creates-node-embed-from-page-name
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [_ (api-editor/create_page "Embed Target Page" nil #js {:redirect false})
                    target-page (test-helper/find-page-by-title "Embed Target Page")
                    alpha (test-helper/find-block-by-content "alpha")
                    inserted (api-editor/insert_block (str (:block/uuid alpha))
                                                      ""
                                                      #js {:sibling true
                                                           :embed "Embed Target Page"})
                    inserted-map (api-test/js->clj-kw inserted)
                    embed-block (db-block (:uuid inserted-map))]
              (is (= (:db/id target-page) (link-target-id embed-block))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest append-and-prepend-create-node-embeds
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [bravo (test-helper/find-block-by-content "bravo")
                    page (test-helper/find-page-by-title "Editor API Page")
                    appended (api-editor/append_block_in_page "Editor API Page"
                                                              ""
                                                              #js {:embed (str (:block/uuid bravo))})
                    prepended (api-editor/prepend_block_in_page "Editor API Page"
                                                                ""
                                                                #js {:embed "Editor API Page"})
                    appended-map (api-test/js->clj-kw appended)
                    prepended-map (api-test/js->clj-kw prepended)
                    appended-block (api-editor/get_block (:uuid appended-map) #js {})]
              (is (= (:db/id bravo) (link-target-id (db-block (:uuid appended-map)))))
              (is (= (:db/id page) (link-target-id (db-block (:uuid prepended-map)))))
              (is (= (:db/id page)
                     (get-in (api-test/js->clj-kw appended-block) [:parent :id]))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-creates-node-embeds
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    bravo (test-helper/find-block-by-content "bravo")
                    page (test-helper/find-page-by-title "Editor API Page")
                    result (api-editor/insert_batch_block
                            (str (:block/uuid alpha))
                            #js [#js {:content ""
                                      :embed (str (:block/uuid bravo))}
                                 #js {:content "nested-plain"}
                                 #js {:content ""
                                      :embed "Editor API Page"}]
                            #js {:sibling true})
                    result-maps (api-test/js->clj-kw result)
                    db (conn/get-db (state/get-current-repo))
                    inserted (mapv #(d/entity db [:block/uuid (uuid (str (:uuid %)))])
                                   result-maps)]
              (is (= 3 (count inserted)))
              (is (= (:db/id bravo) (link-target-id (first inserted))))
              (is (nil? (link-target-id (second inserted))))
              (is (= "nested-plain" (:block/title (second inserted))))
              (is (= (:db/id page) (link-target-id (nth inserted 2)))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-rejects-embed-with-children
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    bravo (test-helper/find-block-by-content "bravo")
                    titles-before (<top-level-titles "Editor API Page")]
              (-> (api-editor/insert_batch_block
                   (str (:block/uuid alpha))
                   #js [#js {:content ""
                             :embed (str (:block/uuid bravo))
                             :children #js [#js {:content "hidden-child"}]}]
                   #js {:sibling true})
                  (p/then (fn [_]
                            (is false "embed with children should throw")))
                  (p/catch (fn [error]
                             (p/let [titles-after (<top-level-titles "Editor API Page")]
                               (is (re-find #"cannot have children" (str error)))
                               (is (= titles-before titles-after)
                                   "failed embed batch must not insert any blocks"))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest append-and-prepend-reject-missing-embed-before-creating-page
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (let [missing (str (random-uuid))]
              (-> (api-editor/append_block_in_page "New Embed Append Page"
                                                   ""
                                                   #js {:embed missing})
                  (p/then (fn [_]
                            (is false "missing embed append should throw")))
                  (p/catch (fn [append-error]
                             (p/let [appended-page (api-editor/get_page "New Embed Append Page")
                                     _ (is (re-find #"Embed target not found" (str append-error)))
                                     _ (is (nil? appended-page)
                                           "failed embed append must not create the destination page")]
                               (-> (api-editor/prepend_block_in_page "New Embed Prepend Page"
                                                                     ""
                                                                     #js {:embed missing})
                                   (p/then (fn [_]
                                             (is false "missing embed prepend should throw")))
                                   (p/catch (fn [prepend-error]
                                              (p/let [prepended-page (api-editor/get_page "New Embed Prepend Page")]
                                                (is (re-find #"Embed target not found" (str prepend-error)))
                                                (is (nil? prepended-page)
                                                    "failed embed prepend must not create the destination page"))))))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-block-rejects-missing-embed-target
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    missing (str (random-uuid))
                    titles-before (<top-level-titles "Editor API Page")]
              (-> (api-editor/insert_block (str (:block/uuid alpha))
                                           ""
                                           #js {:sibling true
                                                :embed missing})
                  (p/then (fn [_]
                            (is false "missing embed target should throw")))
                  (p/catch (fn [error]
                             (p/let [titles-after (<top-level-titles "Editor API Page")
                                     db (conn/get-db (state/get-current-repo))
                                     dangling (d/datoms db :avet :block/link)]
                               (is (re-find #"Embed target not found" (str error)))
                               (is (= titles-before titles-after)
                                   "failed embed insert must not create a block")
                               (is (empty? dangling)
                                   "failed embed insert must not write :block/link"))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-batch-block-rejects-missing-embed-target
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    missing (str (random-uuid))
                    titles-before (<top-level-titles "Editor API Page")]
              (-> (api-editor/insert_batch_block
                   (str (:block/uuid alpha))
                   #js [#js {:content "ok"}
                        #js {:content ""
                             :embed missing}]
                   #js {:sibling true})
                  (p/then (fn [_]
                            (is false "missing batch embed target should throw")))
                  (p/catch (fn [error]
                             (p/let [titles-after (<top-level-titles "Editor API Page")]
                               (is (re-find #"Embed target not found" (str error)))
                               (is (= titles-before titles-after)
                                   "failed batch embed must not insert any blocks"))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-block-rejects-blank-embed-target
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")]
              (-> (api-editor/insert_block (str (:block/uuid alpha))
                                           ""
                                           #js {:sibling true
                                                :embed "  "})
                  (p/then (fn [_]
                            (is false "blank embed target should throw")))
                  (p/catch (fn [error]
                             (is (re-find #"Embed target" (str error)))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest insert-block-allows-self-page-embed
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [page (test-helper/find-page-by-title "Editor API Page")
                    inserted (api-editor/insert_block (str (:block/uuid page))
                                                      ""
                                                      #js {:sibling false
                                                           :embed (str (:block/uuid page))})
                    inserted-map (api-test/js->clj-kw inserted)
                    embed-block (db-block (:uuid inserted-map))]
              (is (= (:db/id page) (link-target-id embed-block)))
              (is (= (:db/id page) (:db/id (:block/parent embed-block)))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest delete-and-restore-page
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [_ (api-editor/create_page "Disposable Page" nil #js {:redirect false})
                    created (api-editor/get_page "Disposable Page")
                    _ (is (some? created))
                    _ (api-editor/delete_page "Disposable Page")
                    deleted (api-editor/get_page "Disposable Page")
                    _ (api-editor/restore_page (:uuid (api-test/js->clj-kw created)))
                    restored (api-editor/get_page "Disposable Page")]
              (is (or (nil? deleted)
                      (true? (aget deleted "recycled"))
                      (some? (aget deleted ":logseq.property/deleted-at"))
                      (some? (aget deleted "deletedAt"))))
              (is (some? restored)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest rename-page-updates-title
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page "Rename Source" nil #js {:redirect false})
                    _ (api-editor/rename_page (:uuid (api-test/js->clj-kw created)) "Rename Target")
                    renamed (api-editor/get_page "Rename Target")
                    old (api-editor/get_page "Rename Source")]
              (is (= "Rename Target" (:title (api-test/js->clj-kw renamed))))
              (is (nil? old)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest create-journal-and-today-page
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [journal (api-editor/create_journal_page (js/Date. "2024-01-15T12:00:00Z"))
                    today (api-editor/get_today_page)
                    from-date-only (api-editor/create_journal_page "2026-12-01")]
              (is (some? journal))
              (is (some? (or today journal)))
              (is (some? from-date-only))
              (let [created (ldb/get-journal-page-by-day (conn/get-db) 20261201)]
                (is (= 20261201 (:block/journal-day created)))
                (is (not (re-find #"(?i)nov" (str (:block/title created)))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest open-in-right-sidebar-and-select-block
  (async done
    (load-editor-page!)
    (let [selected (atom nil)]
      (-> (api-test/with-plugin-api
            (fn []
              (p/let [alpha (test-helper/find-block-by-content "alpha")
                      uuid' (str (:block/uuid alpha))
                      _ (p/with-redefs [editor-format/open-block-in-sidebar!
                                        (fn [_block-id]
                                          (state/update-state! :sidebar/blocks
                                                               (fn [blocks]
                                                                 (cons [(state/get-current-repo)
                                                                        (:db/id alpha)
                                                                        :block]
                                                                       (or blocks [])))))
                                        editor-handler/select-block!
                                        (fn [block-uuid]
                                          (reset! selected block-uuid))]
                          (p/do!
                           (api-editor/open_in_right_sidebar uuid')
                           (api-editor/select_block uuid')))]
                (is (seq (:sidebar/blocks (state/get-state))))
                (is (= (:block/uuid alpha) @selected)))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally done)))))

(deftest page-linked-references
  (async done
    (test-helper/load-test-files
     [{:page {:block/title "Ref Target"}
       :blocks [{:block/title "target body"}]}
      {:page {:block/title "Ref Source"}
       :blocks [{:block/title "see [[Ref Target]]"}]}])
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [refs (api-editor/get_page_linked_references "Ref Target")
                    titles (set (map :title (flatten (api-test/js->clj-kw refs))))]
              (is (or (contains? titles "see [[Ref Target]]")
                      (pos? (count (js->clj refs))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest delete-recycled-page-permanently-removes-page
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page "Permanent Delete Page" nil #js {:redirect false})
                    uuid' (:uuid (api-test/js->clj-kw created))
                    _ (api-editor/delete_page "Permanent Delete Page")
                    recycled (api-editor/get_page uuid')
                    _ (api-editor/delete_recycled_page_permanently uuid')
                    gone (api-editor/get_page uuid')]
              (is (or (true? (aget recycled "recycled"))
                      (some? (aget recycled ":logseq.property/deleted-at"))
                      (some? (aget recycled "deletedAt"))))
              (is (nil? gone)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest create-page-with-properties-and-existing-lookup
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page
                             "Property Page"
                             #js {:score 3}
                             #js {:redirect false})
                    again (api-editor/create_page "Property Page" nil #js {:redirect false})
                    missing (api-editor/get_page "Missing Page")
                    by-uuid (api-editor/get_page (:uuid (api-test/js->clj-kw created)))
                    properties (api-editor/get_page_properties "Property Page")]
              (is (= (:uuid (api-test/js->clj-kw created))
                     (:uuid (api-test/js->clj-kw again))))
              (is (nil? missing))
              (is (= "Property Page" (api-test/api-title by-uuid)))
              (is (some? properties)))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(defn- page-ids-named
  [title]
  (d/q '[:find [?e ...]
         :in $ ?name
         :where [?e :block/name ?name]]
       (conn/get-db (state/get-current-repo))
       (string/lower-case title)))

(deftest create-page-applies-properties-when-page-exists
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page "Existing Prop Page" nil #js {:redirect false})
                    again (api-editor/create_page "Existing Prop Page" #js {:score 5} #js {:redirect false})
                    created-map (api-test/js->clj-kw created)
                    again-map (api-test/js->clj-kw again)
                    score (api-editor/get_block_property (:uuid again-map) "score")]
              (is (= (:uuid created-map) (:uuid again-map)))
              (is (= 5 (property-written-value score))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest create-page-restores-recycled-page-and-applies-properties
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page "Recycled Repro" nil #js {:redirect false})
                    created-map (api-test/js->clj-kw created)
                    _ (api-editor/delete_page "Recycled Repro")
                    recycled (test-helper/find-page-by-title "Recycled Repro")
                    _ (is (true? (ldb/recycled? recycled)))
                    again (api-editor/create_page "Recycled Repro" #js {:score 7} #js {:redirect false})
                    again-map (api-test/js->clj-kw again)
                    restored (test-helper/find-page-by-title "Recycled Repro")
                    score (api-editor/get_block_property (:uuid again-map) "score")]
              (is (some? restored))
              (is (false? (ldb/recycled? restored)))
              (is (= (:uuid created-map) (:uuid again-map))
                  "createPage restores the recycled page instead of minting a colliding name")
              (is (= 1 (count (page-ids-named "Recycled Repro"))))
              (is (= 7 (property-written-value score))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(defn- entity-by-api-uuid
  [m]
  (d/entity (conn/get-db (state/get-current-repo))
            [:block/uuid (uuid (:uuid m))]))

(deftest create-page-class-does-not-overwrite-ordinary-page
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [created (api-editor/create_page "CreatePage Tag Source" #js {:tagstatus 1}
                                                    #js {:redirect false})
                    created-map (api-test/js->clj-kw created)
                    tag (api-editor/create_page "CreatePage Tag Source" #js {:tagstatus 2}
                                                #js {:redirect false :class true})
                    tag-map (api-test/js->clj-kw tag)
                    page-entity (entity-by-api-uuid created-map)
                    tag-entity (entity-by-api-uuid tag-map)
                    page-status (api-editor/get_block_property (:uuid created-map) "tagstatus")
                    tag-status (api-editor/get_block_property (:uuid tag-map) "tagstatus")]
              (is (some? page-entity))
              (is (some? tag-entity))
              (is (not= (:uuid created-map) (:uuid tag-map)))
              (is (not (ldb/class? page-entity)))
              (is (ldb/class? tag-entity))
              (is (= 1 (property-written-value page-status)))
              (is (= 2 (property-written-value tag-status))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest create-page-repeat-with-matching-schema-updates-value
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [opts #js {:redirect false :schema #js {:score #js {:type "number"}}}
                    created (api-editor/create_page "Schema Repeat" #js {:score 1} opts)
                    again (api-editor/create_page "Schema Repeat" #js {:score 9} opts)
                    created-map (api-test/js->clj-kw created)
                    again-map (api-test/js->clj-kw again)
                    score (api-editor/get_block_property (:uuid again-map) "score")]
              (is (= (:uuid created-map) (:uuid again-map)))
              (is (= 9 (property-written-value score))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest create-page-repeat-with-conflicting-schema-throws
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [_ (api-editor/create_page "Schema Clash" #js {:score 1}
                                              #js {:redirect false
                                                   :schema #js {:score #js {:type "number"}}})]
              (-> (api-editor/create_page "Schema Clash" #js {:score true}
                                          #js {:redirect false
                                               :schema #js {:score #js {:type "checkbox"}}})
                  (p/then (fn [_]
                            (is false "a conflicting schema should throw")))
                  (p/catch (fn [error]
                             (is (re-find #"upsert_property" (str error)))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest create-journal-page-rejects-invalid-date
  (is (nil? (api-editor/create_journal_page (js/Date. "not-a-date")))))

(deftest journal-page-input-date-only-string-is-calendar-day
  ;; ECMAScript parses YYYY-MM-DD as UTC midnight. West of UTC, reading local
  ;; fields from that Date is the previous calendar day (db-test#1400).
  (let [utc-parsed (js/Date. "2026-12-01")
        naive-local (let [month (inc (.getMonth utc-parsed))
                          day (.getDate utc-parsed)]
                      (str (.getFullYear utc-parsed) "-"
                           (when (< month 10) "0") month "-"
                           (when (< day 10) "0") day))]
    (is (= "2026-12-01" (api-editor/journal-page-input->yyyy-mm-dd "2026-12-01")))
    (is (= "2026-01-01" (api-editor/journal-page-input->yyyy-mm-dd "2026-01-01")))
    (is (nil? (api-editor/journal-page-input->yyyy-mm-dd "2026-13-01")))
    (is (nil? (api-editor/journal-page-input->yyyy-mm-dd "2026-02-30")))
    (when (pos? (.getTimezoneOffset utc-parsed))
      (is (= "2026-11-30" naive-local)
          "west of UTC, Date + local fields shifts a date-only string back one day"))))

(deftest journal-page-input-keeps-local-day-for-datetime-date-and-ms
  (is (= "2026-12-01" (api-editor/journal-page-input->yyyy-mm-dd "2026-12-01T12:00:00")))
  (is (= "2026-12-01" (api-editor/journal-page-input->yyyy-mm-dd (js/Date. 2026 11 1))))
  (is (= "2026-12-01" (api-editor/journal-page-input->yyyy-mm-dd (.getTime (js/Date. 2026 11 1)))))
  (is (nil? (api-editor/journal-page-input->yyyy-mm-dd "not-a-date")))
  (is (nil? (api-editor/journal-page-input->yyyy-mm-dd (js/Date. "not-a-date")))))

(deftest edit-exit-and-code-editor-helpers
  (let [edited (atom nil)
        escaped (atom nil)
        saved (atom false)]
    (with-redefs [editor-handler/edit-block!
                  (fn [block pos opts]
                    (reset! edited [(:block/uuid block) pos opts]))
                  editor-handler/escape-editing
                  (fn [opts]
                    (reset! escaped opts))
                  code-handler/save-code-editor!
                  (fn []
                    (reset! saved true)
                    :saved)]
      (is (nil? (api-editor/exit_editing_mode true)))
      (is (= {:select? true} @escaped))
      (is (= :saved (api-editor/save_focused_code_editor_content)))
      (is (true? @saved))))
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    result (p/with-redefs [editor-handler/edit-block!
                                           (fn [block pos _opts]
                                             {:uuid (:block/uuid block)
                                              :pos pos})]
                             (api-editor/edit_block (str (:block/uuid alpha)) #js {:pos 2}))]
              (is (= (:block/uuid alpha) (:uuid result)))
              (is (= 2 (:pos result))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest editing-cursor-helpers-use-input
  (let [inserted (atom nil)
        focused (atom 0)
        input #js {:focus (fn [] (swap! focused inc))}]
    (with-redefs [state/get-edit-input-id (constantly "edit-block")
                  commands/simple-insert! (fn [input-id content _opts]
                                            (reset! inserted [input-id content]))
                  gdom/getElement (fn [_] input)
                  cursor/get-caret-pos (fn [_] {:pos 4 :line 1})
                  util/el-visible-in-viewport? (fn [_] true)]
      (api-editor/insert_at_editing_cursor "xyz")
      (api-editor/restore_editing_cursor)
      (is (= ["edit-block" "xyz"] @inserted))
      (is (= 2 @focused))
      (is (= 4 (aget (api-editor/get_editing_cursor_position) "pos"))))))

(deftest selected-blocks-and-current-block-from-selection
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [alpha (test-helper/find-block-by-content "alpha")
                    el #js {:getAttribute (fn [_] (str (:block/uuid alpha)))}
                    selected (p/with-redefs [state/selection? (constantly [el])]
                               (api-editor/get_selected_blocks))
                    current (p/with-redefs [state/get-edit-block (constantly nil)
                                            state/get-selection-blocks (constantly [el])
                                            state/get-editor-block-container (constantly nil)]
                              (api-editor/get_current_block nil))]
              (is (= "alpha" (api-test/api-title (aget selected 0))))
              (is (= "alpha" (api-test/api-title current))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest append-to-current-page-overload
  (async done
    (load-editor-page!)
    (let [page (test-helper/find-page-by-title "Editor API Page")]
      (-> (api-test/with-plugin-api
            (fn []
              (p/with-redefs [state/get-current-page (constantly (str (:block/uuid page)))]
                (p/let [appended (api-editor/append_block_in_page "current-page-block")
                        block (api-editor/get_block (aget appended "uuid") #js {})]
                  (is (= "current-page-block" (api-test/api-title appended)))
                  (is (= (:db/id page)
                         (get-in (api-test/js->clj-kw block) [:parent :id])))))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally done)))))

(deftest download-graph-exports-current-repo
  (let [zip-repos (atom [])
        sqlite-repos (atom [])]
    (with-redefs [export-handler/export-repo-as-zip!
                  (fn [repo] (swap! zip-repos conj repo) :zip)
                  export-handler/export-repo-as-sqlite-db!
                  (fn [repo] (swap! sqlite-repos conj repo) :sqlite)]
      (is (= :sqlite (api-editor/download_graph_db)))
      (is (= :zip (api-editor/download_graph_pages)))
      (is (= ["logseq_db_test-db"] @sqlite-repos))
      (is (= ["logseq_db_test-db"] @zip-repos)))))

(deftest open-pdf-viewer-sets-current-pdf
  (async done
    (-> (api-test/with-plugin-api
          (fn []
            (p/with-redefs [pdf-assets/inflate-asset (fn [href opts]
                                                       {:href href :opts opts})]
              (p/do!
               (api-editor/open_pdf_viewer "https://example.com/doc.pdf")
               (is (= "https://example.com/doc.pdf"
                      (:href (:pdf/current (state/get-state)))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest open-in-right-sidebar-accepts-plugin-slot
  (let [previous (gobj/get js/window "$$callerPluginID")
        added (atom [])]
    (try
      (gobj/set js/window "$$callerPluginID" "test-plugin")
      (with-redefs [state/sidebar-add-block!
                    (fn [repo id type]
                      (swap! added conj [repo id type]))]
        (api-editor/open_in_right_sidebar "custom-slot")
        (is (= [[(state/get-current-repo) :test-plugin/custom-slot :plugin]]
               @added)))
      (finally
        (if (nil? previous)
          (js-delete js/window "$$callerPluginID")
          (gobj/set js/window "$$callerPluginID" previous))))))

(deftest editor-get-block-includes-page-by-default
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [page (test-helper/find-page-by-title "Editor API Page")
                    via-editor (api-editor/get_block (str (:block/uuid page)) nil)
                    alpha (test-helper/find-block-by-content "alpha")
                    block (api-editor/get_block (str (:block/uuid alpha)) #js {:includeChildren true})]
              (is (= "Editor API Page" (api-test/api-title via-editor)))
              (is (= "alpha" (api-test/api-title block)))
              (is (some #{"alpha-child"}
                        (map api-test/api-title (:children (api-test/js->clj-kw block))))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest json-block-property-parses-on-read
  (async done
    (load-editor-page!)
    (-> (api-test/with-plugin-api
          (fn []
            (p/let [_ (db-based-api/upsert-property "payload" #js {:type "json"} nil)
                    alpha (test-helper/find-block-by-content "alpha")
                    uuid' (str (:block/uuid alpha))
                    _ (api-editor/upsert_block_property uuid' "payload" #js {:ok true} nil)
                    value (api-editor/get_block_property uuid' "payload")]
              (is (or (true? (aget value "ok"))
                      (true? (aget value "value" "ok"))
                      (true? (get-in (api-test/js->clj-kw value) [:value :ok])))))))
        (p/catch (fn [error]
                   (is false (str error))))
        (p/finally done))))

(deftest collapse-toggle-flag-calls-editor-helpers
  (async done
    (load-editor-page!)
    (let [collapsed (atom [])
          expanded (atom [])]
      (-> (api-test/with-plugin-api
            (fn []
              (p/let [alpha (test-helper/find-block-by-content "alpha")
                      uuid' (str (:block/uuid alpha))]
                (p/with-redefs [editor-handler/collapse-block!
                                (fn [block-uuid]
                                  (swap! collapsed conj block-uuid)
                                  (p/resolved nil))
                                editor-handler/expand-block!
                                (fn [block-uuid]
                                  (swap! expanded conj block-uuid)
                                  (p/resolved nil))
                                util/collapsed? (constantly false)]
                  (p/do!
                   (api-editor/set_block_collapsed uuid' "toggle")
                   (api-editor/set_block_collapsed uuid' #js {:flag false})
                   (is (= [(:block/uuid alpha)] @collapsed))
                   (is (= [(:block/uuid alpha)] @expanded)))))))
          (p/catch (fn [error]
                     (is false (str error))))
          (p/finally done)))))
